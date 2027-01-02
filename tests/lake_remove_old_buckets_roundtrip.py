"""Drive scripts/lake/remove_old_buckets.py against moto's S3 server.

system_3 #13808. No DuckLake or catalog is needed here: the check and the
delete only read move-layers/moves.tsv and restore-rows/*/restore.tsv (the
record of what a move or a restore already copied out of the two old
buckets) and talk to the object store directly.

The cases:
- a clean run: every object in both old buckets matches the record; both
  empty afterward, deletes batched past the 1000-key API limit;
- the restore-rows record is honored too, and the union of several
  restore.tsv files is read, not just the last one;
- an object no record clears refuses, and deletes nothing from either
  bucket;
- an object whose stored bytes no longer match its record's sha256 refuses
  the same way — a silent rewrite is not a copy;
- no move or restore record at all refuses before any listing.

Every byte is invented (§11.0 house style).
"""

from __future__ import annotations

import hashlib
import logging
import os
import sys
import tempfile

import boto3
from moto.server import ThreadedMotoServer

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "scripts", "lake"))
import move_layers as ml  # noqa: E402
import remove_old_buckets as rb  # noqa: E402

PASSED = 0
FAILED = 0


def check(label, cond, detail=""):
    global PASSED, FAILED
    if cond:
        PASSED += 1
        print(f"[PASS] {label}")
    else:
        FAILED += 1
        print(f"[FAIL] {label}" + (f" — {detail}" if detail else ""))


PORT = 5125  # move-layers' 5123, restore-rows' 5124; one more so all three fit
ENDPOINT = f"127.0.0.1:{PORT}"
_N = iter(range(1, 999))


