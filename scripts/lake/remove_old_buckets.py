"""Delete every object in the two old lake buckets, once V1 has validated the
per-layer move (system_3 #13808, #12991-V1/#13786).

Run by `lake-skeleton.sh remove-old-buckets`, in a stop window, inside the
duckdb client. The shell verb does what needs the host: it refuses unless
`move-layers` left the old bucket names, takes the promotion and catalog
locks, refuses while a lake writer runs, creates a throwaway Garage key with
read and write on the two old buckets only, and deletes that key on every way
out. This script does what needs the object store: it checks, then deletes.

Why a throwaway key. The old upload bucket holds `sensitivity=high` uploads
that were waiting at move time: `move-layers` (#12991-A2) copies them out and
keeps the originals, so they sit on disk as plaintext until this verb deletes
the bucket. No standing key has ever been granted write here (`old_buckets_revoke`
took every grant off both old buckets when the move finished), and this verb
must not be the first: a key made for this run only, read and write on these
two buckets, deleted the moment the run ends, whatever it ends with.

The steps:
  check   every object in both old buckets against the move-and-restore
          record: `move-layers/moves.tsv` (system_3 #12991-A2) plus every
          `restore-rows/*/restore.tsv` (#12526), both written by
          `move_layers.Move`-shaped rows keyed by the SOURCE bucket and key,
          since that is the old bucket's own key. An object not in that
          record, or whose stored bytes no longer hash to what the record
          copied, stops the run here: its key and size are printed, and
          NEITHER bucket loses an object. There is no override; an operator
          who wants such an object gone deletes it by name, as a separate act
          (analyst c89744 on this task: an uncatalogued blob such as
          DS-2026-0001's six, before #12526 restored their rows, is exactly
          this case).
  delete  only once both buckets check clean: every object in the old upload
          bucket, then every object in the old lake bucket, each as one or
          more `delete_objects` calls (up to the API's own limit of 1000 keys
          a call). Re-lists each bucket afterward and raises if anything is
          left, so a partial batch failure is never reported as done.

The bucket themselves, and Garage's own unfinished-multipart-upload records,
are not this script's job: `garage bucket cleanup-incomplete-uploads` and
`garage bucket delete` are admin operations, on the admin API no S3 key
reaches, and the shell verb runs them after this script returns 0.
"""

from __future__ import annotations

import argparse
import glob
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import move_layers as ml  # noqa: E402

MOVE_RUN_DIR = "move-layers"
RESTORE_RUN_DIR = "restore-rows"
RESTORE_FILE = "restore.tsv"
#: The mounted 0600 credentials file (as lake_restore_compare.py's CREDS_PATH):
#: never through the container's environment, so `docker inspect` and
#: /proc/<pid>/environ show nothing (security c98129 on system_3 #14251,
#: applied here per security c101180 on #13808).
CREDS_PATH = "/secrets/creds"
_DELETE_BATCH = 1000


class RemoveError(RuntimeError):
    """The removal cannot go on. The message says what is unchanged."""


# --------------------------------------------------------------------------
# The move-and-restore record
# --------------------------------------------------------------------------


def record_paths(run_root: str) -> list[str]:
    """Every record file under `run_root`: the move list, then every restore
    list, oldest dataset-version directory name first (sorted, for a
    deterministic read order; the record is a plain union, so order never
    changes what it clears)."""
    paths = [os.path.join(run_root, MOVE_RUN_DIR, ml.MOVES_FILE)]
    paths += sorted(glob.glob(os.path.join(run_root, RESTORE_RUN_DIR, "*", RESTORE_FILE)))
    return paths


def copied_record(run_root: str) -> dict[tuple[str, str], str]:
    """(bucket, key) -> the sha256 of its stored bytes, for every object a
    move or a restore copied out of an old bucket. Keyed by the SOURCE side
    (`Move.src_bucket`, `Move.src_key`): that is the old bucket's own key, and
    the hash a plan recorded there before it was ever copied anywhere.

    Refuses if no record file exists at all: a lake with no `move-layers`
    record has not been moved, and this verb is for one that has.
    """
    record: dict[tuple[str, str], str] = {}
    found_any = False
    for path in record_paths(run_root):
        if not os.path.exists(path):
            continue
        found_any = True
        for m in ml.read_moves(path):
            record[(m.src_bucket, m.src_key)] = m.sha256
    if not found_any:
        raise RemoveError(f"no move or restore record under {run_root}; nothing was checked")
    return record


# --------------------------------------------------------------------------
# The object store
# --------------------------------------------------------------------------


