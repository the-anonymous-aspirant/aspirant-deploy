"""The one catalog lock against a real Postgres (system_3 #14737).

Run by tests/lake_promoter_unit.sh in the unit image, joined to a throwaway
Postgres container's network namespace (no bridge, no veth: #14289), as
`LOCK_TEST_DSN`. Every name and password is invented for the run.

What a stub cannot show:

1. A held lock refuses a second session, and the second takes it once the
   first lets go.
2. A session that dies without unlocking frees the lock: a killed promoter
   or verb cannot leave the catalog locked.
3. A keyed run and a `--normal-only` run, each through `promote()` with a
   real `CatalogLock`, never commit at once: their catalog writes do not
   interleave, and the normal-only run that finds the lock held skips.
4. The bash verbs' literal and `LOCK_KEY` name one lock: a `psql` session
   holding `CATALOG_LOCK_KEY` from lake-skeleton.sh makes `CatalogLock` busy.
"""

from __future__ import annotations

import hashlib
import io
import json
import os
import re
import sys
import tempfile
import threading
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "scripts"))
sys.path.insert(0, str(REPO / "scripts" / "kek"))
sys.path.insert(0, str(REPO / "scripts" / "lake"))

import catalog_lock  # noqa: E402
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

DSN = os.environ["LOCK_TEST_DSN"]
FAILS = 0


