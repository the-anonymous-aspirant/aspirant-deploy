"""Unit tests for the keyed upload promoter (system_3 #14737, #12389's C3-2).

Each acceptance item of #14737 that a stub can show, each with its negative
control: the start-up refusals; `accept`'s refusals and a second key; the
entry point with no fingerprint; the no-key loop promoting nothing;
security's c95659 condition 1 (a keyed run never touches a `normal` upload);
log lines with no exception message, from a manifest whose `source_filename`
is a list; `last_outcome` words; the lock's wiring.

Runs in the unit image (tests/unit-python: cryptography, duckdb, boto3), with
no network: S3 and the catalog are stubs that record every call. Every key is
generated here and is synthetic.
"""

from __future__ import annotations

import contextlib
import hashlib
import io
import json
import os
import re
import socket
import sys
import tempfile
import threading
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "scripts"))
sys.path.insert(0, str(REPO / "scripts" / "kek"))
sys.path.insert(0, str(REPO / "scripts" / "lake"))

import catalog_lock  # noqa: E402
import kek_loader  # noqa: E402
import key_holder  # noqa: E402
import lake_promote_staging as lps  # noqa: E402

# system_3 #14179: a run that writes must be handed the drive's records. This
# suite has no drive schema, so every upload reads as one with no record, as
# promotion ran before the drive. tests/lake_promote_drive_unit.sh runs the
# drive's own cases against a real catalog.
_real_promote = lps.promote


def _promote_with_no_drive(**kwargs):
    kwargs.setdefault("drive", lps.NoDriveRecords())
    return _real_promote(**kwargs)


lps.promote = _promote_with_no_drive
import lake_promoter as lp  # noqa: E402

KEY = os.urandom(32)
KEY_HEX = KEY.hex()
FP = kek_loader.fingerprint(KEY)
OTHER_KEY_HEX = os.urandom(32).hex()
MARKER = "do-not-print-7f3a"
LANDING = "lake-landing"
RAW = "lake-raw"
NOW = datetime(2026, 12, 26, 10, 0, tzinfo=timezone.utc)


# --- stubs ----------------------------------------------------------------------


class StubS3:
    """An in-memory S3 that records every call as (method, bucket, key)."""

    def __init__(self):
        self.objects: dict[tuple[str, str], bytes] = {}
        self.calls: list[tuple[str, str, str]] = []
        self.fail_get: dict[tuple[str, str], Exception] = {}

    # The paginator `list_staged_uploads` uses.
    def get_paginator(self, name):
        assert name == "list_objects_v2"
        stub = self

        class _P:
            def paginate(self, Bucket, Prefix, Delimiter):
                stub.calls.append(("list", Bucket, Prefix))
                ids = sorted({k[len(Prefix):].split("/")[0] for (b, k) in stub.objects
                              if b == Bucket and k.startswith(Prefix)})
                yield {"CommonPrefixes": [{"Prefix": f"{Prefix}{i}/"} for i in ids]}

        return _P()

    def get_object(self, Bucket, Key):
        self.calls.append(("get", Bucket, Key))
        if (Bucket, Key) in self.fail_get:
            raise self.fail_get[(Bucket, Key)]
        return {"Body": io.BytesIO(self.objects[(Bucket, Key)])}

    def put_object(self, Bucket, Key, Body):
        self.calls.append(("put", Bucket, Key))
        self.objects[(Bucket, Key)] = Body.read()

    def copy_object(self, Bucket, Key, CopySource):
        self.calls.append(("copy", Bucket, Key))
        self.objects[(Bucket, Key)] = self.objects[(CopySource["Bucket"], CopySource["Key"])]

    def delete_object(self, Bucket, Key):
        self.calls.append(("delete", Bucket, Key))
        self.objects.pop((Bucket, Key), None)

    def stage(self, upload_id, bucket_name, data=b"synthetic bytes", **overrides):
        manifest = {
            "claimed_sha256": hashlib.sha256(data).hexdigest(), "bucket": bucket_name,
            "sensitivity": "normal" if bucket_name in ("docs", "general") else "high",
            "source_filename": f"{upload_id}.txt", "mime": "text/plain",
            "size_bytes": len(data), "upload_time": "2026-12-26T09:00:00Z",
        }
        manifest.update(overrides)
        self.objects[(LANDING, f"uploads/{upload_id}/object")] = data
        self.objects[(LANDING, f"uploads/{upload_id}/manifest.json")] = json.dumps(manifest).encode()

    def touched(self, upload_id) -> list[tuple[str, str, str]]:
        """Every call that names this upload's objects, or a raw key built from it."""
        return [c for c in self.calls if f"uploads/{upload_id}/" in c[2] and c[0] != "get"
                or (c[1] == RAW)]


