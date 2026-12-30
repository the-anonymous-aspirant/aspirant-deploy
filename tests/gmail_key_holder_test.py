"""Unit test for scripts/gmail/gmail_key_holder.py (system_3 #14170). Stdlib only.

No network, no docker, no real key: every key here is random and made for the
test. The children are stand-in scripts that report what they received: the
key on fd 3 (read through kek_loader, as the real children read it), their
environment and their argv.

Every guard has a negative control: the same case run with the guard patched
out inside the test, showing that the assertion it makes would then fail.
"""
from __future__ import annotations

import contextlib
import errno
import io
import json
import os
import socket
import sys
import tempfile
import threading
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock
from zoneinfo import ZoneInfo

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "scripts" / "gmail"))
sys.path.insert(0, str(REPO / "scripts" / "kek"))

import gmail_key_holder as gkh  # noqa: E402
import kek_loader  # noqa: E402

KEY = os.urandom(32).hex()
FP = kek_loader.fingerprint(bytes.fromhex(KEY))
OTHER_KEY = os.urandom(32).hex()
OTHER_FP = kek_loader.fingerprint(bytes.fromhex(OTHER_KEY))
UTC = ZoneInfo("UTC")
BERLIN = ZoneInfo("Europe/Berlin")

# A stand-in child. It writes one JSON report and exits with a fixed code.
STAND_IN = r'''
import json, os, sys
sys.path.insert(0, {kek_dir!r})
import kek_loader
report = {{"argv": sys.argv[1:], "env_file": os.environ.get("LAKE_KEK_FILE"),
          "env_has_key": any({key!r} in v for v in os.environ.values()),
          "argv_has_key": any({key!r} in a for a in sys.argv)}}
try:
    os.fstat(3)
    report["fd3"] = True
except OSError:
    report["fd3"] = False
if report["fd3"] and report["env_file"]:
    try:
        report["loaded"] = kek_loader.load_kek_from_file(expected_fingerprint={fp!r}).hex() == {key!r}
    except Exception as exc:
        report["loaded"] = type(exc).__name__
with open({report!r}, "a") as fh:
    fh.write(json.dumps(report) + "\n")
{extra}
sys.exit({code})
'''

PULL_EXTRA = r'''
staging = os.environ["GMAIL_STAGING_DIR"]
run_id = "20261213T030000Z-incremental"
if {make_run}:
    run_dir = os.path.join(staging, "runs", run_id)
    os.makedirs(run_dir, exist_ok=True)
    open(os.path.join(run_dir, "manifest.json"), "w").write("{{}}")
    open(os.path.join(run_dir, "messages.json"), "w").write("[]")
    if {links}:
        open(os.path.join(run_dir, "links.json"), "w").write("[]")
    print("gmail pull: mode=incremental run_id=" + run_id + " messages=3 deleted=1")
else:
    print("gmail pull: mode=incremental messages=0 (no change; nothing to ingest)")
'''


def write_child(directory: Path, name: str, code: int = 0, extra: str = "") -> Path:
    path = directory / f"{name}.py"
    path.write_text(STAND_IN.format(kek_dir=str(REPO / "scripts" / "kek"), key=KEY, fp=FP,
                                    report=str(directory / f"{name}.report"), extra=extra, code=code))
    return path


def reports(directory: Path, name: str) -> list[dict]:
    path = directory / f"{name}.report"
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text().splitlines()]


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="gkh"))
        self.addCleanup(lambda: __import__("shutil").rmtree(self.tmp, ignore_errors=True))
        self.sock_dir = self.tmp / "sock"
        self.sock_dir.mkdir()
        self.staging = self.tmp / "staging"
        self.children_dir = self.tmp / "children"
        self.children_dir.mkdir()
        self.cfg = gkh.Config(3, UTC, str(self.sock_dir), self.staging, False)
        env = mock.patch.dict(os.environ, {"LAKE_KEK_FINGERPRINT": FP})
        env.start()
        self.addCleanup(env.stop)
        self.out = io.StringIO()
        redirect = contextlib.redirect_stdout(self.out)
        redirect.__enter__()
        self.addCleanup(redirect.__exit__, None, None, None)

    def log_lines(self) -> list[str]:
        return [line for line in self.out.getvalue().splitlines() if " gmail holder: " in line]

    def assert_no_key_in_logs(self):
        self.assertNotIn(KEY, self.out.getvalue())


