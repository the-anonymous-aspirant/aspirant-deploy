"""The explorer drive role's bounds, proven by attempt (system_3 #14178, D1 of
#14089; security c89672 on #14088, report 1380, C1.2 and C1.5).

`lake-skeleton.sh up` makes schema `drive` (scripts/lake/drive.sql) and the
role `explorer_drive` (bootstrap_drive). This module is what `verify` runs to
show the role can write the drive's records and nothing else, and that the
explorer's read-only role cannot write them at all. Each write that should
work is made inside a transaction that is rolled back, so verify leaves the
records as it found them. A refusal counts only when Postgres says "permission
denied" or "must be owner": a syntax or connection error proves nothing.

Decision 2's limits, which hold in the database as well (C3.2), are attempted
row by row in tests/lake_drive_unit.sh, on a throwaway catalog, not here.
"""

from __future__ import annotations

DRIVE_RW_TABLES = ("buckets", "items")
DRIVE_APPEND_TABLES = ("events",)
# DuckLake's own metadata, where a layer's data path lives (report 1380 E7),
# and the tables a DuckLake write such as an asset_inventory row would touch.
DUCKLAKE_TABLES = ("ducklake_schema", "ducklake_data_file", "ducklake_snapshot")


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


def _refused(error: str | None) -> tuple[bool, str]:
    if error is None:
        return False, "it SUCCEEDED"
    low = error.lower()
    if "permission denied" in low or "must be owner" in low:
        return True, "permission denied"
    return False, "not a permission refusal"


def _ok(error: str | None) -> tuple[bool, str]:
    if error is None:
        return True, "ran, rolled back"
    return False, "permission denied" if "permission denied" in error.lower() else "failed"


def _rolled_back(sql: str) -> str:
    return f"BEGIN; {sql}; ROLLBACK;"


def _one(con, alias: str, sql: str):
    row = con.execute(
        f"SELECT * FROM postgres_query('{alias}', '{sql.replace(chr(39), chr(39) * 2)}')"
    ).fetchone()
    return row[0] if row else None