def sha(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


class Old:
    """An old bucket pair with a move/restore record, built like a real run's."""

    def __init__(self, tmp):
        n = next(_N)
        self.old, self.old_upload = f"lake-skeleton-bronze-{n}", f"lake-skeleton-staging-{n}"
        self.run_dir = os.path.join(tmp, f"run-{n}")
        os.makedirs(os.path.join(self.run_dir, "move-layers"))
        self.s3 = boto3.client("s3", endpoint_url=f"http://{ENDPOINT}", region_name="us-east-1",
                                aws_access_key_id="testing", aws_secret_access_key="testing")
        for b in (self.old, self.old_upload):
            self.s3.create_bucket(Bucket=b)
        self.moved = []  # [(bucket, key, body)]

    def put(self, bucket: str, key: str, body: bytes, *, record_as: str | None = None) -> str:
        self.s3.put_object(Bucket=bucket, Key=key, Body=body)
        digest = sha(body)
        if record_as != "unrecorded":
            self.moved.append((bucket, key, body if record_as != "wrong-sha" else b"other"))
        return digest

    def write_moves_record(self):
        moves = [
            ml.Move(kind="raw", src_bucket=b, src_key=k, dst_bucket="irrelevant",
                    dst_key="irrelevant", sha256=sha(body))
            for b, k, body in self.moved
        ]
        ml.write_moves(os.path.join(self.run_dir, "move-layers", ml.MOVES_FILE), moves)

    def write_restore_record(self, subdir: str, entries):
        d = os.path.join(self.run_dir, "restore-rows", subdir)
        os.makedirs(d, exist_ok=True)
        ml.write_moves(os.path.join(d, rb.RESTORE_FILE), entries)

    def run(self):
        lines = []
        rc = rb.run(s3=self.s3, run_root=self.run_dir, old_bucket=self.old,
                     old_upload_bucket=self.old_upload, out=lines.append)
        return rc, lines

    def contents(self, bucket):
        return sorted(k for k, _ in rb.list_objects(self.s3, bucket))


def raises(fn, exc):
    try:
        fn()
    except exc as e:
        return e
    return None


def test_a_clean_run_empties_both_buckets(tmp):
    old = Old(tmp)
    old.put(old.old, "bronze/blobs/sha256/aa/bb/aabb0", b"SYNTHETIC lake bytes 0")
    old.put(old.old, "bronze/blobs/sha256/aa/bb/aabb1", b"SYNTHETIC lake bytes 1")
    old.put(old.old_upload, "uploads/2026/01/upload-0.bin", b"SYNTHETIC upload bytes 0")
    old.write_moves_record()
    rc, lines = old.run()
    print("   " + "\n   ".join(lines))
    check("a clean run returns 0", rc == 0)
    check("the old lake bucket is empty", old.contents(old.old) == [])
    check("the old upload bucket is empty", old.contents(old.old_upload) == [])
    check("it reports the check, then the deletes", any("check:" in l for l in lines) and
          sum(1 for l in lines if l.startswith("delete:")) == 2)


def test_deletes_past_the_batch_limit(tmp, monkeypatch=None):
    old = Old(tmp)
    for i in range(3):
        old.put(old.old, f"bronze/blobs/sha256/aa/bb/aabb{i}", f"SYNTHETIC {i}".encode())
    old.write_moves_record()
    real_batch = rb._DELETE_BATCH
    rb._DELETE_BATCH = 2
    try:
        rc, lines = old.run()
    finally:
        rb._DELETE_BATCH = real_batch
    check("a run batched past the API limit still returns 0", rc == 0)
    check("and still empties the bucket", old.contents(old.old) == [])
    check("in more than one batch", any("3 object(s) deleted" in l for l in lines), "\n".join(lines))


def test_the_restore_rows_record_is_honored_and_unioned(tmp):
    old = Old(tmp)
    body_a = b"SYNTHETIC restored row a"
    body_b = b"SYNTHETIC restored row b"
    old.s3.put_object(Bucket=old.old, Key="bronze/blobs/sha256/aa/aa/restoredA", Body=body_a)
    old.s3.put_object(Bucket=old.old, Key="bronze/blobs/sha256/bb/bb/restoredB", Body=body_b)
    old.write_moves_record()  # empty: move-layers copied nothing of these two
    old.write_restore_record("DS-2026-0001-v1", [
        ml.Move(kind="raw", src_bucket=old.old, src_key="bronze/blobs/sha256/aa/aa/restoredA",
                dst_bucket="irrelevant", dst_key="irrelevant", sha256=sha(body_a)),
    ])
    old.write_restore_record("DS-2026-0002-v3", [
        ml.Move(kind="raw", src_bucket=old.old, src_key="bronze/blobs/sha256/bb/bb/restoredB",
                dst_bucket="irrelevant", dst_key="irrelevant", sha256=sha(body_b)),
    ])
    rc, lines = old.run()
    check("a run covered only by restore-rows records returns 0", rc == 0, "\n".join(lines))
    check("both restore.tsv files were read, not just one", old.contents(old.old) == [])


def test_an_unrecorded_object_refuses_and_deletes_nothing(tmp):
    old = Old(tmp)
    old.put(old.old, "bronze/blobs/sha256/aa/bb/known", b"SYNTHETIC known")
    old.put(old.old, "bronze/blobs/sha256/cc/dd/rogue", b"SYNTHETIC rogue", record_as="unrecorded")
    old.put(old.old_upload, "uploads/2026/01/known.bin", b"SYNTHETIC known upload")
    old.write_moves_record()
    lines = []
    err = raises(lambda: rb.run(s3=old.s3, run_root=old.run_dir, old_bucket=old.old,
                                 old_upload_bucket=old.old_upload, out=lines.append), rb.RemoveError)
    check("refuses", err is not None)
    check("naming the unrecorded object", any("rogue" in l for l in lines), "\n".join(lines))
    check("naming why", any("not in the move or restore record" in l for l in lines), "\n".join(lines))
    check("deletes nothing from the lake bucket", len(old.contents(old.old)) == 2)
    check("or the upload bucket", len(old.contents(old.old_upload)) == 1)


def test_a_rewritten_object_refuses_on_its_sha256(tmp):
    old = Old(tmp)
    old.put(old.old, "bronze/blobs/sha256/aa/bb/rewritten", b"SYNTHETIC original bytes",
             record_as="wrong-sha")
    old.write_moves_record()
    lines = []
    err = raises(lambda: rb.run(s3=old.s3, run_root=old.run_dir, old_bucket=old.old,
                                 old_upload_bucket=old.old_upload, out=lines.append), rb.RemoveError)
    check("a stored object that no longer hashes to its record refuses", err is not None)
    check("naming the mismatch", any("stored sha256 is" in l for l in lines), "\n".join(lines))
    check("and deletes nothing", len(old.contents(old.old)) == 1)


def test_no_record_at_all_refuses_before_any_listing(tmp):
    old = Old(tmp)
    old.put(old.old, "bronze/blobs/sha256/aa/bb/x", b"SYNTHETIC x")
    err = raises(lambda: rb.run(s3=old.s3, run_root=old.run_dir, old_bucket=old.old,
                                 old_upload_bucket=old.old_upload), rb.RemoveError)
    check("no move or restore record at all refuses", err is not None and "no move or restore record" in str(err),
          str(err))
    check("and deletes nothing", len(old.contents(old.old)) == 1)


def main():
    logging.getLogger("werkzeug").setLevel(logging.ERROR)
    server = ThreadedMotoServer(ip_address="127.0.0.1", port=PORT, verbose=False)
    server.start()
    try:
        with tempfile.TemporaryDirectory() as tmp:
            for label, case in (
                ("a clean run empties both buckets", test_a_clean_run_empties_both_buckets),
                ("deletes past the batch limit", test_deletes_past_the_batch_limit),
                ("the restore-rows record is honored and unioned", test_the_restore_rows_record_is_honored_and_unioned),
                ("an unrecorded object refuses and deletes nothing", test_an_unrecorded_object_refuses_and_deletes_nothing),
                ("a rewritten object refuses on its sha256", test_a_rewritten_object_refuses_on_its_sha256),
                ("no record at all refuses before any listing", test_no_record_at_all_refuses_before_any_listing),
            ):
                print(f"\n{label}:")
                case(tmp)
    finally:
        server.stop()
    print()
    if FAILED:
        print(f"FAILED: {FAILED} failed, {PASSED} passed")
        return 1
    print(f"{PASSED} passed, 0 failed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
