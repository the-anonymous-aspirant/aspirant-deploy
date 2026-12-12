"""Move a running lake into the one-bucket-per-layer layout (system_3 #12991-A2).

Run by `lake-skeleton.sh move-layers`, in a stop window, inside the duckdb
client. The shell verb does what needs the host: it refuses while a lake
writer runs, takes the promotion lock, creates the new buckets and keys, and,
after this script succeeds, writes the new bucket names to the env file. This
script does what needs the catalog and the object store. The plan is R2 c87595
on #13783.

Before (the layout until #12991):
  <old>/bronze/blobs/sha256/<ab>/<cd>/<sha256>     a raw file
  <old>/bronze/<schema path><table path><file>     a table's data file
  <old landing>/bronze/staging/<upload_id>/<name>  an upload waiting
After (scripts/lake/layout.py):
  lake-raw/<source>/<yyyy>/<mm>/<dd>/<sha256>
  lake-staging/<schema path><table path><file>
  lake-landing/uploads/<upload_id>/<name>

The steps, each safe to run again, so an interrupted run resumes:
  plan    every object to move, with the sha256 of its STORED bytes, hashed
          from the source as it is read. An encrypted file is copied as
          ciphertext; no key is needed or loaded. Written to moves.tsv.
  copy    server-side copy. An object already at its new key with the
          listed hash is skipped, so a re-run copies nothing twice.
  check   re-read every copy and compare its hash with the list. One
          mismatch stops here: the catalog is untouched.
  commit  in order, each step a no-op when already done:
          (a) the catalog's data_path -> the staging bucket;
          (b) the intermediate and curated schemas (layout.ensure_layer_schemas);
          (c) ONE DuckLake transaction: every asset_inventory.object_key to its
              raw key, and each main.gold_<name> table to curated.<name>.
          DuckDB cannot write the metadata catalog and the lake in one
          transaction ("a single transaction can only write to a single
          attached database"; spike s3.py on #13783), so (a) and (c) are two.
          Until the shell rewrites the env file, every reader still names the
          old buckets, which keep every old file: nothing is deleted.

The old buckets are kept. Removing them is a separate verb, after V1.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import os
import sys
from dataclasses import dataclass
from datetime import date, datetime

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import layout  # noqa: E402

#: The raw files' prefix before #12991 (lake_ingest.py's old BLOB_PREFIX).
OLD_BLOB_PREFIX = "bronze/blobs/sha256/"
#: Where uploads waited before #12991, in the old landing bucket.
OLD_LANDING_PREFIX = "bronze/staging/"
#: The raw folder for a catalog row with no dataset_id. Such rows exist: the
#: content checks count them (scripts/lake/skeleton_content.py).
UNLABELLED_SOURCE = "unlabelled"
#: The gold_ prefix the curated tables had before #12991.
OLD_CURATED_TABLE_PREFIX = "gold_"

MOVES_FILE = "moves.tsv"
FIELDS = ("kind", "src_bucket", "src_key", "dst_bucket", "dst_key", "sha256")
_CHUNK = 1 << 20


class MoveError(RuntimeError):
    """The move cannot go on. The message says what is unchanged."""


@dataclass(frozen=True)
class Move:
    kind: str  # raw | table | landing
    src_bucket: str
    src_key: str
    dst_bucket: str
    dst_key: str
    sha256: str = ""  # of the stored bytes, filled by plan()


# --------------------------------------------------------------------------
# The object store
# --------------------------------------------------------------------------


def stored_sha256(s3, bucket: str, key: str) -> str | None:
    """The sha256 of an object's bytes as stored, or None if it is not there."""
    try:
        body = s3.get_object(Bucket=bucket, Key=key)["Body"]
    except s3.exceptions.NoSuchKey:
        return None
    except Exception as exc:  # moto and Garage differ on a missing key's class
        if getattr(exc, "response", {}).get("Error", {}).get("Code") in ("NoSuchKey", "404"):
            return None
        raise
    h = hashlib.sha256()
    for chunk in iter(lambda: body.read(_CHUNK), b""):
        h.update(chunk)
    return h.hexdigest()