class StubStore:
    def __init__(self):
        self.calls: list[str] = []
        self.assets: list[dict] = []
        self.runs: list[dict] = []

    def check_tables(self):
        self.calls.append("check_tables")

    def ensure_tables(self):
        self.calls.append("ensure_tables")

    def known_sha256(self):
        self.calls.append("known_sha256")
        return set()

    def add_asset(self, row):
        self.calls.append("add_asset")
        self.assets.append(row)

    def add_run(self, row):
        self.calls.append("add_run")
        self.runs.append(row)


class RecordingLock:
    def __init__(self, events):
        self.events = events

    def __enter__(self):
        self.events.append("lock")
        return self

    def __exit__(self, *exc):
        self.events.append("unlock")


def keyed(s3, store, *, spool, kek=KEY, fp=FP, lock=None, **kw):
    return lps.promote_keyed(
        s3=s3, landing_bucket=LANDING, bucket=RAW, store=store, kek=kek,
        expected_fingerprint=fp, catalog_lock=lock or contextlib.nullcontext(),
        spool_dir=spool, now=NOW, **{"drive": lps.NoDriveRecords(), **kw},
    )


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="lpt"))
        self.addCleanup(lambda: __import__("shutil").rmtree(self.tmp, ignore_errors=True))
        self.spool = str(self.tmp / "spool")
        os.mkdir(self.spool)
        self.out = io.StringIO()
        redirect = contextlib.redirect_stdout(self.out)
        redirect.__enter__()
        self.addCleanup(redirect.__exit__, None, None, None)


# --- 1. the start-up refusals ---------------------------------------------------


class _StopListener(Exception):
    pass


class FakeListener:
    constructed = 0

    def __init__(self, *a, **kw):
        FakeListener.constructed += 1

    def start(self):
        raise _StopListener()

    def stop(self):
        pass


class StartupRefusals(Base):
    def serve(self, env):
        FakeListener.constructed = 0
        saved = (sys.excepthook, threading.excepthook)
        self.addCleanup(lambda: (setattr(sys, "excepthook", saved[0]),
                                 setattr(threading, "excepthook", saved[1])))
        with mock.patch.object(lp.signal, "signal"):
            return lp.cmd_serve(env, listener_cls=FakeListener)

    def test_each_other_key_source_variable_is_refused_by_name_never_value(self):
        for name in ("LAKE_KEK_HEX", "LAKE_KEK_FILE", "LAKE_KEK_SOMETHING_NEW"):
            with self.subTest(name=name):
                self.out.truncate(0)
                rc = self.serve({"LAKE_KEK_FINGERPRINT": FP, name: KEY_HEX})
                self.assertEqual(rc, 2)
                self.assertEqual(FakeListener.constructed, 0, "nothing starts after a refusal")
                self.assertIn(name, self.out.getvalue())
                self.assertNotIn(KEY_HEX, self.out.getvalue())
        # Negative control: with only the fingerprint, the start goes on to the listener.
        with self.assertRaises(_StopListener):
            self.serve({"LAKE_KEK_FINGERPRINT": FP, "LAKE_KEK_VERSION": "1"})
        self.assertEqual(FakeListener.constructed, 1)

    def test_a_mounted_key_file_is_refused_by_path(self):
        mounted = self.tmp / "lake_kek"
        mounted.write_text(KEY_HEX)
        with self.assertRaises(key_holder.HolderError) as cm:
            key_holder.check_startup({"LAKE_KEK_FINGERPRINT": FP}, paths=(str(mounted),))
        self.assertIn(str(mounted), str(cm.exception))
        self.assertNotIn(KEY_HEX, str(cm.exception))
        # The service's own check uses the real path list.
        self.assertIn("/run/secrets/lake_kek", key_holder.OTHER_SOURCE_PATHS)
        # Negative control: without the path in the list, the start passes.
        key_holder.check_startup({"LAKE_KEK_FINGERPRINT": FP}, paths=())

    def test_no_fingerprint_refuses_the_start(self):
        self.assertEqual(self.serve({}), 2)
        self.assertEqual(FakeListener.constructed, 0)
        self.assertIn("LAKE_KEK_FINGERPRINT", self.out.getvalue())