def list_objects(s3, bucket: str) -> list[tuple[str, int]]:
    """Every (key, size) in `bucket`."""
    out = []
    for page in s3.get_paginator("list_objects_v2").paginate(Bucket=bucket):
        out.extend((o["Key"], o["Size"]) for o in page.get("Contents", []))
    return out


def unlisted(s3, bucket: str, record: dict[tuple[str, str], str]) -> list[tuple[str, int, str]]:
    """(key, size, reason) for every object in `bucket` the record does not
    clear. Reads only; deletes nothing, whatever it finds."""
    bad = []
    for key, size in list_objects(s3, bucket):
        want = record.get((bucket, key))
        if want is None:
            bad.append((key, size, "not in the move or restore record"))
            continue
        got = ml.stored_sha256(s3, bucket, key)
        if got != want:
            bad.append((key, size, f"stored sha256 is {got}, the record says {want}"))
    return bad


def delete_all(s3, bucket: str) -> int:
    """Delete every object in `bucket`, in batches of `_DELETE_BATCH`. Returns
    the count deleted. Raises and leaves the rest if any key in a batch is
    reported not deleted, and raises if the bucket is not empty afterward."""
    keys = [k for k, _ in list_objects(s3, bucket)]
    deleted = 0
    for i in range(0, len(keys), _DELETE_BATCH):
        chunk = keys[i:i + _DELETE_BATCH]
        resp = s3.delete_objects(
            Bucket=bucket, Delete={"Objects": [{"Key": k} for k in chunk], "Quiet": False}
        )
        errors = resp.get("Errors") or []
        if errors:
            e = errors[0]
            raise RemoveError(
                f"{bucket}: {len(errors)} object(s) did not delete "
                f"(e.g. {e['Key']}: {e.get('Message')}); {deleted} deleted before this batch"
            )
        deleted += len(resp.get("Deleted") or [])
    left = list_objects(s3, bucket)
    if left:
        raise RemoveError(f"{bucket}: {len(left)} object(s) remain after deleting {deleted}; stopped")
    return deleted


# --------------------------------------------------------------------------
# The run
# --------------------------------------------------------------------------


def run(*, s3, run_root: str, old_bucket: str, old_upload_bucket: str, out=print) -> int:
    """Check both old buckets, deleting nothing; only once both are clean does
    either lose an object, the upload bucket first."""
    record = copied_record(run_root)
    bad = {
        bucket: found
        for bucket in (old_upload_bucket, old_bucket)
        if (found := unlisted(s3, bucket, record))
    }
    if bad:
        for bucket, found in bad.items():
            out(f"refusing: {bucket} holds {len(found)} object(s) no record clears:")
            for key, size, reason in found[:50]:
                out(f"  {key}  ({size} bytes)  {reason}")
        raise RemoveError(
            "an old bucket holds an object the move or a restore did not copy; nothing was "
            "deleted. Copy or delete it by hand, as a separate act; there is no override."
        )
    out(f"check: {old_upload_bucket} and {old_bucket} hold only objects the record clears")

    for bucket in (old_upload_bucket, old_bucket):
        n = delete_all(s3, bucket)
        out(f"delete: {bucket}: {n} object(s) deleted, 0 remain")
    return 0


def read_creds(path: str = CREDS_PATH) -> dict[str, str]:
    """KEY=VALUE lines from the mounted 0600 file. Never from os.environ
    (security c101180 on system_3 #13808)."""
    out = {}
    with open(path) as f:
        for line in f:
            line = line.rstrip("\n")
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                out[k] = v
    return out


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(
        description="Delete every object in the two old lake buckets (#13808)."
    )
    parser.add_argument("command", choices=["run"])
    parser.add_argument("--old-bucket", required=True)
    parser.add_argument("--old-upload-bucket", required=True)
    parser.add_argument("--run-dir", required=True)
    parser.add_argument("--creds", default=CREDS_PATH, help="the mounted 0600 credentials file")
    args = parser.parse_args(argv)
    if args.old_bucket == args.old_upload_bucket:
        print("refusing: --old-bucket and --old-upload-bucket name the same bucket", file=sys.stderr)
        return 2

    creds = read_creds(args.creds)

    import boto3

    s3 = boto3.client(
        "s3", endpoint_url=f"http://{creds['LAKE_S3_ENDPOINT']}", region_name=creds["LAKE_S3_REGION"],
        aws_access_key_id=creds["AWS_ACCESS_KEY_ID"], aws_secret_access_key=creds["AWS_SECRET_ACCESS_KEY"],
    )
    try:
        return run(
            s3=s3, run_root=args.run_dir, old_bucket=args.old_bucket,
            old_upload_bucket=args.old_upload_bucket,
        )
    except RemoveError as exc:
        print(f"refusing: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
