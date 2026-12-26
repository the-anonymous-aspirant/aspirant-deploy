"""Put a dataset's catalog rows and raw files back after the layer move (system_3 #12526).

Run by `lake-skeleton.sh restore-rows <dataset_id> <version>`, inside the
duckdb client. The shell verb does what needs the host: it refuses unless the
lake is in the layer layout and `move-layers` left the old bucket's name, takes
the promotion lock, refuses while a lake writer runs, grants the lake key READ
on the old bucket for this run only, and takes that grant back afterwards. This
script does what needs the catalog and the object store.

Why it exists. On 2026-11-02 a fixture reseed dropped `asset_inventory` and
recreated it empty (#10513), so DS-2026-0001's six rows are gone from the live
table. Their raw files were never deleted, and their rows can still be read at
an older snapshot. `move-layers` (#12991-A2) then moved only the files that
live rows name, so these six stayed in the old bucket at their old keys, and
`old_buckets_revoke` took every key's grant off that bucket.

The steps, each safe to run again:
  plan    the dataset's rows at <version> whose sha256 is not live now, each
          with its old key and its raw key in the layer layout (the same
          rewrite `move_layers.py` step (c) gave every live row), and the
          sha256 of each file's STORED bytes, hashed from the old bucket as it
          is read. A file is copied as ciphertext; no key is needed or loaded.
          Written to restore.tsv.
  copy    server-side copy into the raw bucket. A file already at its raw key
          with the listed hash is skipped. A raw key holding OTHER bytes is
          refused at plan time, unless an earlier run's plan file listed it
          (that run's own broken copy, which copying again repairs).
  check   re-read every copy and compare its hash. One mismatch stops here:
          the catalog is untouched.
  commit  ONE DuckLake transaction: the rows, field for field as they were at
          <version> with only object_key rewritten, and the ingest_runs rows at
          <version> that those rows name and that are not live now. Every lake
          table is counted before and after inside the transaction; unless the
          only changes are those two tables growing by exactly what was planned,
          it rolls back.

Nothing is deleted, in either bucket.
"""

from __future__ import annotations

import argparse
import csv
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import layout  # noqa: E402
import move_layers as ml  # noqa: E402

RESTORE_FILE = "restore.tsv"
DATASET_ID = re.compile(r"^DS-[0-9]{4}-[0-9]{4}$")
ASSETS = "asset_inventory"
RUNS = "ingest_runs"


class RestoreError(RuntimeError):
    """The restore cannot go on. The message says what is unchanged."""


# --------------------------------------------------------------------------
# The catalog
# --------------------------------------------------------------------------


def _columns(con, sql: str, params=()) -> list[str]:
    return [d[0] for d in con.execute(f"SELECT * FROM ({sql}) LIMIT 0", list(params)).description]


def rows_at(con, table: str, version: int, where: str, params, catalog: str = "lake"):
    """(columns, rows) of `table` as it was at snapshot `version`."""
    sql = f"SELECT * FROM {catalog}.main.{table} AT (VERSION => {int(version)}) WHERE {where}"  # noqa: S608
    try:
        cur = con.execute(sql, list(params))
    except Exception as exc:  # noqa: BLE001 - duckdb's error classes vary by version
        raise RestoreError(f"cannot read {table} at version {version} ({exc}); nothing was changed") from exc
    return [d[0] for d in cur.description], cur.fetchall()


def live_values(con, table: str, column: str, catalog: str = "lake") -> set:
    return {r[0] for r in con.execute(f"SELECT {column} FROM {catalog}.main.{table}").fetchall()}  # noqa: S608


def table_counts(con, catalog: str = "lake") -> dict[str, int]:
    """Row count of every live table in the lake, by schema.table."""
    names = con.execute(
        "SELECT schema_name, table_name FROM duckdb_tables() WHERE database_name = ? "
        "ORDER BY schema_name, table_name",
        [catalog],
    ).fetchall()
    return {
        f"{s}.{t}": con.execute(f'SELECT count(*) FROM {catalog}."{s}"."{t}"').fetchone()[0]  # noqa: S608
        for s, t in names
    }