def list_keys(s3, bucket: str, prefix: str) -> list[str]:
    keys = []
    for page in s3.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix=prefix):
        keys.extend(o["Key"] for o in page.get("Contents", []))
    return sorted(keys)


# --------------------------------------------------------------------------
# The catalog
# --------------------------------------------------------------------------


def _meta(catalog: str) -> str:
    return f"__ducklake_metadata_{catalog}"


def catalog_data_path(con, catalog: str = "lake") -> str:
    row = con.execute(
        f"SELECT value FROM {_meta(catalog)}.ducklake_metadata "  # noqa: S608 - fixed names
        "WHERE key = 'data_path' AND scope IS NULL"
    ).fetchone()
    if not row:
        raise MoveError("the catalog has no data_path; nothing was changed")
    return row[0]


def split_s3_path(path: str) -> tuple[str, str]:
    """`s3://bucket/a/b/` -> ("bucket", "a/b/")."""
    if not path.startswith("s3://"):
        raise MoveError(f"data path {path!r} is not s3://; nothing was changed")
    bucket, _, prefix = path[len("s3://"):].partition("/")
    return bucket, prefix


def table_file_keys(con, catalog: str = "lake") -> list[str]:
    """Every data and delete file the catalog names, as a key relative to data_path.

    All snapshots, not only live ones: an older snapshot can still be read.
    A file, table or schema whose stored path is absolute is refused: only
    the intermediate and curated schemas have one, and only after this move.
    """
    meta = _meta(catalog)
    rows = []
    for files in ("ducklake_data_file", "ducklake_delete_file"):
        rows += con.execute(
            f"""
            SELECT DISTINCT s.path, s.path_is_relative, t.path, t.path_is_relative,
                   f.path, f.path_is_relative
            FROM {meta}.{files} f
            JOIN (SELECT DISTINCT table_id, schema_id, path, path_is_relative
                  FROM {meta}.ducklake_table) t USING (table_id)
            JOIN (SELECT DISTINCT schema_id, path, path_is_relative
                  FROM {meta}.ducklake_schema) s USING (schema_id)
            """  # noqa: S608 - fixed names
        ).fetchall()
    keys = set()
    for s_path, s_rel, t_path, t_rel, f_path, f_rel in rows:
        if not (s_rel and t_rel and f_rel):
            raise MoveError(
                f"a table file has an absolute path ({s_path!r}, {t_path!r}, {f_path!r}); "
                "a lake from before #12991 has none, so nothing was changed"
            )
        keys.add(f"{s_path}{t_path}{f_path}")
    return sorted(keys)


def asset_rows(con, catalog: str = "lake") -> list[tuple]:
    return con.execute(
        f"SELECT sha256, object_key, dataset_id, ingested_at FROM {catalog}.main.asset_inventory "  # noqa: S608
        "ORDER BY sha256"
    ).fetchall()


def _as_date(value) -> datetime:
    if isinstance(value, datetime):
        return value
    if isinstance(value, date):
        return datetime(value.year, value.month, value.day)
    raise MoveError(f"ingested_at {value!r} is not a date; nothing was changed")


def raw_target(sha256: str, dataset_id: str | None, ingested_at) -> str:
    return layout.raw_key(dataset_id or UNLABELLED_SOURCE, _as_date(ingested_at), sha256)


# --------------------------------------------------------------------------
# The steps
# --------------------------------------------------------------------------


