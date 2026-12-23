"""Where each lake layer is stored: one bucket per layer (system_3 #12991).

The operator's layout (system_3 #12991, c81131 relayed in c81134, and the
answers c87403 / c87404):

  landing       uploads waiting to come in. The explorer writes here and
                nowhere else.
  raw           the original files, as they are, one folder per source,
                partitioned by ingestion date: <source>/<yyyy>/<mm>/<dd>/.
  staging       one cleaned table per modelled source. No filtering.
  intermediate  joins and enrichment across sources.
  curated       what a page or a question reads, built only from
                intermediate.

Each layer is its own bucket, because Garage grants per key per bucket with no
prefix ACL: a bucket is the only fence a key respects. The explorer's write key
reaches landing only, so it cannot overwrite a raw file.

Tables. The lake has one DuckLake catalog. DuckLake 1.5.4 has no option that
gives a schema its own data path, but the catalog's own `ducklake_schema` row
carries `path` and `path_is_relative`, and a schema whose row holds an
absolute path writes its tables under it (spike, system_3 #13782 c87524). So
`main` (today's tables: the inventory, extracted text, mail) writes under the
attach's DATA_PATH, which is the staging bucket, and the `intermediate` and
`curated` schemas get absolute paths into their own buckets. `main` is the
staging layer: renaming it would change every reader's query for no stored
difference.

Dedup and integrity under the dated raw layout. A raw file's name is still
its sha256, so a reader can check what it fetched against its own key, and the
promoter still re-hashes every copy. A file the lake already holds is skipped
by the catalog's sha256 lookup before any write (lake_ingest.py's `known`),
exactly as before; the content address was a backstop for that lookup, not
the mechanism. What the date costs: a run that dies between the PUT and the
catalog row leaves an orphan under that day's folder, and a later run on
another day writes a fresh copy under its own day instead of overwriting the
orphan. An orphan is a raw object no catalog row names, so a sweep can find
it; it is never read.

This module is stdlib-only, like catalog.py, so the host can test it.
"""

from __future__ import annotations

import re
from datetime import datetime

#: The five layers. A fresh stack's buckets are `lake-<layer>`
#: (lake-skeleton.sh); the writers here take no default and read each name
#: from the environment, so a stack that never set them refuses rather than
#: guessing.
LAYERS = ("landing", "raw", "staging", "intermediate", "curated")

#: The env name that carries each layer's bucket. Deliberately new names: the
#: old LAKE_S3_STAGING_BUCKET meant the upload area, and giving an old name a
#: new meaning would let a stack that was never moved read the wrong bucket
#: without an error.
BUCKET_ENV = {
    "landing": "LAKE_S3_LANDING_BUCKET",
    "raw": "LAKE_S3_RAW_BUCKET",
    "staging": "LAKE_S3_STAGING_LAYER_BUCKET",
    "intermediate": "LAKE_S3_INTERMEDIATE_BUCKET",
    "curated": "LAKE_S3_CURATED_BUCKET",
}

#: The env names of the layout before #12991. A stack that still carries
#: them and none of the new ones was never moved.
LEGACY_ENV = ("LAKE_S3_BUCKET", "LAKE_S3_STAGING_BUCKET")

#: Where an upload waits in landing: uploads/<upload_id>/{object,manifest.json}.
LANDING_UPLOAD_PREFIX = "uploads/"

#: DuckLake schemas with a bucket of their own. `main` is the staging layer
#: and writes under the attach's DATA_PATH.
SCHEMA_LAYERS = {"intermediate": "intermediate", "curated": "curated"}

_SHA256 = re.compile(r"[0-9a-f]{64}")
_FOLDER_UNSAFE = re.compile(r"[^a-z0-9-]+")


class LegacyLayoutError(RuntimeError):
    """The environment does not name every layer's bucket."""