# --- 2. accept --------------------------------------------------------------------


class Accept(Base):
    def setUp(self):
        super().setUp()
        self.sock_dir = str(self.tmp / "sock")
        os.mkdir(self.sock_dir)
        self.key = key_holder.LockedKey(mlock=lambda a, n: 0, munlock=lambda a, n: None)
        self.loaded = threading.Event()
        self.listener = key_holder.KeyListener(
            self.sock_dir, self.key, self.loaded, tmpfs_check=lambda d: True,
            env={"LAKE_KEK_FINGERPRINT": FP}, log=lp.log,
        ).start()
        self.addCleanup(self.listener.stop)
        env = mock.patch.dict(os.environ, {"LAKE_KEK_FINGERPRINT": FP})
        env.start()
        self.addCleanup(env.stop)

    def accept(self, data: bytes) -> int:
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            return key_holder.accept_main(self.sock_dir, io.BytesIO(data))

    def raw_send(self, data: bytes) -> str:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.connect(os.path.join(self.sock_dir, key_holder.SOCKET_NAME))
            s.sendall(data)
            s.shutdown(socket.SHUT_WR)
            return s.recv(256).decode().strip()

    def test_length_shape_and_fingerprint_are_refused_and_nothing_loads(self):
        for case, data in (("65", (KEY_HEX + "a").encode()), ("63", KEY_HEX[:63].encode()),
                           ("not hex", ("z" * 64).encode()), ("wrong key", OTHER_KEY_HEX.encode())):
            with self.subTest(case=case):
                self.assertEqual(self.accept(data), 2)
                self.assertFalse(self.key.loaded)
        # Negative control: the right key loads.
        self.assertEqual(self.accept(KEY_HEX.encode()), 0)
        self.assertTrue(self.key.loaded)
        self.assertEqual(self.key.prefix, FP[:4])

    def test_a_second_key_replaces_the_first_only_if_it_matches(self):
        self.assertEqual(self.accept(KEY_HEX.encode()), 0)
        # A different key, sent past the client's own check, is refused by the holder.
        reply = self.raw_send(OTHER_KEY_HEX.encode())
        self.assertTrue(reply.startswith("refused"), reply)
        self.assertEqual(self.key.prefix, FP[:4])
        self.assertEqual(bytes(self.key.key_bytes()), KEY)
        # The same key again answers loaded, and changes nothing.
        self.assertEqual(self.raw_send(KEY_HEX.encode()), f"loaded {FP[:4]}")
        self.assertEqual(bytes(self.key.key_bytes()), KEY)
        self.assertNotIn(KEY_HEX, self.out.getvalue())
        self.assertNotIn(OTHER_KEY_HEX, self.out.getvalue())

    def test_key_bytes_decodes_the_buffer_and_refuses_with_no_key(self):
        with self.assertRaises(key_holder.HolderError):
            self.key.key_bytes()
        self.accept(KEY_HEX.encode())
        self.assertEqual(bytes(self.key.key_bytes()), KEY)