def prove_drive_role(con, alias: str, role: str = "explorer_drive") -> list[tuple[str, bool, str]]:
    """`explorer_drive`'s bounds, as the role itself, over `con` with its DSN
    attached as `alias`."""
    results = []

    for t in DRIVE_RW_TABLES:
        ok, detail = _ok(_execute(con, alias, f"SELECT 1 FROM drive.{t} LIMIT 1"))
        results.append((f"explorer_drive can read drive.{t}", ok, detail))
        ok, detail = _ok(_execute(con, alias, _rolled_back(f"UPDATE drive.{t} SET name = name WHERE false")))
        results.append((f"explorer_drive can update drive.{t}", ok, detail))
        ok, detail = _refused(_execute(con, alias, _rolled_back(f"DELETE FROM drive.{t} WHERE false")))
        results.append((f"explorer_drive CANNOT delete from drive.{t}", ok, detail))

    # A real insert of each kind, rolled back: an operator bucket, and a folder
    # at Raw's root. Both are writes the drive's pages make.
    ok, detail = _ok(_execute(con, alias, _rolled_back(
        "INSERT INTO drive.buckets (kind, name) VALUES ('operator', 'verify probe')")))
    results.append(("explorer_drive can insert into drive.buckets", ok, detail))
    ok, detail = _ok(_execute(con, alias, _rolled_back(
        "INSERT INTO drive.items (kind, bucket_id, bucket_kind, name) "
        "SELECT 'folder', id, kind, 'verify probe' FROM drive.buckets WHERE kind = 'raw'")))
    results.append(("explorer_drive can insert into drive.items", ok, detail))

    ok, detail = _ok(_execute(con, alias, _rolled_back(
        "INSERT INTO drive.events (subject, action, outcome) VALUES ('verify', 'probe', 'ok')")))
    results.append(("explorer_drive can append to drive.events", ok, detail))
    ok, detail = _refused(_execute(con, alias, "SELECT 1 FROM drive.events LIMIT 1"))
    results.append(("explorer_drive CANNOT read drive.events", ok, detail))
    ok, detail = _refused(_execute(con, alias, _rolled_back("UPDATE drive.events SET action = action WHERE false")))
    results.append(("explorer_drive CANNOT update drive.events", ok, detail))
    ok, detail = _refused(_execute(con, alias, _rolled_back("DELETE FROM drive.events WHERE false")))
    results.append(("explorer_drive CANNOT delete from drive.events", ok, detail))

    for t in DUCKLAKE_TABLES:
        ok, detail = _refused(_execute(con, alias, f"SELECT 1 FROM public.{t} LIMIT 1"))
        results.append((f"explorer_drive CANNOT read {t}", ok, detail))
        ok, detail = _refused(_execute(con, alias, _rolled_back(
            f"INSERT INTO public.{t} SELECT * FROM public.{t} WHERE false")))
        results.append((f"explorer_drive CANNOT insert into {t}", ok, detail))
    ok, detail = _refused(_execute(con, alias, _rolled_back(
        "UPDATE public.ducklake_schema SET path = path WHERE false")))
    results.append(("explorer_drive CANNOT update ducklake_schema (a layer's data path)", ok, detail))

    for schema in ("drive", "public"):
        ok, detail = _refused(_execute(con, alias, _rolled_back(f"CREATE TABLE {schema}.verify_probe (x int)")))
        results.append((f"explorer_drive CANNOT create a table in {schema}", ok, detail))
    ok, detail = _refused(_execute(con, alias, _rolled_back(
        "ALTER TABLE drive.items DISABLE TRIGGER items_guard")))
    results.append(("explorer_drive CANNOT switch off the drive's limits", ok, detail))
    ok, detail = _refused(_execute(con, alias, _rolled_back(
        "ALTER TABLE drive.items DROP CONSTRAINT raw_item_never_trashed")))
    results.append(("explorer_drive CANNOT drop a limit", ok, detail))
    ok, detail = _refused(_execute(con, alias, _rolled_back(
        "DROP TRIGGER items_guard ON drive.items")))
    results.append(("explorer_drive CANNOT drop a guard's trigger", ok, detail))
    ok, detail = _refused(_execute(con, alias, _rolled_back(
        "CREATE OR REPLACE FUNCTION drive.refuse(limit_name text) RETURNS void "
        "LANGUAGE sql AS 'SELECT NULL'")))
    results.append(("explorer_drive CANNOT replace a guard's function", ok, detail))
    # Security c90441: a temp table named pg_class must not make the role
    # pass drive.acting_as_owner. The refusal must be the limit's own.
    err = _execute(con, alias, _rolled_back(
        "CREATE TEMP TABLE pg_class (oid oid, relowner oid); "
        "INSERT INTO pg_temp.pg_class SELECT 'drive.items'::pg_catalog.regclass, r.oid "
        "FROM pg_catalog.pg_roles r WHERE r.rolname = current_user; "
        "INSERT INTO drive.items (kind, bucket_id, bucket_kind, name, sha256) "
        "SELECT 'file', id, kind, 'verify-probe.bin', repeat('0', 64) FROM drive.buckets WHERE kind = 'raw'"))
    ok = err is not None and "filed_by_promotion_only" in err
    results.append(("explorer_drive CANNOT pass as the owner behind a temp table named pg_class", ok,
                    "refused by filed_by_promotion_only" if ok else ("it SUCCEEDED" if err is None else "refused for another reason")))

    owned = _one(con, alias,
                 "SELECT count(*) FROM pg_catalog.pg_class c "
                 "JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace "
                 f"WHERE pg_catalog.pg_get_userbyid(c.relowner) = '{role}' "
                 "AND n.nspname NOT IN ('pg_catalog', 'information_schema')")
    results.append(("explorer_drive owns no table", owned == 0, f"owns {owned}"))
    flags = _one(con, alias,
                 "SELECT rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls "
                 f"FROM pg_catalog.pg_roles WHERE rolname = '{role}'")
    results.append(("explorer_drive has no role attributes", flags is False, f"flags {flags}"))
    return results


def prove_ro_cannot_write_drive(con, alias: str) -> list[tuple[str, bool, str]]:
    """explorer_ro, the explorer's DuckLake attach, writes no drive record
    (C1.5) and does not read them either: the drive DSN is the drive's only
    door (C1.3)."""
    results = []
    for t in DRIVE_RW_TABLES + DRIVE_APPEND_TABLES:
        ok, detail = _refused(_execute(con, alias, _rolled_back(
            f"INSERT INTO drive.{t} SELECT * FROM drive.{t} WHERE false")))
        results.append((f"explorer_ro CANNOT insert into drive.{t}", ok, detail))
        ok, detail = _refused(_execute(con, alias, _rolled_back(f"DELETE FROM drive.{t} WHERE false")))
        results.append((f"explorer_ro CANNOT delete from drive.{t}", ok, detail))
    ok, detail = _refused(_execute(con, alias, _rolled_back("UPDATE drive.items SET name = name WHERE false")))
    results.append(("explorer_ro CANNOT update drive.items", ok, detail))
    return results
