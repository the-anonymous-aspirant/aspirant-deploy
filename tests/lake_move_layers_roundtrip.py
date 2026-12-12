"""Drive scripts/lake/move_layers.py against moto's S3 server and a real DuckLake.

system_3 #12991-A2 (#13783). Each case builds a lake in the layout before
#12991: one bucket, raw files at bronze/blobs/sha256/<ab>/<cd>/<sha256>,
tables under bronze/, uploads waiting in a second bucket under
bronze/staging/. The catalog's metadata is a local DuckDB file; its data,
like the raw files, is in moto's S3, which DuckDB's httpfs reaches over HTTP.

The cases:
- a full move: every object at its new key with the same bytes, the catalog
  pointing there, the gold_ tables in curated, and every table read back
  after the old bucket is emptied;
- a corrupted copy stops the move before the catalog changes;
- an interrupted copy, run again, copies only what is missing;
- a run that dies after commit (a) finishes on the next run;
- a catalog row under a key that is not the old shape refuses before a copy.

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


PORT = 5123
ENDPOINT = f"127.0.0.1:{PORT}"
OLD, OLD_LANDING = "lake-skeleton-bronze", "lake-skeleton-staging"
_N = iter(range(1, 999))


def new_buckets():
    n = next(_N)
    return {layer: f"lake-{layer}-{n}" for layer in layout.LAYERS}


def s3_client():
    return boto3.client("s3", endpoint_url=f"http://{ENDPOINT}", region_name="us-east-1",
                        aws_access_key_id="testing", aws_secret_access_key="testing")


def sha(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


def old_key(digest: str) -> str:
    return f"{ml.OLD_BLOB_PREFIX}{digest[:2]}/{digest[2:4]}/{digest}"


class Lake:
    """One old-layout lake: its buckets, its metadata file and a connect()."""

    def __init__(self, tmp):
        n = next(_N)
        self.old, self.old_landing = f"{OLD}-{n}", f"{OLD_LANDING}-{n}"
        self.buckets = new_buckets()
        self.meta = os.path.join(tmp, f"meta-{n}.ducklake")
        self.run_dir = os.path.join(tmp, f"run-{n}")
        os.makedirs(self.run_dir)
        self.s3 = s3_client()
        for b in [self.old, self.old_landing, *self.buckets.values()]:
            self.s3.create_bucket(Bucket=b)
        self.old_data_path = f"s3://{self.old}/bronze/"
        self.new_data_path = layout.data_path(self.buckets["staging"])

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

    def build(self):
        """Raw files (one 'encrypted', one unlabelled), tables with a delete
        file, a gold_ table, and two waiting uploads."""
        con = self.connect(self.old_data_path)
        con.execute(f"CREATE TABLE lake.main.asset_inventory ({catalog.ASSET_INVENTORY_COLUMNS})")
        self.blobs = {}
        specs = [
            (b"SYNTHETIC note one", "SYNTHETIC-DATASET", datetime(2999, 1, 2, 3, 4, 5), b"SYNTHETIC note one"),
            (b"SYNTHETIC note two", "explorer-upload:docs", datetime(2999, 2, 3), b"AOBJ\x01FAKE-CIPHERTEXT-two"),
            (b"SYNTHETIC note three", None, datetime(2999, 3, 4), b"SYNTHETIC note three"),
        ]
        for plain, dataset, when, stored in specs:
            d = sha(plain)
            self.s3.put_object(Bucket=self.old, Key=old_key(d), Body=stored)
            self.blobs[d] = (dataset, when, stored)
            con.execute(
                "INSERT INTO lake.main.asset_inventory (sha256, object_key, source_path, ingested_at, dataset_id) "
                "VALUES (?, ?, ?, ?, ?)", [d, old_key(d), "/synthetic/x", when, dataset],
            )
        con.execute("CREATE TABLE lake.main.extracted_text AS SELECT 'FAKE' AS content, range AS page FROM range(5)")
        con.execute("DELETE FROM lake.main.extracted_text WHERE page = 2")  # a delete file
        con.execute("CREATE TABLE lake.main.gold_timeline AS SELECT range AS month, 'FAKE' AS label FROM range(3)")
        con.close()
        for up in ("up-1111", "up-2222"):
            self.s3.put_object(Bucket=self.old_landing, Key=f"{ml.OLD_LANDING_PREFIX}{up}/object", Body=b"SYNTHETIC upload")
            self.s3.put_object(Bucket=self.old_landing, Key=f"{ml.OLD_LANDING_PREFIX}{up}/manifest.json", Body=b"{}")
        return self

    def run(self, **over):
        lines = []
        kwargs = dict(connect=self.connect, s3=self.s3, run_dir=self.run_dir, old_bucket=self.old,
                      old_landing_bucket=self.old_landing, buckets=self.buckets,
                      new_data_path=self.new_data_path, out=lines.append)
        kwargs.update(over)
        rc = ml.run(**kwargs)
        return rc, lines

    def catalog_state(self):
        con = self.connect(None)
        state = {
            "data_path": ml.catalog_data_path(con),
            "keys": sorted(r[0] for r in con.execute("SELECT object_key FROM lake.main.asset_inventory").fetchall()),
            "gold": ml.old_curated_tables(con),
        }
        con.close()
        return state


def raises(fn, exc):
    try:
        fn()
    except exc as e:
        return e
    return None


def test_full_move(tmp):
    lake = Lake(tmp).build()
    rc, lines = lake.run()
    print("   " + "\n   ".join(lines))
    check("the move returns 0", rc == 0)
    after = lake.catalog_state()
    check("the catalog's data path is the staging bucket", after["data_path"] == lake.new_data_path, after["data_path"])
    want_keys = sorted(
        layout.raw_key(ds or ml.UNLABELLED_SOURCE, when, d) for d, (ds, when, _) in lake.blobs.items()
    )
    check("every catalog row names its raw key", after["keys"] == want_keys, str(after["keys"]))
    check("the unlabelled row is under unlabelled/",
          any(k.startswith("unlabelled/2999/03/04/") for k in after["keys"]), str(after["keys"]))
    check("the dated folder is the ingestion day, not the run's",
          any(k.startswith("synthetic-dataset/2999/01/02/") for k in after["keys"]))
    for d, (ds, when, stored) in lake.blobs.items():
        key = layout.raw_key(ds or ml.UNLABELLED_SOURCE, when, d)
        body = lake.s3.get_object(Bucket=lake.buckets["raw"], Key=key)["Body"].read()
        check(f"raw {d[:8]}... is byte-identical at its new key (as stored, encrypted or not)", body == stored)
    landing = ml.list_keys(lake.s3, lake.buckets["landing"], "")
    check("waiting uploads are under uploads/ in landing",
          landing == sorted(f"uploads/{u}/{n}" for u in ("up-1111", "up-2222") for n in ("manifest.json", "object")),
          str(landing))
    check("no gold_ table is left in main", after["gold"] == [], str(after["gold"]))
    check("the old buckets were not written to: every old object is still there",
          len(ml.list_keys(lake.s3, lake.old, "")) >= 3 + 3 and len(ml.list_keys(lake.s3, lake.old_landing, "")) == 4)

    # Read every table back with the old buckets emptied: nothing still reads them.
    for b in (lake.old, lake.old_landing):
        for k in ml.list_keys(lake.s3, b, ""):
            lake.s3.delete_object(Bucket=b, Key=k)
    con = lake.connect(lake.new_data_path)
    pages = con.execute("SELECT count(*), sum(page) FROM lake.main.extracted_text").fetchone()
    check("main.extracted_text reads from the staging bucket, its delete applied", pages == (4, 8), str(pages))
    months = con.execute("SELECT count(*) FROM lake.curated.timeline").fetchone()[0]
    check("curated.timeline holds gold_timeline's rows", months == 3, str(months))
    curated_files = ml.list_keys(lake.s3, lake.buckets["curated"], "")
    check("curated.timeline's files are in the curated bucket", len(curated_files) >= 1, str(curated_files))
    con.close()

    rc, lines = lake.run()
    check("a second run is a no-op that still checks every copy",
          rc == 0 and any("0 copied" in line for line in lines)
          and any("0 object key(s) rewritten, 0 gold_ table(s)" in line for line in lines), "\n".join(lines))
    check("the plan line counts each kind",
          any(line.strip() == "raw: 3" for line in lines), "\n".join(lines))


def test_corrupted_copy_stops_before_the_catalog(tmp):
    lake = Lake(tmp).build()
    before = lake.catalog_state()
    real_copy = lake.s3.copy
    victim = {}

    def corrupting_copy(src, bucket, key, *a, **k):
        if not victim:
            victim["key"] = key
            return lake.s3.put_object(Bucket=bucket, Key=key, Body=b"CORRUPTED")
        return real_copy(src, bucket, key, *a, **k)

    lake.s3.copy = corrupting_copy
    err = raises(lambda: lake.run(), ml.MoveError)
    lake.s3.copy = real_copy
    check("a corrupted copy stops the move", err is not None)
    check("the error says the catalog is unchanged", err is not None and "unchanged" in str(err), str(err))
    check("and it is: data path, keys and gold_ tables as before", lake.catalog_state() == before)
    rc, lines = lake.run()
    check("a re-run copies the corrupted object again and finishes",
          rc == 0 and any("copy: 1 copied" in line for line in lines), "\n".join(lines))


def test_interrupted_copy_resumes(tmp):
    lake = Lake(tmp).build()
    real_copy = lake.s3.copy
    count = {"n": 0}

    def dying_copy(src, bucket, key, *a, **k):
        if count["n"] == 4:
            raise RuntimeError("SIMULATED interruption")
        count["n"] += 1
        return real_copy(src, bucket, key, *a, **k)

    lake.s3.copy = dying_copy
    err = raises(lambda: lake.run(), RuntimeError)
    lake.s3.copy = real_copy
    check("the interrupted run stops", err is not None and "SIMULATED" in str(err))
    total = len(ml.read_moves(os.path.join(lake.run_dir, ml.MOVES_FILE)))
    copies = {"n": 0}

    def counting_copy(*a, **k):
        copies["n"] += 1
        return real_copy(*a, **k)

    lake.s3.copy = counting_copy
    rc, lines = lake.run()
    lake.s3.copy = real_copy
    check("the re-run finishes", rc == 0, "\n".join(lines))
    check("and copies only what the first run did not", copies["n"] == total - 4, f"{copies['n']} of {total}")
    check("it says so", any(f"copy: {total - 4} copied, 4 already in place" in line for line in lines),
          "\n".join(lines))


def test_dies_after_commit_a_then_resumes(tmp):
    lake = Lake(tmp).build()
    real = layout.ensure_layer_schemas

    def die(*a, **k):
        raise RuntimeError("SIMULATED death after commit (a)")

    layout.ensure_layer_schemas = die
    err = raises(lambda: lake.run(), RuntimeError)
    layout.ensure_layer_schemas = real
    state = lake.catalog_state()
    check("the run died between (a) and (b)", err is not None)
    check("(a) stands: the data path is already the staging bucket", state["data_path"] == lake.new_data_path)
    check("(c) has not run: the keys are still the old ones",
          all(k.startswith(ml.OLD_BLOB_PREFIX) for k in state["keys"]))
    rc, lines = lake.run()
    check("the next run finishes", rc == 0, "\n".join(lines))
    check("and says (a) was already done", any("was already" in line for line in lines), "\n".join(lines))
    check("the keys are now the raw keys",
          not any(k.startswith(ml.OLD_BLOB_PREFIX) for k in lake.catalog_state()["keys"]))


def test_a_key_of_another_shape_refuses_before_a_copy(tmp):
    lake = Lake(tmp).build()
    con = lake.connect(None)
    con.execute("INSERT INTO lake.main.asset_inventory (sha256, object_key, ingested_at) "
                "VALUES (?, 'somewhere/else', '2999-01-01')", ["f" * 64])
    con.close()
    err = raises(lambda: lake.run(), ml.MoveError)
    check("a row under another key shape refuses", err is not None and "somewhere/else" in str(err), str(err))
    check("before any copy", ml.list_keys(lake.s3, lake.buckets["raw"], "") == [])
    check("and writes no move list", not os.path.exists(os.path.join(lake.run_dir, ml.MOVES_FILE)))


def test_main_refusals():
    base = {layout.BUCKET_ENV[layer]: f"lake-{layer}" for layer in layout.LAYERS}
    err = sys.stderr
    try:
        sys.stderr = open(os.devnull, "w")
        check("main refuses without the old bucket names",
              ml.main(["run", "--run-dir", "/nonexistent"], env=dict(base)) == 2)
        check("main refuses when an old bucket is also a new one",
              ml.main(["run", "--run-dir", "/nonexistent"],
                      env={**base, "MOVE_OLD_BUCKET": "lake-raw", "MOVE_OLD_LANDING_BUCKET": "x"}) == 2)
        check("main refuses when a new bucket is not named",
              ml.main(["run", "--run-dir", "/nonexistent"],
                      env={"MOVE_OLD_BUCKET": "a", "MOVE_OLD_LANDING_BUCKET": "b"}) == 2)
    finally:
        sys.stderr.close()
        sys.stderr = err


def main():
    logging.getLogger("werkzeug").setLevel(logging.ERROR)
    server = ThreadedMotoServer(ip_address="127.0.0.1", port=PORT, verbose=False)
    server.start()
    try:
        with tempfile.TemporaryDirectory() as tmp:
            print("a full move:")
            test_full_move(tmp)
            print("\na corrupted copy stops before the catalog:")
            test_corrupted_copy_stops_before_the_catalog(tmp)
            print("\nan interrupted copy resumes:")
            test_interrupted_copy_resumes(tmp)
            print("\na run that dies after commit (a) resumes:")
            test_dies_after_commit_a_then_resumes(tmp)
            print("\na key of another shape refuses before a copy:")
            test_a_key_of_another_shape_refuses_before_a_copy(tmp)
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