def plan_rows(con, *, dataset_id: str, version: int, catalog: str = "lake"):
    """The rows to put back: (asset columns, asset rows, run columns, run rows).

    Asset rows are the dataset's rows at `version` whose sha256 is not live
    now; run rows are the ingest runs at `version` that those rows name and
    that are not live now.
    """
    a_cols, at_version = rows_at(con, ASSETS, version, "dataset_id = ?", [dataset_id], catalog)
    if not at_version:
        raise RestoreError(
            f"{ASSETS} held no row of {dataset_id} at version {version}; nothing was changed"
        )
    live_cols = _columns(con, f"SELECT * FROM {catalog}.main.{ASSETS}")
    missing = [c for c in a_cols if c not in live_cols]
    if missing:
        raise RestoreError(
            f"{ASSETS} at version {version} has column(s) the live table lacks: {missing}; "
            "nothing was changed"
        )
    live = live_values(con, ASSETS, "sha256", catalog)
    i_sha = a_cols.index("sha256")
    i_key = a_cols.index("object_key")
    assets = sorted((r for r in at_version if r[i_sha] not in live), key=lambda r: r[i_sha])
    for r in assets:
        if not str(r[i_key]).startswith(ml.OLD_BLOB_PREFIX):
            raise RestoreError(
                f"row {r[i_sha][:12]}... had key {r[i_key]!r} at version {version}, not under "
                f"{ml.OLD_BLOB_PREFIX}; nothing was changed"
            )
    run_ids = sorted({r[a_cols.index("ingest_run_id")] for r in assets} - {None})
    r_cols, runs = [], []
    if run_ids:
        marks = ", ".join(["?"] * len(run_ids))
        r_cols, runs_at = rows_at(con, RUNS, version, f"run_id IN ({marks})", run_ids, catalog)
        live_runs = live_values(con, RUNS, "run_id", catalog)
        runs = sorted((r for r in runs_at if r[r_cols.index("run_id")] not in live_runs),
                      key=lambda r: r[r_cols.index("run_id")])
        live_run_cols = _columns(con, f"SELECT * FROM {catalog}.main.{RUNS}")
        missing = [c for c in r_cols if c not in live_run_cols]
        if missing:
            raise RestoreError(
                f"{RUNS} at version {version} has column(s) the live table lacks: {missing}; "
                "nothing was changed"
            )
    return a_cols, assets, r_cols, runs


def blob_moves(a_cols, assets, *, old_bucket: str, raw_bucket: str) -> list[ml.Move]:
    i = {c: a_cols.index(c) for c in ("sha256", "object_key", "dataset_id", "ingested_at")}
    moves = [
        ml.Move("raw", old_bucket, r[i["object_key"]], raw_bucket,
                ml.raw_target(r[i["sha256"]], r[i["dataset_id"]], r[i["ingested_at"]]))
        for r in assets
    ]
    targets = [m.dst_key for m in moves]
    if len(set(targets)) != len(targets):
        raise RestoreError("two rows would go to one raw key; nothing was changed")
    return moves


def write_plan(path: str, moves: list[ml.Move]) -> None:
    tmp = path + ".tmp"
    with open(tmp, "w", newline="") as f:
        w = csv.writer(f, delimiter="\t", lineterminator="\n")
        w.writerow(ml.FIELDS)
        for m in moves:
            w.writerow([getattr(m, k) for k in ml.FIELDS])
    os.replace(tmp, path)


def _insert(con, table: str, cols, rows) -> None:
    """One INSERT for all the rows, so DuckLake writes one file, not one per row."""
    one = "(" + ", ".join(["?"] * len(cols)) + ")"
    con.execute(
        f"INSERT INTO {table} ({', '.join(cols)}) VALUES {', '.join([one] * len(rows))}",  # noqa: S608
        [v for r in rows for v in r],
    )


def refuse_occupied(s3, moves: list[ml.Move], own: set[tuple[str, str]] = frozenset()) -> None:
    """A raw key that already holds other bytes is refused, not overwritten.

    `own` is what an earlier run of this restore listed in its plan file and
    so may have copied: a key there holding other bytes is that run's broken
    copy, and copying again over it is the repair.
    """
    for m in moves:
        there = ml.stored_sha256(s3, m.dst_bucket, m.dst_key)
        if there is not None and there != m.sha256 and (m.dst_bucket, m.dst_key) not in own:
            raise RestoreError(
                f"{m.dst_bucket}/{m.dst_key} already holds other bytes; nothing was copied or changed"
            )


def commit_rows(con, a_cols, assets, r_cols, runs, moves: list[ml.Move],
                catalog: str = "lake") -> tuple[dict[str, int], dict[str, int]]:
    """One DuckLake transaction. Returns the table counts (before, after)."""
    new_key = {m.src_key: m.dst_key for m in moves}
    i_key = a_cols.index("object_key")
    con.execute("BEGIN")
    try:
        before = table_counts(con, catalog)
        if runs:
            _insert(con, f"{catalog}.main.{RUNS}", r_cols, [list(r) for r in runs])
        rewritten = []
        for r in assets:
            values = list(r)
            values[i_key] = new_key[r[i_key]]
            rewritten.append(values)
        _insert(con, f"{catalog}.main.{ASSETS}", a_cols, rewritten)
        after = table_counts(con, catalog)
        expected = dict(before)
        expected[f"main.{ASSETS}"] = before.get(f"main.{ASSETS}", 0) + len(assets)
        expected[f"main.{RUNS}"] = before.get(f"main.{RUNS}", 0) + len(runs)
        if after != expected:
            changed = {k: (before.get(k), after.get(k)) for k in set(before) | set(after)
                       if before.get(k) != after.get(k)}
            raise RestoreError(
                f"the counts moved other than planned ({changed}); rolled back, the catalog is unchanged"
            )
        con.execute("COMMIT")
    except Exception:
        try:
            con.execute("ROLLBACK")
        except Exception:  # noqa: BLE001 - the transaction may already be gone
            pass
        raise
    return before, after