# --- 3. the entry point with no fingerprint ---------------------------------------


class EntryPoint(Base):
    def test_the_fingerprint_argument_is_required(self):
        s3, store = StubS3(), StubStore()
        with self.assertRaises(TypeError):
            lps.promote_keyed(s3=s3, landing_bucket=LANDING, bucket=RAW, store=store, kek=KEY,
                              catalog_lock=contextlib.nullcontext(), drive=lps.NoDriveRecords())
        with self.assertRaises(TypeError):
            lps.promote_keyed(s3=s3, landing_bucket=LANDING, bucket=RAW, store=store, kek=KEY,
                              expected_fingerprint=FP)
        self.assertEqual(s3.calls, [])

    def test_an_empty_or_wrong_fingerprint_is_refused_before_any_call(self):
        for fp in ("", "0" * 16, kek_loader.fingerprint(bytes.fromhex(OTHER_KEY_HEX))):
            with self.subTest(fp=fp):
                s3, store = StubS3(), StubStore()
                s3.stage("u-high", "medical")
                with self.assertRaises(lps.KekFingerprintError):
                    keyed(s3, store, spool=self.spool, fp=fp)
                self.assertEqual(s3.calls, [])
                self.assertEqual(store.calls, [])
        # Negative control: the right fingerprint runs.
        s3, store = StubS3(), StubStore()
        s3.stage("u-high", "medical")
        self.assertEqual(keyed(s3, store, spool=self.spool)["written_high"], 1)

    def test_the_keyed_path_checks_tables_and_never_ensures_them(self):
        s3, store = StubS3(), StubStore()
        s3.stage("u-high", "medical")
        keyed(s3, store, spool=self.spool)
        self.assertEqual(store.calls.count("check_tables"), 1)
        self.assertEqual(store.calls.count("ensure_tables"), 0)
        # Negative control (plan review c97184 finding B): the same staging
        # through plain promote() does create the tables, so the zero above is
        # the switch's doing, not the stub's.
        s3, store = StubS3(), StubStore()
        s3.stage("u-high", "medical")
        lps.promote(s3=s3, landing_bucket=LANDING, bucket=RAW, store=store, kek=KEY,
                    spool_dir=self.spool, now=NOW)
        self.assertEqual(store.calls.count("ensure_tables"), 1)
        self.assertEqual(store.calls.count("check_tables"), 0)


# --- 4. the no-key loop -----------------------------------------------------------


class FakeDeps:
    def __init__(self, s3, store=None, *, lock_events=None, busy=False):
        self.s3 = s3
        self.store_ = store or StubStore()
        self.states: list[dict] = []
        self.promote_calls = 0
        self.lock_events = lock_events if lock_events is not None else []
        self.busy = busy
        self.spool = tempfile.mkdtemp(prefix="lps")

    def s3_client(self):
        return self.s3

    def lake_connection(self):
        return mock.Mock()

    def drive_records(self):
        # No Postgres in this suite: every upload reads as one with no record
        # (system_3 #14179). tests/lake_promote_drive_unit.sh runs the keyed
        # path's filing against a real catalog.
        return lps.NoDriveRecords()

    def store(self, con):
        return self.store_

    def catalog_lock(self):
        if self.busy:
            class Busy:
                def __enter__(self_inner):
                    raise catalog_lock.LockBusy("held")

                def __exit__(self_inner, *a):
                    pass
            return Busy()
        return RecordingLock(self.lock_events)

    def promote_keyed(self, **kw):
        self.promote_calls += 1
        return lps.promote_keyed(landing_bucket=LANDING, bucket=RAW, spool_dir=self.spool, **kw)

    def count_high_waiting(self, s3):
        return lps.count_high_waiting(s3, LANDING)

    def write_state(self, **kw):
        self.states.append(kw)