def plan_moves(con, s3, *, old_bucket: str, old_landing_bucket: str,
               buckets: dict[str, str], catalog: str = "lake") -> list[Move]:
    """Every object to move. sha256 is still empty; hash_sources() fills it."""
    data_bucket, data_prefix = split_s3_path(catalog_data_path(con, catalog))
    if data_bucket != old_bucket:
        raise MoveError(
            f"the catalog's data path is in {data_bucket!r}, not the old bucket "
            f"{old_bucket!r}; nothing was changed"
        )
    moves = []
    for sha256, object_key, dataset_id, ingested_at in asset_rows(con, catalog):
        if not object_key.startswith(OLD_BLOB_PREFIX):
            raise MoveError(
                f"asset {sha256[:12]}... has key {object_key!r}, not under {OLD_BLOB_PREFIX}; "
                "nothing was changed"
            )
        moves.append(Move("raw", old_bucket, object_key, buckets["raw"],
                          raw_target(sha256, dataset_id, ingested_at)))
    for rel in table_file_keys(con, catalog):
        moves.append(Move("table", old_bucket, data_prefix + rel, buckets["staging"], rel))
    for key in list_keys(s3, old_landing_bucket, OLD_LANDING_PREFIX):
        rest = key[len(OLD_LANDING_PREFIX):]
        moves.append(Move("landing", old_landing_bucket, key, buckets["landing"],
                          layout.LANDING_UPLOAD_PREFIX + rest))
    targets = [(m.dst_bucket, m.dst_key) for m in moves]
    if len(set(targets)) != len(targets):
        raise MoveError("two objects would move to one key; nothing was changed")
    return moves


def hash_sources(s3, moves: list[Move]) -> list[Move]:
    hashed = []
    for m in moves:
        digest = stored_sha256(s3, m.src_bucket, m.src_key)
        if digest is None:
            raise MoveError(
                f"{m.kind} object {m.src_bucket}/{m.src_key} is named but not stored; "
                "nothing was copied or changed"
            )
        hashed.append(Move(m.kind, m.src_bucket, m.src_key, m.dst_bucket, m.dst_key, digest))
    return hashed


def write_moves(path: str, moves: list[Move]) -> None:
    tmp = path + ".tmp"
    with open(tmp, "w", newline="") as f:
        w = csv.writer(f, delimiter="\t", lineterminator="\n")
        w.writerow(FIELDS)
        for m in moves:
            w.writerow([getattr(m, k) for k in FIELDS])
    os.replace(tmp, path)


def read_moves(path: str) -> list[Move]:
    with open(path, newline="") as f:
        rows = list(csv.reader(f, delimiter="\t"))
    if not rows or tuple(rows[0]) != FIELDS:
        raise MoveError(f"{path} is not a move list")
    return [Move(*r) for r in rows[1:]]


def copy_moves(s3, moves: list[Move]) -> tuple[int, int]:
    """Copy each object to its new key. Returns (copied, already there)."""
    copied = skipped = 0
    for m in moves:
        if stored_sha256(s3, m.dst_bucket, m.dst_key) == m.sha256:
            skipped += 1
            continue
        s3.copy({"Bucket": m.src_bucket, "Key": m.src_key}, m.dst_bucket, m.dst_key)
        copied += 1
    return copied, skipped


def check_moves(s3, moves: list[Move]) -> list[str]:
    """Every copy re-read and hashed against the list. Returns what does not match."""
    bad = []
    for m in moves:
        got = stored_sha256(s3, m.dst_bucket, m.dst_key)
        if got != m.sha256:
            bad.append(f"{m.dst_bucket}/{m.dst_key}: " + ("missing" if got is None else "hash differs"))
    return bad


def set_data_path(con, new_path: str, catalog: str = "lake") -> bool:
    """Step (a). True if it changed the row."""
    if catalog_data_path(con, catalog) == new_path:
        return False
    con.execute(
        f"UPDATE {_meta(catalog)}.ducklake_metadata SET value = ? "  # noqa: S608 - fixed names
        "WHERE key = 'data_path' AND scope IS NULL",
        [new_path],
    )
    return True


