"""The Gmail key holder's grants, proven by attempt (system_3 #14169).

Security's condition 3 (c83518 on #12990) gives the holder its own Garage key
and catalog role, each as narrow as the pull, the ingest and the link need.
`lake-skeleton.sh up` makes them; this module is how they are checked. Two
callers run the same probes: `verify` against the live lake, and
tests/lake_gmail_ingest_grants_unit.sh against a throwaway Garage and Postgres,
where the negative controls widen a grant and expect a probe to go red.

**The key** (`lake-skeleton-gmail-holder`) may WRITE the raw bucket and
neither read nor list it: the ingest PUTs each encrypted object there and reads
none back. It may read and write the staging layer, DuckLake's DATA_PATH, since
the ingest reads `asset_inventory` to skip known objects. Landing,
intermediate and curated refuse it everything.

**The role** (`gmail_ingest`) may append rows to the lake's existing tables
and do nothing else. Every write probe is a statement that matches no row
(`WHERE false`), run in a transaction that is always rolled back. Postgres
checks the privilege when it plans the statement, so the probe proves the grant
without touching a row of the live catalog.

No probe prints a credential, a DSN or a row: only labels, counts, and the
class of a refusal.
"""

from __future__ import annotations

PROBE_KEY = ".gmail-holder-probe"

# What a DuckLake append writes, read off Postgres's own statement log on a
# scratch catalog (#14169). Kept in step with lake-skeleton.sh's
# GMAIL_INGEST_INSERT_TABLES and GMAIL_INGEST_UPDATE_TABLES by the unit test.
# The first append to an empty table INSERTs its two stats rows; later
# appends UPDATE them.
APPEND_INSERT_TABLES = (
    "ducklake_snapshot",
    "ducklake_snapshot_changes",
    "ducklake_data_file",
    "ducklake_file_column_stats",
    "ducklake_table_stats",
    "ducklake_table_column_stats",
)
APPEND_UPDATE_TABLES = ("ducklake_table_stats", "ducklake_table_column_stats")
# Writing any of these would change the lake's shape (create, alter or drop a
# table or schema) or delete rows; the role may only read them.
SHAPE_TABLES = ("ducklake_table", "ducklake_column", "ducklake_schema", "ducklake_delete_file")
# Catalog tables that are not DuckLake's: the role may not even read them.
FOREIGN_TABLES = ("staged_uploads", "staged_uploads_read", "gmail_attachment_links")


# --- the key ---------------------------------------------------------------

def _s3_refused(fn) -> tuple[bool, str]:
    """(True, code) only when Garage REFUSES; a missing bucket, a timeout or a
    wrong endpoint is not a refusal (verify's `denied`, security c59052)."""
    try:
        fn()
    except Exception as exc:  # noqa: BLE001 - classified below
        resp = getattr(exc, "response", None) or {}
        code = resp.get("Error", {}).get("Code", "")
        status = resp.get("ResponseMetadata", {}).get("HTTPStatusCode")
        if code in ("AccessDenied", "Forbidden", "403") or status == 403:
            return True, code or "HTTP 403"
        return False, f"not an access refusal: {type(exc).__name__}: {code or exc}"
    return False, "it SUCCEEDED"


def _s3_ok(fn) -> tuple[bool, str]:
    try:
        fn()
    except Exception as exc:  # noqa: BLE001
        resp = getattr(exc, "response", None) or {}
        return False, f"{type(exc).__name__}: {resp.get('Error', {}).get('Code', '')}"
    return True, "succeeded"