# --- refusals at start ----------------------------------------------------------


class StartupRefusals(Base):
    def test_each_other_source_variable_is_refused_by_name_never_value(self):
        for name in ("LAKE_KEK_HEX", "LAKE_KEK_FILE", "LAKE_KEK_SOMETHING_NEW"):
            with self.subTest(name=name):
                env = {"LAKE_KEK_FINGERPRINT": FP, name: KEY}
                with self.assertRaises(gkh.HolderError) as cm:
                    gkh.check_startup(env, paths=())
                self.assertIn(name, str(cm.exception))
                self.assertNotIn(KEY, str(cm.exception))
                # Negative control: with the name allowed, the start is not refused.
                with mock.patch.object(gkh, "ALLOWED_KEK_ENV", gkh.ALLOWED_KEK_ENV + (name,)):
                    gkh.check_startup(env, paths=())

    def test_the_fingerprint_and_version_are_not_key_sources(self):
        gkh.check_startup({"LAKE_KEK_FINGERPRINT": FP, "LAKE_KEK_VERSION": "1"}, paths=())

    def test_a_mounted_key_file_is_refused_by_path(self):
        mounted = self.tmp / "lake_kek"
        mounted.write_text(KEY)
        with self.assertRaises(gkh.HolderError) as cm:
            gkh.check_startup({"LAKE_KEK_FINGERPRINT": FP}, paths=(str(mounted),))
        self.assertIn(str(mounted), str(cm.exception))
        self.assertNotIn(KEY, str(cm.exception))
        # Negative control: without the path in the list, the start passes.
        gkh.check_startup({"LAKE_KEK_FINGERPRINT": FP}, paths=())

    def test_the_fingerprint_is_required_and_checked_for_shape(self):
        for env in ({}, {"LAKE_KEK_FINGERPRINT": ""}, {"LAKE_KEK_FINGERPRINT": "abc"},
                    {"LAKE_KEK_FINGERPRINT": "z" * 16}):
            with self.subTest(env=env), self.assertRaises(gkh.HolderError):
                gkh.check_startup(env, paths=())
        # Negative control: a well-formed fingerprint passes.
        gkh.check_startup({"LAKE_KEK_FINGERPRINT": FP}, paths=())

    def test_serve_refuses_and_starts_nothing(self):
        with mock.patch.dict(os.environ, {"LAKE_KEK_HEX": KEY}), \
                mock.patch.object(gkh, "KeyListener") as listener, \
                mock.patch.object(gkh, "Holder") as holder:
            self.assertEqual(gkh.cmd_serve(self.cfg), 2)
        listener.assert_not_called()
        holder.assert_not_called()
        self.assertIn("LAKE_KEK_HEX", self.out.getvalue())
        self.assert_no_key_in_logs()


# --- the key's way in -------------------------------------------------------


def send_raw(path: str, data: bytes) -> str:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(5)
        sock.connect(path)
        sock.sendall(data)
        sock.shutdown(socket.SHUT_WR)
        reply = b""
        while True:
            chunk = sock.recv(256)
            if not chunk:
                break
            reply += chunk
    return reply.decode().strip()