def old_curated_tables(con, catalog: str = "lake") -> list[str]:
    rows = con.execute(
        f"SELECT t.table_name FROM {_meta(catalog)}.ducklake_table t "  # noqa: S608 - fixed names
        f"JOIN {_meta(catalog)}.ducklake_schema s USING (schema_id) "
        "WHERE t.end_snapshot IS NULL AND s.end_snapshot IS NULL AND s.schema_name = 'main' "
        "AND starts_with(t.table_name, ?) ORDER BY t.table_name",
        [OLD_CURATED_TABLE_PREFIX],
    ).fetchall()
    return [r[0] for r in rows]


def rewrite_lake(con, raw_moves: list[Move], catalog: str = "lake") -> dict[str, int]:
    """Step (c), one DuckLake transaction: object keys, then gold_ -> curated.

    A row whose key is already its new one is left alone, so a re-run after
    a committed (c) changes nothing.
    """
    pairs = [(m.src_key, m.dst_key) for m in raw_moves]
    tables = old_curated_tables(con, catalog)
    stale = con.execute(
        f"SELECT count(*) FROM {catalog}.main.asset_inventory "  # noqa: S608 - fixed names
        "WHERE starts_with(object_key, ?)",
        [OLD_BLOB_PREFIX],
    ).fetchone()[0]
    done = {"keys": 0, "tables": 0}
    if not stale and not tables:
        return done
    con.execute("BEGIN")
    try:
        for i in range(0, len(pairs), 500):
            chunk = pairs[i:i + 500]
            values = ", ".join(["(?, ?)"] * len(chunk))
            con.execute(
                f"UPDATE {catalog}.main.asset_inventory SET object_key = m.new_key "  # noqa: S608
                f"FROM (VALUES {values}) AS m(old_key, new_key) "
                "WHERE asset_inventory.object_key = m.old_key",
                [v for pair in chunk for v in pair],
            )
        left = con.execute(
            f"SELECT count(*) FROM {catalog}.main.asset_inventory "  # noqa: S608 - fixed names
            "WHERE starts_with(object_key, ?)",
            [OLD_BLOB_PREFIX],
        ).fetchone()[0]
        if left:
            raise MoveError(f"{left} catalog row(s) kept an old key after the rewrite")
        for name in tables:
            new = name[len(OLD_CURATED_TABLE_PREFIX):]
            con.execute(f'CREATE TABLE {catalog}.curated."{new}" AS SELECT * FROM {catalog}.main."{name}"')
            con.execute(f'DROP TABLE {catalog}.main."{name}"')
        con.execute("COMMIT")
    except Exception:
        try:
            con.execute("ROLLBACK")
        except Exception:  # noqa: BLE001 - the transaction may already be gone
            pass
        raise
    done["keys"] = stale
    done["tables"] = len(tables)
    return done


# --------------------------------------------------------------------------
# The run
# --------------------------------------------------------------------------


