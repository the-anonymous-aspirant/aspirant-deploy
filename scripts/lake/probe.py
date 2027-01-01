"""The Garage round-trip probe used by `lake_skeleton_verify.py` section 1.

Extracted so "write a probe object, read it back, then delete it" can be
tested without a live lake (system_3 #15399). The probe was written but
never deleted, so it sat in every layer bucket with no catalog row — and
`verify-at-rest` check 7 (every raw-bucket object has a catalog row) and
`restore-test` check 4 both fail closed on exactly that: an object in the
blob store the catalog does not know about. The delete is part of a correct
round trip, not cleanup, so its own failure has to be reported, not
swallowed — a probe nobody can confirm is gone is the same problem as one
left in place on purpose.

Pure apart from the two callables: `con` needs only `.execute(sql)` returning
something with `.fetchone()`, and `s3_client` needs only
`.delete_object(Bucket=..., Key=...)`. The real caller passes a DuckDB
connection and a boto3 S3 client; tests pass fakes.
"""

from __future__ import annotations

#: The key every layer bucket's probe is written under. Also the key the
#: stale, pre-fix probe already sits at in lake-raw — a fresh round trip
#: overwrites and then deletes that same object, clearing it as a side effect
#: of the next `verify` run rather than needing a separate one-time delete.
PROBE_KEY = "_probe/round_trip.parquet"


def round_trip_probe(con, s3_client, bucket, probe_key=PROBE_KEY):
    """Write, read back, then delete a probe object in `bucket`.

    Returns `(read_ok, read_detail, delete_ok, delete_detail)`. The two
    outcomes are independent: a correct read-back does not imply the delete
    succeeded, and a probe left behind because the delete failed is exactly
    the uncatalogued-object false alarm this module exists to close.
    """
    probe = f"s3://{bucket}/{probe_key}"
    con.execute(f"COPY (SELECT 42 AS answer, 'synthetic probe' AS note) TO '{probe}'")
    row = con.execute(f"SELECT answer, note FROM read_parquet('{probe}')").fetchone()
    read_ok = row == (42, "synthetic probe")
    read_detail = f"read back {row!r} from {probe}"

    try:
        s3_client.delete_object(Bucket=bucket, Key=probe_key)
        delete_ok, delete_detail = True, f"deleted {probe_key}"
    except Exception as exc:  # noqa: BLE001 — any failure must surface, not swallow
        delete_ok, delete_detail = False, f"{type(exc).__name__}: {exc}"

    return read_ok, read_detail, delete_ok, delete_detail