class Intake(Base):
    def listener(self, key=None, **kwargs):
        key = key or gkh.LockedKey()
        loaded = threading.Event()
        kwargs.setdefault("tmpfs_check", lambda d: True)
        lst = gkh.KeyListener(str(self.sock_dir), key, loaded, **kwargs).start()
        self.addCleanup(lst.stop)
        return lst, key, loaded

    def test_a_good_key_loads_and_the_state_says_so(self):
        lst, key, loaded = self.listener()
        self.assertEqual(gkh.cmd_state(self.cfg), 0)
        self.assertIn("awaiting_key", self.out.getvalue())
        reply = send_raw(lst.path, KEY.encode())
        self.assertEqual(reply, f"loaded {FP[:4]}")
        self.assertTrue(key.loaded)
        self.assertTrue(loaded.is_set())
        self.out.seek(0)
        self.out.truncate(0)
        self.assertEqual(gkh.cmd_state(self.cfg), 0)
        self.assertEqual(self.out.getvalue().strip(), f"loaded {FP[:4]}")
        self.assert_no_key_in_logs()

    def test_bad_inputs_are_refused_and_nothing_loads(self):
        cases = {
            "short": KEY[:-2].encode(),
            "long": (KEY + "a").encode(),
            "not hex": ("g" * 64).encode(),
            "wrong fingerprint": OTHER_KEY.encode(),
        }
        for label, data in cases.items():
            with self.subTest(case=label):
                lst, key, loaded = self.listener()
                reply = send_raw(lst.path, data)
                self.assertTrue(reply.startswith("refused "), reply)
                self.assertFalse(key.loaded)
                self.assertFalse(loaded.is_set())
                self.assertNotIn(data.decode(), reply)
                lst.stop()
        self.assertNotIn(OTHER_KEY, self.out.getvalue())
        # Negative control for the fingerprint: expecting the other key's
        # fingerprint, the same delivery loads, so the refusal above is the check's.
        with mock.patch.dict(os.environ, {"LAKE_KEK_FINGERPRINT": OTHER_FP}):
            lst, key, _ = self.listener()
            self.assertEqual(send_raw(lst.path, OTHER_KEY.encode()), f"loaded {OTHER_FP[:4]}")

    def test_a_second_different_key_is_refused_and_the_first_stays(self):
        lst, key, _ = self.listener()
        self.assertTrue(send_raw(lst.path, KEY.encode()).startswith("loaded "))
        with mock.patch.dict(os.environ, {"LAKE_KEK_FINGERPRINT": OTHER_FP}):
            reply = send_raw(lst.path, OTHER_KEY.encode())
        self.assertEqual(reply, "refused a different key is already loaded")
        self.assertTrue(key.same_as(KEY.encode()))
        # The same key again is no change.
        self.assertEqual(send_raw(lst.path, KEY.encode()), f"loaded {FP[:4]}")
        # Negative control: without the comparison, the second key would replace the first.
        with mock.patch.object(gkh.LockedKey, "loaded", new=property(lambda self: False)), \
                mock.patch.dict(os.environ, {"LAKE_KEK_FINGERPRINT": OTHER_FP}):
            send_raw(lst.path, OTHER_KEY.encode())
        self.assertTrue(key.same_as(OTHER_KEY.encode()))

    def test_resending_the_same_key_answers_loaded_and_starts_no_run(self):
        # Security c90662 on #14170, pinned for the service (#14171): after a
        # restart of lake-key-load, or a second holder's prompt, the same key
        # again answers `loaded` and does not set the run event, so it starts
        # no second run; a different key is refused and the first stays.
        lst, key, loaded = self.listener()
        self.assertEqual(send_raw(lst.path, KEY.encode()), f"loaded {FP[:4]}")
        self.assertTrue(loaded.is_set())
        loaded.clear()
        self.assertEqual(send_raw(lst.path, KEY.encode()), f"loaded {FP[:4]}")
        self.assertFalse(loaded.is_set())
        self.assertTrue(key.same_as(KEY.encode()))
        with mock.patch.dict(os.environ, {"LAKE_KEK_FINGERPRINT": OTHER_FP}):
            reply = send_raw(lst.path, OTHER_KEY.encode())
        self.assertEqual(reply, "refused a different key is already loaded")
        self.assertFalse(loaded.is_set())
        self.assertTrue(key.same_as(KEY.encode()))
        self.assert_no_key_in_logs()
        # Negative control: a holder that installs the key again on a re-send
        # sets the event, and the assertion above would see it.
        with mock.patch.object(gkh.LockedKey, "loaded", new=property(lambda self: False)):
            self.assertEqual(send_raw(lst.path, KEY.encode()), f"loaded {FP[:4]}")
        self.assertTrue(loaded.is_set())

    def test_another_uid_is_refused(self):
        lst, key, _ = self.listener(peer_uid=lambda conn: os.getuid() + 1)
        self.assertEqual(send_raw(lst.path, KEY.encode()), "refused peer is not this container's user")
        self.assertFalse(key.loaded)
        # Negative control: the real peer check passes this process's own uid.
        lst.stop()
        lst, key, _ = self.listener()
        self.assertTrue(send_raw(lst.path, KEY.encode()).startswith("loaded "))

    def test_the_socket_needs_its_own_tmpfs(self):
        with self.assertRaises(gkh.HolderError):
            gkh.KeyListener(str(self.sock_dir), gkh.LockedKey(), threading.Event(),
                            tmpfs_check=lambda d: False).start()
        # The check reads mountinfo: the directory must be a tmpfs's own mount point.
        line = "36 25 0:32 / {d} rw,nosuid - {fs} tmpfs rw\n"
        info = self.tmp / "mountinfo"
        info.write_text(line.format(d=os.path.realpath(self.sock_dir), fs="tmpfs"))
        self.assertTrue(gkh.is_own_tmpfs(str(self.sock_dir), str(info)))
        info.write_text(line.format(d=os.path.realpath(self.sock_dir), fs="ext4"))
        self.assertFalse(gkh.is_own_tmpfs(str(self.sock_dir), str(info)))
        info.write_text(line.format(d=os.path.realpath(self.tmp), fs="tmpfs"))
        self.assertFalse(gkh.is_own_tmpfs(str(self.sock_dir), str(info)))
        # Negative control: with the check passing, it starts.
        self.listener()

    def test_a_key_that_cannot_be_locked_is_refused(self):
        key = gkh.LockedKey(mlock=lambda address, length: errno.EPERM)
        lst, key, loaded = self.listener(key=key)
        reply = send_raw(lst.path, KEY.encode())
        self.assertTrue(reply.startswith("refused cannot lock the key's memory"), reply)
        self.assertFalse(key.loaded)
        self.assertFalse(loaded.is_set())
        # Negative control: the real mlock locks the buffer and the key loads.
        lst.stop()
        lst, key, _ = self.listener()
        self.assertEqual(send_raw(lst.path, KEY.encode()), f"loaded {FP[:4]}")

    def test_accept_checks_before_sending_and_exits_by_outcome(self):
        lst, key, loaded = self.listener()
        # A refusal here sends nothing.
        self.assertEqual(gkh.cmd_accept(self.cfg, stdin=io.BytesIO(OTHER_KEY.encode())), 2)
        self.assertFalse(loaded.is_set())
        self.assertEqual(gkh.cmd_accept(self.cfg, stdin=io.BytesIO(KEY.encode())), 0)
        self.assertTrue(key.loaded)
        lst.stop()
        self.assertEqual(gkh.cmd_accept(self.cfg, stdin=io.BytesIO(KEY.encode())), 3)
        self.assert_no_key_in_logs()