def run(*, connect, s3, run_dir: str, old_bucket: str, old_landing_bucket: str,
        buckets: dict[str, str], new_data_path: str, out=print) -> int:
    """The whole move but the env file. `connect(data_path or None)` attaches the
    catalog as `lake`: None takes the catalog's own stored data path."""
    path = os.path.join(run_dir, MOVES_FILE)
    # The catalog's own stored data path: the old one, or on a run resumed
    # after commit (a), already the new one.
    con = connect(None)
    try:
        if os.path.exists(path):
            moves = read_moves(path)
            out(f"plan: {len(moves)} object(s), from {path} (a resumed run)")
        else:
            moves = hash_sources(s3, plan_moves(
                con, s3, old_bucket=old_bucket, old_landing_bucket=old_landing_bucket, buckets=buckets))
            write_moves(path, moves)
            out(f"plan: {len(moves)} object(s) written to {path}")
        for kind in ("raw", "table", "landing"):
            out(f"  {kind}: {sum(1 for m in moves if m.kind == kind)}")

        copied, skipped = copy_moves(s3, moves)
        out(f"copy: {copied} copied, {skipped} already in place")
        bad = check_moves(s3, moves)
        if bad:
            for line in bad[:20]:
                out(f"  MISMATCH {line}")
            raise MoveError(
                f"{len(bad)} copy(ies) do not match the list; the catalog and the env file are "
                "unchanged. Run move-layers again to copy them again."
            )
        out(f"check: all {len(moves)} copies match their sha256")

        if set_data_path(con, new_data_path):
            out(f"commit (a): the catalog's data path is now {new_data_path}")
        else:
            out(f"commit (a): the catalog's data path was already {new_data_path}")
        con.close()
        con = connect(new_data_path)
        for line in layout.ensure_layer_schemas(con, buckets) or ["layer schemas already in place"]:
            out(f"commit (b): {line}")
        done = rewrite_lake(con, [m for m in moves if m.kind == "raw"])
        out(f"commit (c): {done['keys']} object key(s) rewritten, {done['tables']} gold_ table(s) "
            "moved to curated")
        rows = con.execute("SELECT count(*) FROM lake.main.asset_inventory").fetchone()[0]
        con.close()
        out(f"moved: {rows} catalog row(s), each pointing into {buckets['raw']}")
        return 0
    finally:
        con.close()


def _connect_factory(env):
    import duckdb

    def connect(data_path):
        con = duckdb.connect()
        for extension in ("httpfs", "postgres", "ducklake"):
            con.execute(f"LOAD {extension}")
        con.execute(
            f"""
            CREATE OR REPLACE SECRET garage (
                TYPE s3, KEY_ID '{env["AWS_ACCESS_KEY_ID"]}', SECRET '{env["AWS_SECRET_ACCESS_KEY"]}',
                ENDPOINT '{env["LAKE_S3_ENDPOINT"]}', REGION '{env["LAKE_S3_REGION"]}',
                URL_STYLE 'path', USE_SSL false
            )
            """
        )
        options = "DATA_INLINING_ROW_LIMIT 0" + (f", DATA_PATH '{data_path}'" if data_path else "")
        con.execute(f"ATTACH 'ducklake:postgres:{env['LAKE_CATALOG_DSN']}' AS lake ({options})")
        return con

    return connect


def main(argv=None, env=None) -> int:
    env = os.environ if env is None else env
    parser = argparse.ArgumentParser(description="Move the lake into one bucket per layer (#12991-A2).")
    parser.add_argument("command", choices=["run"])
    parser.add_argument("--run-dir", required=True)
    args = parser.parse_args(argv)
    try:
        buckets = layout.buckets_from_env(env)
    except layout.LegacyLayoutError as exc:
        print(f"refusing: {exc}", file=sys.stderr)
        return 2
    old_bucket = env.get("MOVE_OLD_BUCKET", "")
    old_landing = env.get("MOVE_OLD_LANDING_BUCKET", "")
    if not old_bucket or not old_landing:
        print("refusing: MOVE_OLD_BUCKET and MOVE_OLD_LANDING_BUCKET must name the old buckets",
              file=sys.stderr)
        return 2
    if {old_bucket, old_landing} & set(buckets.values()):
        print("refusing: an old bucket is also named as a new layer's bucket", file=sys.stderr)
        return 2

    import boto3

    s3 = boto3.client(
        "s3", endpoint_url=f"http://{env['LAKE_S3_ENDPOINT']}", region_name=env["LAKE_S3_REGION"],
        aws_access_key_id=env["AWS_ACCESS_KEY_ID"], aws_secret_access_key=env["AWS_SECRET_ACCESS_KEY"],
    )
    try:
        return run(
            connect=_connect_factory(env), s3=s3, run_dir=args.run_dir, old_bucket=old_bucket,
            old_landing_bucket=old_landing, buckets=buckets,
            new_data_path=layout.data_path(buckets["staging"]),
        )
    except (MoveError, layout.SchemaPathError) as exc:
        print(f"refusing: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