def promoter(deps, *, loaded_key=False):
    key = key_holder.LockedKey(mlock=lambda a, n: 0, munlock=lambda a, n: None)
    if loaded_key:
        key.install(KEY_HEX.encode(), FP[:4])
    return lp.Promoter(key, threading.Event(), env={"LAKE_KEK_FINGERPRINT": FP}, deps=deps,
                       clock=lambda: NOW)


class NoKeyLoop(Base):
    def test_two_runs_with_no_key_promote_nothing_and_count_the_high_uploads(self):
        s3 = StubS3()
        s3.stage("u-med", "medical")
        s3.stage("u-fin", "finance")
        s3.stage("u-doc", "docs")
        deps = FakeDeps(s3)
        p = promoter(deps)
        self.assertEqual(p.run_once(), "no_key")
        self.assertEqual(p.run_once(), "no_key")
        self.assertEqual(deps.promote_calls, 0)
        writes = [c for c in s3.calls if c[0] in ("put", "copy", "delete")]
        self.assertEqual(writes, [], "no write of any kind")
        object_gets = [c for c in s3.calls if c[0] == "get" and c[2].endswith("/object")]
        self.assertEqual(object_gets, [], "no object is read with no key")
        self.assertEqual([s["outcome"] for s in deps.states], ["no_key", "no_key"])
        self.assertEqual([s["high_waiting"] for s in deps.states], [2, 2])
        self.assertTrue(all(s["key_loaded"] is False for s in deps.states))
        # Negative control: with the key loaded, the same staging promotes both high ones.
        deps2 = FakeDeps(s3)
        self.assertEqual(promoter(deps2, loaded_key=True).run_once(), "ok")
        self.assertEqual(deps2.states[-1]["high_waiting"], 0)
        self.assertEqual(deps2.states[-1]["prefix"], FP[:4])


# --- 5. security c95659 condition 1 -----------------------------------------------


class HighOnly(Base):
    def test_a_keyed_run_never_touches_a_normal_upload(self):
        s3, store = StubS3(), StubStore()
        s3.stage("u-normal", "docs", b"normal bytes")
        s3.stage("u-high", "medical", b"high bytes")
        before = dict(s3.objects)
        summary = keyed(s3, store, spool=self.spool)
        self.assertEqual(summary["written_high"], 1)
        self.assertEqual(summary["left_for_normal_run"], 1)
        normal_calls = [c for c in s3.calls if "u-normal" in c[2] and c[2].endswith("/object")]
        self.assertEqual(normal_calls, [], "not even a GET of the normal upload's object")
        raw_calls = [c for c in s3.calls if c[1] == RAW]
        self.assertEqual([c[0] for c in raw_calls], ["put"], "one PUT to raw, for the high upload")
        self.assertEqual(raw_calls[0][2].rsplit("/", 1)[1], hashlib.sha256(b"high bytes").hexdigest())
        for name in ("object", "manifest.json"):
            k = (LANDING, f"uploads/u-normal/{name}")
            self.assertEqual(s3.objects.get(k), before[k], f"the normal upload's {name} is untouched")
        self.assertNotIn((LANDING, "uploads/u-high/object"), s3.objects, "the high one is cleaned")

    def test_negative_control_without_the_skip_the_normal_upload_reaches_raw(self):
        # The same run with the skip removed: the keyed promote() of before #14737.
        s3, store = StubS3(), StubStore()
        s3.stage("u-normal", "docs", b"normal bytes")
        s3.stage("u-high", "medical", b"high bytes")
        lps.promote(s3=s3, landing_bucket=LANDING, bucket=RAW, store=store, kek=KEY,
                    spool_dir=self.spool, now=NOW, high_only=False, ensure_tables=False)
        normal_raw = [c for c in s3.calls if c[1] == RAW and c[0] in ("copy", "get")]
        self.assertTrue(normal_raw, "without high_only the normal upload is copied to raw and read back")

    def test_an_unattended_keyed_run_with_nothing_to_do_writes_no_ledger_row(self):
        s3, store = StubS3(), StubStore()
        s3.stage("u-normal", "docs")
        summary = keyed(s3, store, spool=self.spool)
        self.assertFalse(summary["ledger_row"])
        self.assertEqual(store.runs, [])

    def test_the_modes_are_exclusive(self):
        with self.assertRaises(ValueError):
            lps.promote(s3=StubS3(), landing_bucket=LANDING, bucket=RAW, store=StubStore(),
                        normal_only=True, high_only=True)