# --- the children ----------------------------------------------------------------


class Children(Base):
    def runner(self, pull_code=0, make_run=True, links=True, ingest_code=0, link_code=0):
        children = {
            "pull": gkh.Child("pull", write_child(self.children_dir, "pull", pull_code,
                                                  PULL_EXTRA.format(make_run=make_run, links=links)), True),
            "ingest": gkh.Child("ingest", write_child(self.children_dir, "ingest", ingest_code), True),
            "link": gkh.Child("link", write_child(self.children_dir, "link", link_code), False),
        }
        key = gkh.LockedKey()
        key.install(KEY.encode(), FP[:4])
        self.addCleanup(key.wipe)
        return gkh.Runner(self.cfg, key, children=children), key

    def no_children_left(self):
        with self.assertRaises(ChildProcessError):
            os.waitpid(-1, os.WNOHANG)

    def files_holding_the_key(self) -> list[str]:
        # The stand-ins carry the key to compare against, so the scan covers
        # what a run writes: the staging and socket directories.
        found = []
        for path in [*self.staging.rglob("*"), *self.sock_dir.rglob("*")]:
            if path.is_file() and KEY.encode() in path.read_bytes():
                found.append(str(path))
        return found

    def test_the_key_goes_on_fd_3_only_to_the_keyed_children(self):
        runner, _ = self.runner()
        result = runner.run()
        self.assertEqual(result["outcome"], "ok")
        for name in ("pull", "ingest"):
            (report,) = reports(self.children_dir, name)
            self.assertTrue(report["fd3"], name)
            self.assertEqual(report["env_file"], "/dev/fd/3", name)
            self.assertIs(report["loaded"], True, name)
            self.assertFalse(report["env_has_key"], name)
            self.assertFalse(report["argv_has_key"], name)
        (link,) = reports(self.children_dir, "link")
        self.assertFalse(link["fd3"])
        self.assertIsNone(link["env_file"])
        self.assertEqual(self.files_holding_the_key(), [])
        self.no_children_left()
        self.assert_no_key_in_logs()

    def test_the_write_end_is_closed_once_the_key_is_written(self):
        # c90326 point 1. Each keyed stand-in reads fd 3 to EOF (kek_loader
        # reads the whole file), so a write end left open would hang the run.
        runner, _ = self.runner()
        done = threading.Event()
        thread = threading.Thread(target=lambda: (runner.run(), done.set()), daemon=True)
        thread.start()
        self.assertTrue(done.wait(20), "the run hung: a key pipe's write end stayed open")
        self.assertIsNone(runner.current_pid)
        self.no_children_left()
        # Negative control: an extra copy of the write end, held open, hangs it.
        runner, key = self.runner()
        held = []
        real_write = gkh.LockedKey.write_to

        def write_and_hold(self_key, fd):
            real_write(self_key, fd)
            if not held:  # the pull's pipe only
                held.append(os.dup(fd))

        done = threading.Event()
        with mock.patch.object(gkh.LockedKey, "write_to", write_and_hold):
            thread = threading.Thread(target=lambda: (runner.run(), done.set()), daemon=True)
            thread.start()
            self.assertFalse(done.wait(3))
            self.assertIsNotNone(runner.current_pid)
            for fd in held:
                os.close(fd)
            self.assertTrue(done.wait(20))
        self.no_children_left()

    def test_negative_control_a_key_in_the_environment_is_seen(self):
        real = gkh.child_env

        def leaky(cfg, keyed, base=None):
            env = real(cfg, keyed, base)
            env["LEAK"] = KEY
            return env

        runner, _ = self.runner()
        with mock.patch.object(gkh, "child_env", leaky):
            runner.run()
        (report,) = reports(self.children_dir, "pull")
        self.assertTrue(report["env_has_key"])

    def test_negative_control_a_keyed_link_would_get_fd_3(self):
        runner, _ = self.runner()
        runner.children["link"] = gkh.Child("link", runner.children["link"].script, True)
        runner.run()
        (link,) = reports(self.children_dir, "link")
        self.assertTrue(link["fd3"])

    def test_the_run_moves_links_and_removes_the_clear_export(self):
        runner, _ = self.runner()
        result = runner.run()
        self.assertEqual(result, {"outcome": "ok", "run_id": "20261213T030000Z-incremental",
                                  "counts": {"messages": 3, "deleted": 1}})
        self.assertFalse((self.staging / "runs" / result["run_id"]).exists())
        self.assertTrue((self.staging / "attachments-linked" / f"{result['run_id']}.json").exists())
        (link,) = reports(self.children_dir, "link")
        self.assertEqual(link["argv"], [str(self.staging / "runs" / result["run_id"] / "links.json")])

    def test_a_failed_ingest_keeps_the_run_and_skips_the_link(self):
        runner, _ = self.runner(ingest_code=1)
        result = runner.run()
        self.assertEqual(result["outcome"], "ingest_failed")
        self.assertTrue((self.staging / "runs" / result["run_id"] / "manifest.json").exists())
        self.assertEqual(reports(self.children_dir, "link"), [])

    def test_no_change_ingests_nothing(self):
        runner, _ = self.runner(make_run=False)
        self.assertEqual(runner.run()["outcome"], "no_change")
        self.assertEqual(reports(self.children_dir, "ingest"), [])

    def test_exit_3_stops_the_run_in_one_line_and_does_not_retry(self):
        runner, _ = self.runner(pull_code=3)
        holder = gkh.Holder(self.cfg, runner.key, threading.Event(), runner,
                            clock=lambda: datetime(2026, 12, 13, 3, 0, tzinfo=timezone.utc))
        before = len(self.log_lines())
        holder.scheduled(holder.clock())
        lines = self.log_lines()[before:]
        self.assertEqual(len(lines), 1)
        self.assertIn("re-consent", lines[0])
        self.assertEqual(len(reports(self.children_dir, "pull")), 1)
        self.assertEqual(reports(self.children_dir, "ingest"), [])
        self.assertEqual(reports(self.children_dir, "link"), [])
        self.assertEqual(gkh.read_last_run(self.staging)["outcome"], "reconsent")
        self.no_children_left()
        # Negative control: a pull that exits 0 goes on to the ingest.
        runner, _ = self.runner(pull_code=0)
        runner.run()
        self.assertEqual(len(reports(self.children_dir, "ingest")), 1)