# --------------------------------------------------------------------------
# The run
# --------------------------------------------------------------------------


def run(*, connect, s3, run_dir: str, old_bucket: str, raw_bucket: str,
        dataset_id: str, version: int, out=print) -> int:
    con = connect(None)
    try:
        a_cols, assets, r_cols, runs = plan_rows(con, dataset_id=dataset_id, version=version)
        if not assets:
            out(f"plan: every {dataset_id} row at version {version} is already live; nothing to do")
            return 0
        moves = ml.hash_sources(s3, blob_moves(a_cols, assets, old_bucket=old_bucket, raw_bucket=raw_bucket))
        path = os.path.join(run_dir, RESTORE_FILE)
        own = {(m.dst_bucket, m.dst_key) for m in ml.read_moves(path)} if os.path.exists(path) else set()
        refuse_occupied(s3, moves, own)
        write_plan(path, moves)
        out(f"plan: {len(assets)} {ASSETS} row(s) and {len(runs)} {RUNS} row(s) of {dataset_id} "
            f"at version {version}; {len(moves)} file(s) listed in {path}")

        copied, skipped = ml.copy_moves(s3, moves)
        out(f"copy: {copied} copied, {skipped} already in place")
        bad = ml.check_moves(s3, moves)
        if bad:
            for line in bad[:20]:
                out(f"  MISMATCH {line}")
            raise RestoreError(
                f"{len(bad)} copy(ies) do not match the list; the catalog is unchanged. "
                "Run restore-rows again to copy them again."
            )
        out(f"check: all {len(moves)} copies match their sha256")

        before, after = commit_rows(con, a_cols, assets, r_cols, runs, moves)
        out("commit: one transaction; row counts before -> after:")
        for name in sorted(before):
            out(f"  {name}: {before[name]} -> {after[name]}")
        out(f"restored: {len(assets)} {ASSETS} row(s), each pointing into {raw_bucket}, "
            f"and {len(runs)} {RUNS} row(s)")
        return 0
    finally:
        con.close()


def main(argv=None, env=None) -> int:
    env = os.environ if env is None else env
    parser = argparse.ArgumentParser(description="Put a dataset's rows back after the layer move (#12526).")
    parser.add_argument("command", choices=["run"])
    parser.add_argument("--dataset", required=True)
    parser.add_argument("--version", required=True, type=int)
    parser.add_argument("--run-dir", required=True)
    args = parser.parse_args(argv)
    if not DATASET_ID.match(args.dataset):
        print(f"refusing: {args.dataset!r} is not a dataset id (DS-YYYY-NNNN)", file=sys.stderr)
        return 2
    if args.version < 1:
        print(f"refusing: version {args.version} is not a snapshot id", file=sys.stderr)
        return 2
    try:
        buckets = layout.buckets_from_env(env)
    except layout.LegacyLayoutError as exc:
        print(f"refusing: {exc}", file=sys.stderr)
        return 2
    old_bucket = env.get("RESTORE_OLD_BUCKET", "")
    if not old_bucket:
        print("refusing: RESTORE_OLD_BUCKET must name the old lake bucket", file=sys.stderr)
        return 2
    if old_bucket in set(buckets.values()):
        print("refusing: the old bucket is also named as a layer's bucket", file=sys.stderr)
        return 2

    import boto3

    s3 = boto3.client(
        "s3", endpoint_url=f"http://{env['LAKE_S3_ENDPOINT']}", region_name=env["LAKE_S3_REGION"],
        aws_access_key_id=env["AWS_ACCESS_KEY_ID"], aws_secret_access_key=env["AWS_SECRET_ACCESS_KEY"],
    )
    try:
        return run(
            connect=ml._connect_factory(env), s3=s3, run_dir=args.run_dir, old_bucket=old_bucket,
            raw_bucket=buckets["raw"], dataset_id=args.dataset, version=args.version,
        )
    except (RestoreError, ml.MoveError) as exc:
        print(f"refusing: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
