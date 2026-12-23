"""Drive scripts/lake/restore_rows.py against moto's S3 server and a real DuckLake.

system_3 #12526. Each case builds a lake the way the live one got here:
  1. ingested in the layout before #12991 (one bucket, raw files at
     bronze/blobs/sha256/<ab>/<cd>/<sha256>), with a six-row dataset, a
     second dataset, its ingest runs and another table;
  2. reseeded: asset_inventory and ingest_runs dropped and recreated, the
     six rows not put back, ingest_runs gaining the failure_reason column
     the older table lacks (#10513, #11048);
  3. moved by move_layers.py, which copies only what live rows name, so the
     six raw files stay in the old bucket.
Then restore_rows.py puts the six back from the snapshot before the reseed.

The cases:
- a full restore: the rows field for field as at that snapshot, only the key
  rewritten; their files byte-identical at the raw keys; their ingest run
  back; every other table's count unchanged; a second run does nothing;
- a corrupted copy stops before the catalog, and a re-run finishes;
- a raw key already holding other bytes refuses before any copy;
- counts that move other than planned roll the transaction back;
- a row under a key of another shape refuses before any copy;
- a dataset with no row at that snapshot refuses;
- main's refusals.

Every byte is invented (§11.0 house style).
"""

from __future__ import annotations

import hashlib
import logging
import os
import sys
import tempfile
from datetime import datetime

import boto3
import duckdb
from moto.server import ThreadedMotoServer

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "scripts", "lake"))
import catalog  # noqa: E402
import layout  # noqa: E402
import move_layers as ml  # noqa: E402
import restore_rows as rr  # noqa: E402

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


PORT = 5124  # not move-layers' 5123, so the two can run side by side
ENDPOINT = f"127.0.0.1:{PORT}"
LOST = "DS-2999-0001"
KEPT = "DS-2999-0002"
_N = iter(range(1, 999))

# ingest_runs as it was before failure_reason was added (#11048).
OLD_RUNS_COLUMNS = catalog.INGEST_RUNS_COLUMNS.replace(", failure_reason VARCHAR", "")
assert OLD_RUNS_COLUMNS != catalog.INGEST_RUNS_COLUMNS