# --- the day ---------------------------------------------------------------------


class Day(Base):
    def holder(self, loaded_key: bool, now: datetime, zone=UTC):
        cfg = gkh.Config(3, zone, str(self.sock_dir), self.staging, False)
        key = gkh.LockedKey()
        if loaded_key:
            key.install(KEY.encode(), FP[:4])
            self.addCleanup(key.wipe)
        runner = mock.Mock(spec=gkh.Runner)
        runner.run.return_value = {"outcome": "ok", "run_id": "r", "counts": {}}
        return gkh.Holder(cfg, key, threading.Event(), runner, clock=lambda: now,
                          started_at=datetime(2026, 12, 13, 1, 0, tzinfo=timezone.utc))

    def test_the_no_key_day_writes_one_line_and_starts_nothing(self):
        now = datetime(2026, 12, 13, 3, 0, tzinfo=timezone.utc)
        holder = self.holder(False, now)
        before = len(self.log_lines())
        holder.scheduled(now)
        lines = self.log_lines()[before:]
        self.assertEqual(len(lines), 1)
        self.assertIn("no key loaded since the start at 2026-12-13T01:00:00Z", lines[0])
        holder.runner.run.assert_not_called()
        self.assertEqual(gkh.read_last_run(self.staging)["outcome"], "no_key")
        # Negative control: with the key, the same hour runs.
        holder = self.holder(True, now)
        holder.scheduled(now)
        holder.runner.run.assert_called_once()

    def test_a_late_key_runs_once_today_only_when_today_has_not_completed(self):
        late = datetime(2026, 12, 13, 10, 0, tzinfo=timezone.utc)
        holder = self.holder(True, late)
        holder.key_loaded(late)
        holder.runner.run.assert_called_once()
        # Today now has a completed run: a second load does not run again.
        holder.runner.run.reset_mock()
        holder.key_loaded(late)
        holder.runner.run.assert_not_called()

    def test_a_skipped_no_key_day_still_catches_up(self):
        late = datetime(2026, 12, 13, 10, 0, tzinfo=timezone.utc)
        gkh.write_last_run(self.staging, {"date": "2026-12-13", "outcome": "no_key"})
        holder = self.holder(True, late)
        holder.key_loaded(late)
        holder.runner.run.assert_called_once()

    def test_a_key_before_the_hour_waits_for_it(self):
        early = datetime(2026, 12, 13, 1, 30, tzinfo=timezone.utc)
        holder = self.holder(True, early)
        holder.key_loaded(early)
        holder.runner.run.assert_not_called()

    def test_step_runs_at_the_hour_once(self):
        times = iter([datetime(2026, 12, 13, 2, 59, 59, tzinfo=timezone.utc),
                      datetime(2026, 12, 13, 3, 0, 0, tzinfo=timezone.utc)])
        holder = self.holder(True, datetime(2026, 12, 13, 3, 0, tzinfo=timezone.utc))
        holder.clock = lambda: next(times)
        holder.step()
        holder.runner.run.assert_called_once()