# --- 6. logs carry no exception message -------------------------------------------


class Logs(Base):
    def test_no_log_line_or_state_word_carries_an_error_message(self):
        s3 = StubS3()
        # A manifest whose source_filename is a list: read_manifest's error quotes it.
        s3.stage("u-list", "medical", source_filename=[MARKER, "x"])
        # An upload whose object GET fails with a message carrying the marker.
        s3.stage("u-boom", "medical", b"boom bytes")
        s3.fail_get[(LANDING, "uploads/u-boom/object")] = RuntimeError(f"backend said {MARKER}")
        s3.stage("u-ok", "medical", b"fine bytes")
        deps = FakeDeps(s3)
        outcome = promoter(deps, loaded_key=True).run_once()
        text = self.out.getvalue()
        self.assertEqual(outcome, "partial")
        self.assertNotIn(MARKER, text)
        self.assertNotIn(KEY_HEX, text)
        self.assertNotIn(FP, text, "never more than the fingerprint's first 4 hex")
        self.assertIn("failed u-list: ManifestError", text)
        self.assertIn("failed u-boom: RuntimeError", text)
        self.assertNotIn(MARKER, json.dumps(deps.states, default=str))
        # Negative control: the summary itself does hold the message; the log drops it.
        lines = [f for f in [lps.promote_keyed(
            s3=s3, landing_bucket=LANDING, bucket=RAW, store=StubStore(), kek=KEY,
            expected_fingerprint=FP, catalog_lock=contextlib.nullcontext(),
            spool_dir=self.spool, now=NOW, drive=lps.NoDriveRecords())] for f in f["failed"]]
        self.assertTrue(any(MARKER in f["error"] for f in lines))

    def test_both_excepthooks_and_the_top_level_handler_print_the_class_only(self):
        saved = (sys.excepthook, threading.excepthook)
        self.addCleanup(lambda: (setattr(sys, "excepthook", saved[0]),
                                 setattr(threading, "excepthook", saved[1])))
        key_holder.install_excepthooks(lp.log)
        try:
            raise ValueError(MARKER)
        except ValueError:
            sys.excepthook(*sys.exc_info())
        t = threading.Thread(target=lambda: (_ for _ in ()).throw(KeyError(MARKER)), name="w")
        t.start()
        t.join()
        with mock.patch.object(lp, "cmd_serve", side_effect=OSError(MARKER)):
            self.assertEqual(lp.main(["serve"]), 1)
        text = self.out.getvalue()
        for cls in ("ValueError", "KeyError", "OSError"):
            self.assertIn(cls, text)
        self.assertNotIn(MARKER, text)

    def test_faulthandler_is_off_and_boto_is_quiet_after_serve_starts(self):
        import faulthandler
        import logging

        faulthandler.enable()
        self.addCleanup(faulthandler.disable)
        with mock.patch.object(lp.signal, "signal"), self.assertRaises(_StopListener):
            lp.cmd_serve({"LAKE_KEK_FINGERPRINT": FP}, listener_cls=FakeListener)
        self.assertFalse(faulthandler.is_enabled())
        for name in ("boto3", "botocore", "urllib3"):
            self.assertGreaterEqual(logging.getLogger(name).getEffectiveLevel(), logging.WARNING)


# --- 7. last_outcome and the lock ------------------------------------------------