def prove_key_bounds(s3, buckets: dict) -> list[tuple[str, bool, str]]:
    """The holder key's bounds, as the key itself. `buckets` maps each layer
    name to its bucket (layout.buckets_from_env). Each object it writes is the
    probe key, deleted at once."""
    raw, staging = buckets["raw"], buckets["staging"]
    results = []

    ok, detail = _s3_ok(lambda: s3.put_object(Bucket=raw, Key=PROBE_KEY, Body=b"x"))
    results.append(("Gmail holder key can write raw", ok, detail))
    ok, detail = _s3_refused(lambda: s3.get_object(Bucket=raw, Key=PROBE_KEY))
    results.append(("Gmail holder key CANNOT read raw (get)", ok, detail))
    ok, detail = _s3_refused(lambda: s3.list_objects_v2(Bucket=raw, MaxKeys=1))
    results.append(("Gmail holder key CANNOT read raw (list)", ok, detail))
    # Write covers delete in Garage, so the probe it wrote is its to remove.
    _s3_ok(lambda: s3.delete_object(Bucket=raw, Key=PROBE_KEY))

    ok, detail = _s3_ok(lambda: s3.put_object(Bucket=staging, Key=PROBE_KEY, Body=b"x"))
    results.append(("Gmail holder key can write staging", ok, detail))
    ok, detail = _s3_ok(lambda: s3.get_object(Bucket=staging, Key=PROBE_KEY)["Body"].read())
    results.append(("Gmail holder key can read staging", ok, detail))
    _s3_ok(lambda: s3.delete_object(Bucket=staging, Key=PROBE_KEY))

    for layer in ("landing", "intermediate", "curated"):
        bucket = buckets[layer]
        ok, detail = _s3_refused(lambda: s3.list_objects_v2(Bucket=bucket, MaxKeys=1))
        results.append((f"Gmail holder key CANNOT read {layer} (list)", ok, detail))
        ok, detail = _s3_refused(lambda: s3.get_object(Bucket=bucket, Key=PROBE_KEY))
        results.append((f"Gmail holder key CANNOT read {layer} (get)", ok, detail))
        ok, detail = _s3_refused(lambda: s3.put_object(Bucket=bucket, Key=PROBE_KEY, Body=b"x"))
        results.append((f"Gmail holder key CANNOT write {layer}", ok, detail))
    return results


# --- the role --------------------------------------------------------------

def _execute(con, alias: str, sql: str) -> str | None:
    """Run `sql` on the attached catalog; the error text, or None. After a
    failure the session is rolled back, so the next attempt starts clean."""
    try:
        con.execute(f"CALL postgres_execute('{alias}', '{sql.replace(chr(39), chr(39) * 2)}')")
        return None
    except Exception as exc:  # noqa: BLE001
        try:
            con.execute(f"CALL postgres_execute('{alias}', 'ROLLBACK')")
        except Exception:  # noqa: BLE001 - nothing to roll back
            pass
        return str(exc) or type(exc).__name__


def _pg_refused(error: str | None) -> tuple[bool, str]:
    if error is None:
        return False, "it SUCCEEDED"
    if "permission denied" in error.lower() or "must be owner" in error.lower():
        return True, "permission denied"
    return False, "not a permission refusal"


def _pg_ok(error: str | None) -> tuple[bool, str]:
    if error is None:
        return True, "ran, rolled back"
    return False, "permission denied" if "permission denied" in error.lower() else "failed"


def _rolled_back(sql: str) -> str:
    return f"BEGIN; {sql}; ROLLBACK;"


def _first_column(con, alias: str, table: str) -> str | None:
    row = con.execute(
        f"SELECT * FROM postgres_query('{alias}', "
        f"'SELECT attname FROM pg_catalog.pg_attribute "
        f"WHERE attrelid = ''public.{table}''::regclass AND attnum = 1')"
    ).fetchone()
    return row[0] if row else None


def _tables(con, alias: str) -> set[str]:
    return {
        r[0] for r in con.execute(
            f"SELECT * FROM postgres_query('{alias}', "
            "'SELECT tablename FROM pg_catalog.pg_tables WHERE schemaname = ''public''')"
        ).fetchall()
    }