class Schedule(unittest.TestCase):
    def test_next_occurrence_same_day_and_next_day(self):
        at = datetime(2026, 12, 13, 2, 59, tzinfo=timezone.utc)
        self.assertEqual(gkh.next_occurrence(at, 3, UTC), datetime(2026, 12, 13, 3, 0, tzinfo=timezone.utc))
        at = datetime(2026, 12, 13, 3, 0, tzinfo=timezone.utc)
        self.assertEqual(gkh.next_occurrence(at, 3, UTC), datetime(2026, 12, 14, 3, 0, tzinfo=timezone.utc))

    def test_each_wait_is_computed_fresh_across_a_dst_change(self):
        # Berlin moves to summer time on 2027-03-28: 03:00 local is 02:00Z the
        # day before and 01:00Z that day.
        after_run = datetime(2027, 3, 27, 2, 30, tzinfo=timezone.utc)  # 03:30 CET
        nxt = gkh.next_occurrence(after_run, 3, BERLIN)
        self.assertEqual(nxt, datetime(2027, 3, 28, 1, 0, tzinfo=timezone.utc))
        # Negative control: a fixed 24 h from the last start drifts an hour.
        self.assertNotEqual(datetime(2027, 3, 27, 2, 0, tzinfo=timezone.utc) + timedelta(hours=24), nxt)
        # And back to winter time on 2027-10-31.
        nxt = gkh.next_occurrence(datetime(2027, 10, 30, 2, 0, tzinfo=timezone.utc), 3, BERLIN)
        self.assertEqual(nxt, datetime(2027, 10, 31, 2, 0, tzinfo=timezone.utc))

    def test_the_hour_and_zone_come_from_the_file_not_the_environment(self):
        # c90326 point 2. The holder reads no variable for its schedule.
        cfg = gkh.load_config()
        with mock.patch.dict(os.environ, {"GMAIL_HOLDER_HOUR": "11", "HOUR": "11", "TZ": "Asia/Tokyo",
                                          "GMAIL_HOLDER_TIMEZONE": "Asia/Tokyo"}):
            self.assertEqual(gkh.load_config(), cfg)
        # Negative control: a different file does change it.
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as fh:
            json.dump({"hour": 11, "timezone": "Asia/Tokyo", "socket_dir": "/run/x", "staging_dir": "/s"}, fh)
        self.addCleanup(os.unlink, fh.name)
        self.assertNotEqual(gkh.load_config(Path(fh.name)), cfg)

    def test_the_repository_config_loads_and_a_bad_hour_is_refused(self):
        cfg = gkh.load_config()
        self.assertTrue(0 <= cfg.hour <= 23)
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as fh:
            json.dump({"hour": 24, "timezone": "UTC", "socket_dir": "/run/x", "staging_dir": "/s"}, fh)
        self.addCleanup(os.unlink, fh.name)
        with self.assertRaises(gkh.HolderError):
            gkh.load_config(Path(fh.name))