def buckets_from_env(env) -> dict[str, str]:
    """Each layer's bucket from `env`. Refuses unless all five are named and distinct.

    A stack from before #12991 names LAKE_S3_BUCKET and no layer bucket; its
    files are still in the single-bucket layout, and writing the new key shape
    into it would mix two layouts in one bucket. So nothing defaults: a
    missing name refuses, and the message names the verb that moves the lake.
    Two layers on one bucket refuse too, because a bucket is the only fence a
    key respects.
    """
    missing = [BUCKET_ENV[layer] for layer in LAYERS if not env.get(BUCKET_ENV[layer])]
    if missing:
        legacy = [name for name in LEGACY_ENV if env.get(name)]
        why = (
            " This lake is still in the single-bucket layout (it names "
            + " / ".join(legacy)
            + "). Move it first, in a stop window: scripts/lake-skeleton.sh move-layers."
            if legacy
            else ""
        )
        raise LegacyLayoutError(f"no bucket named for {', '.join(missing)}.{why}")
    buckets = {layer: env[BUCKET_ENV[layer]] for layer in LAYERS}
    if len(set(buckets.values())) != len(LAYERS):
        raise LegacyLayoutError(f"two layers share a bucket: {buckets}")
    return buckets


def source_folder(dataset_id: str) -> str:
    """The raw folder a dataset's files land in: a lowercase slug of its id.

    `gmail` stays `gmail`; `explorer-upload:documents` becomes
    `explorer-upload-documents`. A slug is a stored name, so it never depends
    on anything but the dataset id.
    """
    folder = _FOLDER_UNSAFE.sub("-", dataset_id.strip().lower()).strip("-")
    if not folder:
        raise ValueError(f"dataset id {dataset_id!r} gives no raw folder name")
    return folder


def raw_key(dataset_id: str, ingested: datetime, digest: str) -> str:
    """A raw file's key: <source>/<yyyy>/<mm>/<dd>/<sha256>, dated by ingestion."""
    if not _SHA256.fullmatch(digest):
        raise ValueError(f"not a lowercase sha256 hex digest: {digest!r}")
    return f"{source_folder(dataset_id)}/{ingested:%Y/%m/%d}/{digest}"


def landing_object_key(upload_id: str, name: str) -> str:
    return f"{LANDING_UPLOAD_PREFIX}{upload_id}/{name}"


def data_path(bucket: str) -> str:
    """The DuckLake DATA_PATH for an attach: the staging layer's bucket."""
    return f"s3://{bucket}/"


def schema_path(bucket: str) -> str:
    """The absolute path a layer schema's `ducklake_schema` row carries."""
    return f"s3://{bucket}/"


class SchemaPathError(RuntimeError):
    """A layer schema's stored path is not its bucket, and it already has tables."""


def ensure_layer_schemas(con, buckets: dict[str, str], catalog: str = "lake") -> list[str]:
    """Create the intermediate and curated schemas, each with its bucket as its path.

    `con` is a DuckDB connection with the DuckLake catalog attached as
    `catalog`. DuckLake has no option for a schema's data path, so the path is
    written to the catalog's own `ducklake_schema` row (spike, system_3 #13782
    c87524). It is written only on a schema with no live table: moving files
    that already exist is `move-layers`' job, never a side effect of a
    connect. A schema that holds tables under another path refuses.

    Returns what it changed, one line per schema, for the caller to print.
    """
    meta = f"__ducklake_metadata_{catalog}"
    changed = []
    for schema, layer in SCHEMA_LAYERS.items():
        want = schema_path(buckets[layer])
        con.execute(f"CREATE SCHEMA IF NOT EXISTS {catalog}.{schema}")
        schema_id, path, relative = con.execute(
            f"SELECT schema_id, path, path_is_relative FROM {meta}.ducklake_schema "  # noqa: S608 - fixed names
            "WHERE schema_name = ? AND end_snapshot IS NULL",
            [schema],
        ).fetchone()
        if path == want and not relative:
            continue
        tables = con.execute(
            f"SELECT count(*) FROM {meta}.ducklake_table "  # noqa: S608 - fixed names
            "WHERE schema_id = ? AND end_snapshot IS NULL",
            [schema_id],
        ).fetchone()[0]
        if tables:
            raise SchemaPathError(
                f"schema {schema} holds {tables} table(s) under {path!r}, not {want!r}; "
                "its files would have to move first (lake-skeleton.sh move-layers)"
            )
        con.execute(
            f"UPDATE {meta}.ducklake_schema SET path = ?, path_is_relative = false "  # noqa: S608 - fixed names
            "WHERE schema_id = ? AND end_snapshot IS NULL",
            [want, schema_id],
        )
        changed.append(f"schema {schema} -> {want}")
    return changed