def check(label, ok, detail=""):
    global FAILS
    print(f"[{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f" — {detail}"))
    if not ok:
        FAILS += 1


def busy(wait_s=0.0) -> bool:
    try:
        with catalog_lock.CatalogLock(DSN, wait_s=wait_s, poll_s=0.2):
            return False
    except catalog_lock.LockBusy:
        return True


def test_held_lock_refuses_a_second_session():
    with catalog_lock.CatalogLock(DSN):
        check("1. a held lock refuses a second session", busy())
        conn = catalog_lock.connect(DSN, "probe")
        try:
            row = conn.execute(
                "SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a USING (pid)"
                " WHERE l.locktype = 'advisory' AND a.application_name = 'lake-promote-lock'"
            ).fetchone()
        finally:
            conn.close()
        check("1. pg_locks shows it held by the lake-promote-lock session", row[0] == 1, str(row))
    check("1. once let go, a second session takes it", not busy())


def test_a_dead_session_frees_the_lock():
    lock = catalog_lock.CatalogLock(DSN)
    lock.__enter__()
    check("2. held", busy())
    # A killed holder: its connection ends with no unlock sent.
    lock._conn.close()
    deadline = time.monotonic() + 10
    while busy() and time.monotonic() < deadline:
        time.sleep(0.2)
    check("2. a session that dies without unlocking frees the lock", not busy())


class TimedStore:
    """A catalog store that records when each write starts and ends."""

    def __init__(self, name, log, hold_s):
        self.name, self.log, self.hold_s = name, log, hold_s

    def check_tables(self):
        pass

    def ensure_tables(self):
        pass

    def known_sha256(self):
        return set()

    def _write(self, what):
        self.log.append((self.name, "start", what, time.monotonic()))
        time.sleep(self.hold_s)
        self.log.append((self.name, "end", what, time.monotonic()))

    def add_asset(self, row):
        self._write("asset")

    def add_run(self, row):
        self._write("run")


class MemS3:
    def __init__(self, objects):
        self.objects = dict(objects)
        self.mu = threading.Lock()

    def get_paginator(self, name):
        s3 = self

        class P:
            def paginate(self, Bucket, Prefix, Delimiter):
                with s3.mu:
                    ids = sorted({k[len(Prefix):].split("/")[0] for (b, k) in s3.objects
                                  if b == Bucket and k.startswith(Prefix)})
                yield {"CommonPrefixes": [{"Prefix": f"{Prefix}{i}/"} for i in ids]}
        return P()

    def get_object(self, Bucket, Key):
        with self.mu:
            return {"Body": io.BytesIO(self.objects[(Bucket, Key)])}

    def put_object(self, Bucket, Key, Body):
        with self.mu:
            self.objects[(Bucket, Key)] = Body.read()

    def copy_object(self, Bucket, Key, CopySource):
        with self.mu:
            self.objects[(Bucket, Key)] = self.objects[(CopySource["Bucket"], CopySource["Key"])]

    def delete_object(self, Bucket, Key):
        with self.mu:
            self.objects.pop((Bucket, Key), None)


def staged(uploads):
    objects = {}
    for upload_id, bucket, data in uploads:
        manifest = {"claimed_sha256": hashlib.sha256(data).hexdigest(), "bucket": bucket,
                    "sensitivity": "normal" if bucket == "docs" else "high",
                    "source_filename": f"{upload_id}.txt", "mime": "text/plain",
                    "size_bytes": len(data), "upload_time": "2026-12-26T09:00:00Z"}
        objects[("landing", f"uploads/{upload_id}/object")] = data
        objects[("landing", f"uploads/{upload_id}/manifest.json")] = json.dumps(manifest).encode()
    return objects


def test_keyed_and_normal_runs_never_commit_at_once():
    kek = os.urandom(32)
    uploads = [(f"h{i}", "medical", f"high {i}".encode()) for i in range(3)]
    uploads += [(f"n{i}", "docs", f"normal {i}".encode()) for i in range(3)]
    log: list = []
    spool = tempfile.mkdtemp(prefix="lockpg")
    keyed_s3, normal_s3 = MemS3(staged(uploads)), MemS3(staged(uploads))
    started = threading.Event()

    def keyed():
        store = TimedStore("keyed", log, 0.3)
        real_write = store._write

        def first_write(what):
            started.set()
            real_write(what)
        store._write = first_write
        lps.promote_keyed(s3=keyed_s3, landing_bucket="landing", bucket="raw", store=store,
                          kek=kek, expected_fingerprint=lps.fingerprint(kek),
                          catalog_lock=catalog_lock.CatalogLock(DSN, wait_s=60),
                          drive=lps.NoDriveRecords(),
                          spool_dir=spool)

    def normal(wait_s):
        store = TimedStore("normal", log, 0.3)
        try:
            lps.promote(s3=normal_s3, landing_bucket="landing", bucket="raw", store=store,
                        normal_only=True, catalog_lock=catalog_lock.CatalogLock(DSN, wait_s=wait_s),
                        spool_dir=spool)
            return "ran"
        except catalog_lock.LockBusy:
            return "skipped"

    t = threading.Thread(target=keyed)
    t.start()
    started.wait(10)
    # The cron's mode: no wait. It finds the keyed run holding the lock.
    check("3. a --normal-only run while a keyed run commits is skipped", normal(0) == "skipped")
    # A waiting normal run (as a test only; the cron never waits) runs after.
    result = normal(60)
    t.join(60)
    check("3. a normal run that waits runs once the keyed run lets go", result == "ran")
    keyed_spans = [e[3] for e in log if e[0] == "keyed"]
    normal_spans = [e[3] for e in log if e[0] == "normal"]
    disjoint = bool(keyed_spans) and bool(normal_spans) and (
        max(keyed_spans) <= min(normal_spans) or max(normal_spans) <= min(keyed_spans))
    check("3. the keyed run's catalog writes and the normal run's never interleave", disjoint,
          str([(e[0], e[1], e[2]) for e in log]))
    # Negative control: the same two runs with no lock do interleave.
    log.clear()
    keyed_s3, normal_s3 = MemS3(staged(uploads)), MemS3(staged(uploads))
    a = threading.Thread(target=lambda: lps.promote(
        s3=keyed_s3, landing_bucket="landing", bucket="raw", store=TimedStore("keyed", log, 0.3),
        kek=kek, high_only=True, spool_dir=spool))
    b = threading.Thread(target=lambda: lps.promote(
        s3=normal_s3, landing_bucket="landing", bucket="raw", store=TimedStore("normal", log, 0.3),
        normal_only=True, spool_dir=spool))
    a.start(); b.start(); a.join(60); b.join(60)  # noqa: E702
    names = [e[0] for e in log if e[1] == "start"]
    check("3. negative control: without the lock the two runs' writes interleave",
          names != sorted(names) and names != sorted(names, reverse=True), str(names))


def test_bash_literal_names_the_same_lock():
    text = (REPO / "scripts" / "lake-skeleton.sh").read_text()
    m = re.search(r"^CATALOG_LOCK_KEY=(\d+)$", text, re.MULTILINE)
    check("4. lake-skeleton.sh declares CATALOG_LOCK_KEY", m is not None)
    if not m:
        return
    check("4. the bash literal equals LOCK_KEY", int(m.group(1)) == catalog_lock.LOCK_KEY,
          f"{m.group(1)} vs {catalog_lock.LOCK_KEY}")
    # The verbs' own statement, held in a session of its own, makes the promoter busy.
    holder = catalog_lock.connect(DSN, "bash-verb-stand-in")
    try:
        holder.execute(f"SELECT pg_try_advisory_lock({m.group(1)})")
        check("4. a session holding the bash key makes CatalogLock busy", busy())
    finally:
        holder.close()
    deadline = time.monotonic() + 10
    while busy() and time.monotonic() < deadline:
        time.sleep(0.2)
    check("4. and free once that session ends", not busy())


if __name__ == "__main__":
    for test in (test_held_lock_refuses_a_second_session, test_a_dead_session_frees_the_lock,
                 test_keyed_and_normal_runs_never_commit_at_once, test_bash_literal_names_the_same_lock):
        test()
    print(f"lock against a real Postgres: {'all passed' if FAILS == 0 else f'{FAILS} failed'}")
    sys.exit(1 if FAILS else 0)