def prove_catalog_bounds(con, alias: str, role: str = "gmail_ingest") -> list[tuple[str, bool, str]]:
    """The holder role's bounds, as the role itself, over `con` with the
    role's DSN attached as `alias`."""
    results = []
    present = _tables(con, alias)

    missing = [t for t in APPEND_INSERT_TABLES + SHAPE_TABLES if t not in present]
    results.append((
        "the DuckLake tables the Gmail holder's grants name exist",
        not missing,
        f"missing {missing}" if missing else "all present",
    ))

    ok, detail = _pg_ok(_execute(con, alias, "SELECT 1 FROM public.ducklake_metadata LIMIT 1"))
    results.append(("Gmail holder role can read the DuckLake metadata", ok, detail))
    for table in APPEND_INSERT_TABLES:
        if table not in present:
            continue
        ok, detail = _pg_ok(_execute(con, alias, _rolled_back(
            f"INSERT INTO public.{table} SELECT * FROM public.{table} WHERE false")))
        results.append((f"Gmail holder role can INSERT into {table}", ok, detail))
    for table in APPEND_UPDATE_TABLES:
        if table not in present:
            continue
        col = _first_column(con, alias, table)
        ok, detail = _pg_ok(_execute(con, alias, _rolled_back(
            f"UPDATE public.{table} SET {col} = {col} WHERE false")))
        results.append((f"Gmail holder role can UPDATE {table}", ok, detail))

    for table in SHAPE_TABLES:
        if table not in present:
            continue
        col = _first_column(con, alias, table)
        for verb, sql in (
            ("INSERT into", f"INSERT INTO public.{table} SELECT * FROM public.{table} WHERE false"),
            ("UPDATE", f"UPDATE public.{table} SET {col} = {col} WHERE false"),
            ("DELETE from", f"DELETE FROM public.{table} WHERE false"),
        ):
            ok, detail = _pg_refused(_execute(con, alias, _rolled_back(sql)))
            results.append((f"Gmail holder role CANNOT {verb} {table}", ok, detail))
    for table in APPEND_INSERT_TABLES:
        if table not in present:
            continue
        ok, detail = _pg_refused(_execute(con, alias, _rolled_back(
            f"DELETE FROM public.{table} WHERE false")))
        results.append((f"Gmail holder role CANNOT DELETE from {table}", ok, detail))

    ok, detail = _pg_refused(_execute(con, alias, _rolled_back(
        "CREATE TABLE public.gmail_holder_probe (id integer)")))
    results.append(("Gmail holder role CANNOT CREATE a catalog table", ok, detail))
    ok, detail = _pg_refused(_execute(con, alias, _rolled_back(
        "ALTER TABLE public.ducklake_snapshot ADD COLUMN gmail_holder_probe integer")))
    results.append(("Gmail holder role CANNOT ALTER a DuckLake table", ok, detail))

    for table in FOREIGN_TABLES:
        if table not in present:
            continue
        ok, detail = _pg_refused(_execute(con, alias, f"SELECT 1 FROM public.{table} LIMIT 1"))
        results.append((f"Gmail holder role CANNOT read {table}", ok, detail))

    owned = con.execute(
        f"SELECT count(*) FROM postgres_query('{alias}', "
        f"'SELECT 1 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_roles r ON r.oid = c.relowner "
        f"WHERE r.rolname = current_user')"
    ).fetchone()[0]
    results.append(("Gmail holder role owns no table", owned == 0, f"{owned} relation(s) owned"))
    flags = con.execute(
        f"SELECT * FROM postgres_query('{alias}', "
        f"'SELECT rolname, rolsuper, rolcreaterole, rolcreatedb, rolbypassrls FROM pg_catalog.pg_roles "
        f"WHERE rolname = current_user')"
    ).fetchone()
    results.append((
        f"Gmail holder role connects as {role}, with no superuser, create or bypass flag",
        flags is not None and flags[0] == role and not any(flags[1:]),
        f"role {flags[0] if flags else None}",
    ))
    return results