def layer_schema_paths(con, catalog: str = "lake") -> dict[str, tuple[str, bool]]:
    """Every live schema's (path, path_is_relative), for verify to check."""
    meta = f"__ducklake_metadata_{catalog}"
    rows = con.execute(
        f"SELECT schema_name, path, path_is_relative FROM {meta}.ducklake_schema "  # noqa: S608 - fixed names
        "WHERE end_snapshot IS NULL"
    ).fetchall()
    return {name: (path, relative) for name, path, relative in rows}


def _main(argv=None) -> int:
    """`layout.py ensure-schemas` / `ensure-tables`: run by `lake-skeleton.sh up`
    in the duckdb client, as the catalog's owner.

    `ensure-tables` (system_3 #14736) makes the lake's two contract tables,
    `asset_inventory` and `ingest_runs`, and adds any column a contract has
    gained at their tail (`DuckDBCatalogStore.ensure_tables`). The append-only
    roles (the Gmail holder's, the keyed promoter's) cannot create or alter a
    table, so the owner does it here, before their first run, rather than
    whichever runner happens to come first."""
    import argparse
    import os
    import sys

    parser = argparse.ArgumentParser(description="Lake layout helpers (system_3 #12991, #14736).")
    parser.add_argument("command", choices=["ensure-schemas", "ensure-tables"])
    command = parser.parse_args(argv).command
    try:
        buckets = buckets_from_env(os.environ)
    except LegacyLayoutError as exc:
        print(f"refusing: {exc}", file=sys.stderr)
        return 2

    import duckdb

    con = duckdb.connect()
    for extension in ("httpfs", "postgres", "ducklake"):
        con.execute(f"LOAD {extension}")
    con.execute(
        f"""
        CREATE OR REPLACE SECRET garage (
            TYPE s3, KEY_ID '{os.environ["AWS_ACCESS_KEY_ID"]}',
            SECRET '{os.environ["AWS_SECRET_ACCESS_KEY"]}',
            ENDPOINT '{os.environ["LAKE_S3_ENDPOINT"]}', REGION '{os.environ["LAKE_S3_REGION"]}',
            URL_STYLE 'path', USE_SSL false
        )
        """
    )
    con.execute(
        f"ATTACH 'ducklake:postgres:{os.environ['LAKE_CATALOG_DSN']}' AS lake "
        f"(DATA_PATH '{data_path(buckets['staging'])}', DATA_INLINING_ROW_LIMIT 0)"
    )
    if command == "ensure-tables":
        # lake_ingest.py sits one directory up from this file, on the host
        # (scripts/) and in the duckdb client (/work) alike.
        from pathlib import Path

        sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
        import lake_ingest

        con.execute("USE lake")
        lake_ingest.DuckDBCatalogStore(con).ensure_tables()
        print("contract tables in place: asset_inventory, ingest_runs")
        return 0
    try:
        changed = ensure_layer_schemas(con, buckets)
    except SchemaPathError as exc:
        print(f"refusing: {exc}", file=sys.stderr)
        return 1
    for line in changed or ["layer schemas already in place"]:
        print(line)
    return 0


if __name__ == "__main__":
    raise SystemExit(_main())