# --- logs -------------------------------------------------------------------------


class Logs(unittest.TestCase):
    def test_both_excepthooks_print_the_class_only(self):
        secret = "a-value-that-must-not-print"
        out = io.StringIO()
        saved = (sys.excepthook, threading.excepthook)
        self.addCleanup(lambda: (setattr(sys, "excepthook", saved[0]),
                                 setattr(threading, "excepthook", saved[1])))
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            gkh.install_excepthooks()
            try:
                raise ValueError(secret)
            except ValueError:
                sys.excepthook(*sys.exc_info())

            def boom():
                raise KeyError(secret)

            t = threading.Thread(target=boom, name="a worker")
            t.start()
            t.join()
        text = out.getvalue()
        self.assertIn("ValueError", text)
        self.assertIn("KeyError", text)
        self.assertNotIn(secret, text)
        # Negative control: Python's own hook prints the value.
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            try:
                raise ValueError(secret)
            except ValueError:
                sys.__excepthook__(*sys.exc_info())
        self.assertIn(secret, err.getvalue())

    def test_the_summary_parse_keeps_the_run_id_and_numbers_only(self):
        run_id, counts = gkh.parse_summary(
            "gmail pull: mode=incremental run_id=20261213T030000Z-full messages=3 refused_parts=m1:p2:too_big\n")
        self.assertEqual(run_id, "20261213T030000Z-full")
        self.assertEqual(counts, {"messages": 3})
        self.assertEqual(gkh.parse_summary("gmail pull: messages=0 (no change; nothing to ingest)")[0], None)


if __name__ == "__main__":
    unittest.main(verbosity=2)