def sha(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


def old_key(digest: str) -> str:
    return f"{ml.OLD_BLOB_PREFIX}{digest[:2]}/{digest[2:4]}/{digest}"


def raises(fn, exc):
    try:
        fn()
    except exc as e:
        return e
    return None


class Lake:
    def __init__(self, tmp):
        n = next(_N)
        self.old, self.old_landing = f"lake-skeleton-bronze-{n}", f"lake-skeleton-staging-{n}"
        self.buckets = {layer: f"lake-{layer}-{n}" for layer in layout.LAYERS}
        self.meta = os.path.join(tmp, f"meta-{n}.ducklake")
        self.run_dir = os.path.join(tmp, f"run-{n}")
        os.makedirs(self.run_dir)
        self.s3 = boto3.client("s3", endpoint_url=f"http://{ENDPOINT}", region_name="us-east-1",
                               aws_access_key_id="testing", aws_secret_access_key="testing")
        for b in [self.old, self.old_landing, *self.buckets.values()]:
            self.s3.create_bucket(Bucket=b)

    def connect(self, data_path):
        con = duckdb.connect()
        for ext in ("httpfs", "ducklake"):
            con.execute(f"LOAD {ext}")
        con.execute(
            f"CREATE OR REPLACE SECRET moto (TYPE s3, KEY_ID 'testing', SECRET 'testing', "
            f"ENDPOINT '{ENDPOINT}', REGION 'us-east-1', URL_STYLE 'path', USE_SSL false)"
        )
        options = "DATA_INLINING_ROW_LIMIT 0" + (f", DATA_PATH '{data_path}'" if data_path else "")
        con.execute(f"ATTACH 'ducklake:{self.meta}' AS lake ({options})")
        return con

    def _asset(self, con, plain, dataset, when, run_id, n, key=None):
        d = sha(plain)
        stored = b"AOBJ\x01FAKE-CIPHERTEXT-" + plain
        self.s3.put_object(Bucket=self.old, Key=old_key(d), Body=stored)
        self.stored[d] = stored
        con.execute(
            f"INSERT INTO lake.main.asset_inventory ({', '.join(catalog.ASSET_INVENTORY_FIELDS)}) "
            f"VALUES ({', '.join(['?'] * len(catalog.ASSET_INVENTORY_FIELDS))})",
            [d, key or old_key(d), f"/synthetic/{n}.txt", "text/plain", len(plain), "note",
             "high" if n % 2 else "normal", f"FAKE-WRAPPED-DEK-{n}", when, run_id, dataset,
             "classifier", "standard", "XX", 1],
        )
        return d

    def build(self, odd_key=False):
        con = self.connect(f"s3://{self.old}/bronze/")
        con.execute(f"CREATE TABLE lake.main.asset_inventory ({catalog.ASSET_INVENTORY_COLUMNS})")
        con.execute(f"CREATE TABLE lake.main.ingest_runs ({OLD_RUNS_COLUMNS})")
        self.stored = {}
        self.lost = [
            self._asset(con, f"SYNTHETIC lost note {i}".encode(), LOST, datetime(2999, 1, 2 + i, 3, 4, 5),
                        "run-lost", i, key="somewhere/else" if odd_key and i == 0 else None)
            for i in range(6)
        ]
        self.kept = self._asset(con, b"SYNTHETIC kept note", KEPT, datetime(2999, 5, 6), "run-kept", 7)
        for run_id, dataset in (("run-lost", LOST), ("run-kept", KEPT)):
            con.execute(
                "INSERT INTO lake.main.ingest_runs VALUES (?, 'synthetic', ?, 1.5, 6, 600, 'success', ?, 'v0', 1, 3, 3)",
                [run_id, datetime(2999, 1, 1), dataset],
            )
        con.execute("CREATE TABLE lake.main.extracted_text AS SELECT 'FAKE' AS content, range AS page FROM range(5)")
        self.version = con.execute(
            "SELECT max(snapshot_id) FROM __ducklake_metadata_lake.ducklake_snapshot").fetchone()[0]
        # The reseed (#10513): both tables dropped and recreated; the kept
        # dataset and its run come back, the lost one's do not.
        self.at_version = {t: self.rows(con, t, self.version) for t in (rr.ASSETS, rr.RUNS)}
        con.execute("DROP TABLE lake.main.asset_inventory")
        con.execute("DROP TABLE lake.main.ingest_runs")
        con.execute(f"CREATE TABLE lake.main.asset_inventory ({catalog.ASSET_INVENTORY_COLUMNS})")
        con.execute(f"CREATE TABLE lake.main.ingest_runs ({catalog.INGEST_RUNS_COLUMNS})")
        con.execute("INSERT INTO lake.main.asset_inventory SELECT * FROM lake.main.asset_inventory "
                    f"AT (VERSION => {self.version}) WHERE dataset_id = ?", [KEPT])
        con.execute("INSERT INTO lake.main.ingest_runs SELECT *, NULL FROM lake.main.ingest_runs "
                    f"AT (VERSION => {self.version}) WHERE run_id = 'run-kept'")
        con.close()
        # The move (#12991-A2): only what live rows name leaves the old bucket.
        rc = ml.run(connect=self.connect, s3=self.s3, run_dir=self.run_dir, old_bucket=self.old,
                    old_landing_bucket=self.old_landing, buckets=self.buckets,
                    new_data_path=layout.data_path(self.buckets["staging"]), out=lambda _l: None)
        assert rc == 0
        os.remove(os.path.join(self.run_dir, ml.MOVES_FILE))
        return self

    @staticmethod
    def rows(con, table, version=None):
        at = f" AT (VERSION => {version})" if version else ""
        cur = con.execute(f"SELECT * FROM lake.main.{table}{at} ORDER BY 1")
        cols = [d[0] for d in cur.description]
        return [dict(zip(cols, r)) for r in cur.fetchall()]

    def live(self):
        con = self.connect(None)
        out = {t: self.rows(con, t) for t in (rr.ASSETS, rr.RUNS)}
        out["counts"] = rr.table_counts(con)
        con.close()
        return out

    def raw_key(self, d):
        row = next(r for r in self.at_version[rr.ASSETS] if r["sha256"] == d)
        return layout.raw_key(row["dataset_id"], row["ingested_at"], d)

    def restore(self, dataset=LOST, version=None):
        lines = []
        rc = rr.run(connect=self.connect, s3=self.s3, run_dir=self.run_dir, old_bucket=self.old,
                    raw_bucket=self.buckets["raw"], dataset_id=dataset,
                    version=self.version if version is None else version, out=lines.append)
        return rc, lines


def test_the_lake_is_in_the_live_lakes_state(tmp):
    lake = Lake(tmp).build()
    live = lake.live()
    check("before: the live table holds only the kept dataset",
          [r["dataset_id"] for r in live[rr.ASSETS]] == [KEPT], str(live[rr.ASSETS]))
    check("before: the lost files are still in the old bucket, not in raw",
          all(ml.stored_sha256(lake.s3, lake.old, old_key(d)) for d in lake.lost)
          and ml.list_keys(lake.s3, lake.buckets["raw"], "") == [lake.raw_key(lake.kept)])


def test_full_restore(tmp):
    lake = Lake(tmp).build()
    before = lake.live()
    rc, lines = lake.restore()
    print("   " + "\n   ".join(lines))
    check("the restore returns 0", rc == 0)
    after = lake.live()
    got = {r["sha256"]: r for r in after[rr.ASSETS] if r["dataset_id"] == LOST}
    check("six rows of the lost dataset are live", len(got) == 6, str(len(got)))
    for want in lake.at_version[rr.ASSETS]:
        if want["dataset_id"] != LOST:
            continue
        d = want["sha256"]
        row = got.get(d, {})
        same = all(row.get(c) == v for c, v in want.items() if c != "object_key")
        check(f"row {d[:8]}... matches the snapshot field for field, wrapped DEK included", same,
              f"{row} vs {want}")
        check(f"row {d[:8]}... names its raw key", row.get("object_key") == lake.raw_key(d), row.get("object_key"))
        body = lake.s3.get_object(Bucket=lake.buckets["raw"], Key=lake.raw_key(d))["Body"].read()
        check(f"file {d[:8]}... is byte-identical at its raw key", body == lake.stored[d])
    runs = {r["run_id"]: r for r in after[rr.RUNS]}
    want_run = next(r for r in lake.at_version[rr.RUNS] if r["run_id"] == "run-lost")
    check("the lost dataset's ingest run is back, field for field",
          all(runs.get("run-lost", {}).get(c) == v for c, v in want_run.items()), str(runs.get("run-lost")))
    check("its failure_reason, added after, reads NULL", runs.get("run-lost", {}).get("failure_reason") is None)
    check("the kept run is not doubled", sum(1 for r in after[rr.RUNS] if r["run_id"] == "run-kept") == 1)
    want_counts = dict(before["counts"])
    want_counts[f"main.{rr.ASSETS}"] += 6
    want_counts[f"main.{rr.RUNS}"] += 1
    check("only asset_inventory (+6) and ingest_runs (+1) changed count",
          after["counts"] == want_counts, f"{before['counts']} -> {after['counts']}")
    check("the counts are printed before and after",
          any(line.strip() == f"main.{rr.ASSETS}: 1 -> 7" for line in lines), "\n".join(lines))
    check("the old bucket was not written to: every old file is still there",
          all(ml.stored_sha256(lake.s3, lake.old, old_key(d)) == sha(lake.stored[d]) for d in lake.lost))
    check("the plan file lists six files",
          len(ml.read_moves(os.path.join(lake.run_dir, rr.RESTORE_FILE))) == 6)

    rc, lines = lake.restore()
    check("a second run returns 0 and finds nothing to do",
          rc == 0 and any("already live" in line for line in lines), "\n".join(lines))
    check("and changes no count", lake.live()["counts"] == after["counts"])


def test_corrupted_copy_stops_before_the_catalog(tmp):
    lake = Lake(tmp).build()
    before = lake.live()
    real_copy = lake.s3.copy
    victim = {}

    def corrupting_copy(src, bucket, key, *a, **k):
        if not victim:
            victim["key"] = key
            return lake.s3.put_object(Bucket=bucket, Key=key, Body=b"CORRUPTED")
        return real_copy(src, bucket, key, *a, **k)

    lake.s3.copy = corrupting_copy
    err = raises(lambda: lake.restore(), rr.RestoreError)
    lake.s3.copy = real_copy
    check("a corrupted copy stops the restore", err is not None)
    check("the error says the catalog is unchanged", err is not None and "unchanged" in str(err), str(err))
    check("and it is", lake.live() == before)
    rc, lines = lake.restore()
    check("a re-run copies over its own corrupt copy and finishes",
          rc == 0 and any("copy: 1 copied, 5 already in place" in line for line in lines), "\n".join(lines))
    body = lake.s3.get_object(Bucket=lake.buckets["raw"], Key=victim["key"])["Body"].read()
    check("and the repaired copy holds the right bytes", sha(body) in {sha(v) for v in lake.stored.values()})


def test_occupied_raw_key_refuses_before_a_copy(tmp):
    lake = Lake(tmp).build()
    before = lake.live()
    taken = lake.raw_key(lake.lost[3])
    lake.s3.put_object(Bucket=lake.buckets["raw"], Key=taken, Body=b"SYNTHETIC other bytes")
    err = raises(lambda: lake.restore(), rr.RestoreError)
    check("a raw key holding other bytes refuses", err is not None and taken in str(err), str(err))
    check("before any copy", sorted(ml.list_keys(lake.s3, lake.buckets["raw"], "")) ==
          sorted([lake.raw_key(lake.kept), taken]))
    check("its bytes are untouched",
          lake.s3.get_object(Bucket=lake.buckets["raw"], Key=taken)["Body"].read() == b"SYNTHETIC other bytes")
    check("and the catalog is unchanged", lake.live() == before)


def test_counts_that_move_otherwise_roll_back(tmp):
    lake = Lake(tmp).build()
    before = lake.live()
    real = rr.table_counts
    calls = {"n": 0}

    def drifting(con, catalog="lake"):
        counts = real(con, catalog)
        calls["n"] += 1
        if calls["n"] == 2:  # the "after" count inside the transaction
            counts["main.extracted_text"] += 1
        return counts

    rr.table_counts = drifting
    err = raises(lambda: lake.restore(), rr.RestoreError)
    rr.table_counts = real
    check("a count moving other than planned refuses", err is not None and "rolled back" in str(err), str(err))
    after = lake.live()
    check("the transaction rolled back: no row of the lost dataset is live",
          not any(r["dataset_id"] == LOST for r in after[rr.ASSETS]))
    check("and no count changed", after["counts"] == before["counts"])


def test_a_key_of_another_shape_refuses_before_a_copy(tmp):
    lake = Lake(tmp).build(odd_key=True)
    err = raises(lambda: lake.restore(), rr.RestoreError)
    check("a row under another key shape refuses", err is not None and "somewhere/else" in str(err), str(err))
    check("before any copy", ml.list_keys(lake.s3, lake.buckets["raw"], "") == [lake.raw_key(lake.kept)])
    check("and writes no plan file", not os.path.exists(os.path.join(lake.run_dir, rr.RESTORE_FILE)))


def test_a_dataset_with_no_rows_refuses(tmp):
    lake = Lake(tmp).build()
    err = raises(lambda: lake.restore(dataset="DS-2999-0009"), rr.RestoreError)
    check("a dataset with no row at the snapshot refuses", err is not None and "no row" in str(err), str(err))
    err = raises(lambda: lake.restore(version=lake.version + 9999), rr.RestoreError)
    check("a snapshot that does not exist refuses", err is not None, str(err))


def test_main_refusals():
    base = {layout.BUCKET_ENV[layer]: f"lake-{layer}" for layer in layout.LAYERS}
    args = ["run", "--dataset", LOST, "--version", "10", "--run-dir", "/nonexistent"]
    err = sys.stderr
    try:
        sys.stderr = open(os.devnull, "w")
        check("main refuses without the old bucket's name", rr.main(args, env=dict(base)) == 2)
        check("main refuses when the old bucket is a layer's bucket",
              rr.main(args, env={**base, "RESTORE_OLD_BUCKET": "lake-raw"}) == 2)
        check("main refuses in the single-bucket layout",
              rr.main(args, env={"LAKE_S3_BUCKET": "x", "RESTORE_OLD_BUCKET": "y"}) == 2)
        check("main refuses a dataset id of another shape",
              rr.main(["run", "--dataset", "DS-1; DROP", "--version", "10", "--run-dir", "/x"],
                      env={**base, "RESTORE_OLD_BUCKET": "old"}) == 2)
        check("main refuses version 0",
              rr.main(["run", "--dataset", LOST, "--version", "0", "--run-dir", "/x"],
                      env={**base, "RESTORE_OLD_BUCKET": "old"}) == 2)
    finally:
        sys.stderr.close()
        sys.stderr = err


def main():
    logging.getLogger("werkzeug").setLevel(logging.ERROR)
    server = ThreadedMotoServer(ip_address="127.0.0.1", port=PORT, verbose=False)
    server.start()
    try:
        with tempfile.TemporaryDirectory() as tmp:
            for label, case in (
                ("the built lake is in the live lake's state", test_the_lake_is_in_the_live_lakes_state),
                ("a full restore", test_full_restore),
                ("a corrupted copy stops before the catalog", test_corrupted_copy_stops_before_the_catalog),
                ("an occupied raw key refuses before a copy", test_occupied_raw_key_refuses_before_a_copy),
                ("counts that move otherwise roll back", test_counts_that_move_otherwise_roll_back),
                ("a key of another shape refuses before a copy", test_a_key_of_another_shape_refuses_before_a_copy),
                ("a dataset with no rows refuses", test_a_dataset_with_no_rows_refuses),
            ):
                print(f"\n{label}:")
                case(tmp)
        print("\nmain's refusals:")
        test_main_refusals()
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