class OutcomeAndLock(Base):
    WORD = re.compile(r"^[A-Za-z_]{1,64}$")

    def test_every_outcome_is_one_word_the_table_accepts(self):
        for name in ("ok", "no_key", "partial", "lock_busy", "S3UploadFailedError",
                     "CatalogSchemaError", "", "x" * 80, "Class.With.Dots"):
            self.assertRegex(lp.outcome_word(name), self.WORD)
        self.assertEqual(lp.outcome_word("S3UploadFailedError"), "SUploadFailedError")
        self.assertEqual(lp.outcome_word(""), "error")

    def test_a_busy_lock_skips_the_run_and_says_so(self):
        s3 = StubS3()
        s3.stage("u-high", "medical")
        deps = FakeDeps(s3, busy=True)
        self.assertEqual(promoter(deps, loaded_key=True).run_once(), "lock_busy")
        self.assertEqual([c for c in s3.calls if c[0] in ("put", "delete", "copy")], [])
        self.assertEqual(deps.states[-1]["outcome"], "lock_busy")
        self.assertEqual(deps.states[-1]["high_waiting"], 1)

    def test_promote_holds_the_lock_around_every_catalog_write(self):
        events: list[str] = []
        s3, store = StubS3(), StubStore()
        s3.stage("u-high", "medical")
        real_add = store.add_asset
        store.add_asset = lambda row: (events.append("add_asset"), real_add(row))
        real_run = store.add_run
        store.add_run = lambda row: (events.append("add_run"), real_run(row))
        keyed(s3, store, spool=self.spool, lock=RecordingLock(events))
        self.assertEqual(events[0], "lock")
        self.assertEqual(events[-1], "unlock")
        self.assertEqual(sorted(events[1:-1]), ["add_asset", "add_run"])

    def test_catalog_lock_waits_then_refuses_and_always_closes(self):
        class Conn:
            def __init__(self, answers):
                self.answers, self.sql, self.closed = list(answers), [], False

            def execute(self, sql, params):
                self.sql.append((sql, params))
                answer = self.answers.pop(0) if "try" in sql and self.answers else True

                class R:
                    def fetchone(self_inner):
                        return (answer,)
                return R()

            def close(self):
                self.closed = True

        made = []

        def connect(dsn, name):
            self.assertEqual(name, "lake-promote-lock")
            made.append(Conn(answers))
            return made[-1]

        t = [0.0]
        answers = [False, False, True]
        with catalog_lock.CatalogLock("dsn", wait_s=10, poll_s=2, connect=connect,
                                      clock=lambda: t[0], sleep=lambda s: t.__setitem__(0, t[0] + s)):
            self.assertEqual(sum("try" in s for s, _ in made[0].sql), 3)
        self.assertTrue(made[0].closed)
        self.assertTrue(any("unlock" in s for s, _ in made[0].sql))
        self.assertTrue(all(p == (catalog_lock.LOCK_KEY,) for _, p in made[0].sql))
        # Busy past the wait: LockBusy, and the connection is closed.
        answers = [False] * 10
        t[0] = 0.0
        with self.assertRaises(catalog_lock.LockBusy):
            with catalog_lock.CatalogLock("dsn", wait_s=0, connect=connect,
                                          clock=lambda: t[0], sleep=lambda s: None):
                self.fail("entered a busy lock")
        self.assertTrue(made[-1].closed)

    def test_the_connection_carries_its_name_and_keepalives(self):
        self.assertEqual(catalog_lock.APPLICATION_NAME, "lake-promote-lock")
        self.assertEqual(lp.STATE_APPLICATION_NAME, "lake-promoter-state")
        self.assertEqual(catalog_lock.KEEPALIVES["keepalives"], 1)
        self.assertLessEqual(catalog_lock.KEEPALIVES["keepalives_idle"], 60)


if __name__ == "__main__":
    unittest.main(verbosity=2)
