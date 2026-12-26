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

**Its rows** (#14215) go only to the Gmail tables. Row-level security on the
four DuckLake tables that carry a `table_id` refuses a row for any other table,
and a data file by an absolute path. Its snapshot must be exactly the next
one, since a forged one with counters too low or near 2^63-1 stops the owner's
writes; `prove_row_bounds` attempts each.

No probe prints a credential, a DSN or a row: only labels, counts, and the
class of a refusal.
"""

from __future__ import annotations

import re
from dataclasses import dataclass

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
# Row-level security (#14215): the role's rows in these four go only to the
# live tables in GMAIL_LAKE_TABLES, as public.gmail_ingest_tables() resolves
# them. Kept in step with lake-skeleton.sh's GMAIL_INGEST_RLS_TABLES and
# GMAIL_INGEST_LAKE_TABLES by the unit test.
RLS_TABLES = (
    "ducklake_data_file",
    "ducklake_file_column_stats",
    "ducklake_table_stats",
    "ducklake_table_column_stats",
)
GMAIL_LAKE_TABLES = ("asset_inventory", "ingest_runs")
# The policies each RLS table must carry, by name: the Gmail role's.
RLS_POLICIES_GMAIL_PREFIX = "gmail_ingest"
SNAPSHOT_COUNTERS = ("schema_version", "next_catalog_id", "next_file_id")
# How far one of the role's snapshots may move next_file_id. Kept in step with
# lake-skeleton.sh's GMAIL_INGEST_FILE_ID_STEP by the unit test.
FILE_ID_STEP = 10000


def rls_policies(prefix: str) -> dict[str, tuple[str, ...]]:
    """The policies each RLS table must carry for the role whose policies are
    named `<prefix>_*` (lake-skeleton.sh's append_role_rls_sql)."""
    return {
        "ducklake_data_file": (f"{prefix}_insert", f"{prefix}_relative", "read_all"),
        "ducklake_file_column_stats": (f"{prefix}_insert", "read_all"),
        "ducklake_table_stats": (f"{prefix}_insert", f"{prefix}_update", "read_all"),
        "ducklake_table_column_stats": (f"{prefix}_insert", f"{prefix}_update", "read_all"),
        # No table_id; its policy keeps the role's snapshots forward-only.
        "ducklake_snapshot": (f"{prefix}_forward", f"{prefix}_insert", "read_all"),
    }


RLS_POLICIES = rls_policies(RLS_POLICIES_GMAIL_PREFIX)


@dataclass(frozen=True)
class AppendRole:
    """One append-only role and its key, as the probes check them.

    Two roles share the shape (system_3 #14736): the Gmail holder's
    (`gmail_ingest`, #14169) and the keyed promoter's (`lake_promoter`,
    #12389-C3-1). Both append to GMAIL_LAKE_TABLES through the same
    DuckDBCatalogStore, under row-level security of their own.

    `key_layers` is each layer's expected access, in probe order: "w" (write,
    no read or list), "rw" (write and read) or "none" (refused all three).
    `own_tables` are catalog tables outside DuckLake the role may read, insert
    into and update, and never delete from.
    """

    label: str
    role: str
    prefix: str
    table_word: str
    probe_key: str
    key_layers: tuple[tuple[str, str], ...]
    foreign_tables: tuple[str, ...]
    own_tables: tuple[str, ...] = ()
    # (table, column) pairs that admit one word and never a sentence: a value
    # with a space is refused, a class name accepted (c95665 on #14736).
    word_columns: tuple[tuple[str, str], ...] = ()

    @property
    def tables_fn(self) -> str:
        return f"public.{self.prefix}_tables()"


GMAIL = AppendRole(
    label="Gmail holder",
    role="gmail_ingest",
    prefix="gmail_ingest",
    table_word="Gmail",
    probe_key=PROBE_KEY,
    key_layers=(("raw", "w"), ("staging", "rw"), ("landing", "none"),
                ("intermediate", "none"), ("curated", "none")),
    foreign_tables=FOREIGN_TABLES + ("lake_promoter_state",),
)

# The keyed promoter (#14736; c95642 on #12389). It promotes `high` uploads
# only: it reads each from landing and deletes it once promoted, PUTs raw and
# never reads it back (the read-back is promote_normal's), and commits the
# catalog rows through DuckLake, whose DATA_PATH is the staging layer.
PROMOTER = AppendRole(
    label="Keyed promoter",
    role="lake_promoter",
    prefix="lake_promoter",
    table_word="promoter",
    probe_key=".lake-promoter-probe",
    key_layers=(("landing", "rw"), ("raw", "w"), ("staging", "rw"),
                ("intermediate", "none"), ("curated", "none")),
    foreign_tables=FOREIGN_TABLES,
    own_tables=("lake_promoter_state",),
    word_columns=(("lake_promoter_state", "last_outcome"),),
)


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


def prove_key_bounds(s3, buckets: dict, spec: AppendRole = GMAIL) -> list[tuple[str, bool, str]]:
    """The key's bounds, as the key itself. `buckets` maps each layer name to
    its bucket (layout.buckets_from_env). Each object it writes is the probe
    key, outside the upload layout (`<source>/<yyyy>/<mm>/<dd>/`), deleted at
    once, and the delete is itself a probe: write covers delete in Garage, so
    the probe it wrote is its to remove."""
    results = []
    who = f"{spec.label} key"
    for layer, mode in spec.key_layers:
        bucket = buckets[layer]
        if mode == "w":
            ok, detail = _s3_ok(lambda: s3.put_object(Bucket=bucket, Key=spec.probe_key, Body=b"x"))
            results.append((f"{who} can write {layer}", ok, detail))
            ok, detail = _s3_refused(lambda: s3.get_object(Bucket=bucket, Key=spec.probe_key))
            results.append((f"{who} CANNOT read {layer} (get)", ok, detail))
            ok, detail = _s3_refused(lambda: s3.list_objects_v2(Bucket=bucket, MaxKeys=1))
            results.append((f"{who} CANNOT read {layer} (list)", ok, detail))
            # Asserted, not discarded (security c95659 on #12389): a verify
            # against the live lake must not leave its probe behind unnoticed.
            ok, detail = _s3_ok(lambda: s3.delete_object(Bucket=bucket, Key=spec.probe_key))
            results.append((f"{who} deletes its probe from {layer}", ok, detail))
        elif mode == "rw":
            ok, detail = _s3_ok(lambda: s3.put_object(Bucket=bucket, Key=spec.probe_key, Body=b"x"))
            results.append((f"{who} can write {layer}", ok, detail))
            ok, detail = _s3_ok(lambda: s3.get_object(Bucket=bucket, Key=spec.probe_key)["Body"].read())
            results.append((f"{who} can read {layer}", ok, detail))
            # Asserted, not discarded (security c95659 on #12389): a verify
            # against the live lake must not leave its probe behind unnoticed.
            ok, detail = _s3_ok(lambda: s3.delete_object(Bucket=bucket, Key=spec.probe_key))
            results.append((f"{who} deletes its probe from {layer}", ok, detail))
        else:
            ok, detail = _s3_refused(lambda: s3.list_objects_v2(Bucket=bucket, MaxKeys=1))
            results.append((f"{who} CANNOT read {layer} (list)", ok, detail))
            ok, detail = _s3_refused(lambda: s3.get_object(Bucket=bucket, Key=spec.probe_key))
            results.append((f"{who} CANNOT read {layer} (get)", ok, detail))
            ok, detail = _s3_refused(lambda: s3.put_object(Bucket=bucket, Key=spec.probe_key, Body=b"x"))
            results.append((f"{who} CANNOT write {layer}", ok, detail))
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


def _rls_refused(error: str | None) -> tuple[bool, str]:
    """Refused by a row-level security policy, and not by anything else: a
    privilege or constraint error would mean the probe did not reach the
    policy at all."""
    if error is None:
        return False, "it SUCCEEDED"
    if "row-level security" in error.lower():
        return True, "refused by row-level security"
    if "permission denied" in error.lower():
        return False, "permission denied, before the policy"
    return False, "not a row-level security refusal"


def _rls_accepted(error: str | None) -> tuple[bool, str]:
    """Let through by the policies. A unique-key error counts: Postgres checks
    the policies before the keys, so a row stopped by its key was admitted."""
    if error is None:
        return True, "accepted, rolled back"
    if "duplicate key" in error.lower():
        return True, "past the policy, stopped by its unique key"
    if "row-level security" in error.lower():
        return False, "REFUSED by row-level security"
    return False, "permission denied" if "permission denied" in error.lower() else "failed"


def _rows_touched(con, alias: str, sql: str) -> int | None:
    """The row count of an UPDATE, read inside a DO block that raises with it,
    so the update never commits. The error text quotes the statement first,
    with its `%`; the count is the one followed by digits."""
    error = _execute(con, alias,
                     "DO $$ DECLARE n bigint; BEGIN " + sql + "; "
                     "GET DIAGNOSTICS n = ROW_COUNT; "
                     "RAISE EXCEPTION 'gmail_probe_rows=%', n; END $$")
    found = re.search(r"gmail_probe_rows=(\d+)", error or "")
    return int(found.group(1)) if found else None


def _snapshot_probes(con, alias: str, spec: AppendRole = GMAIL) -> list[tuple[str, bool, str]]:
    """The role's snapshot must be exactly the next one (security, c90672,
    c90692, c90702): snapshot_id the latest's plus one, schema_version and
    next_catalog_id the latest's, next_file_id within FILE_ID_STEP above the
    latest's. Low counters stop the owner's commits on colliding ids, and far
    high ones on overflow. Each limit is attempted on both sides, next to an
    accepted snapshot, all rolled back."""
    cols = ", ".join(SNAPSHOT_COUNTERS)
    latest = _query(con, alias,
                    f"SELECT snapshot_id, {cols} FROM public.ducklake_snapshot ORDER BY snapshot_id DESC LIMIT 1")
    if not latest:
        return [(f"{spec.label} role can add the next snapshot", False, "not yet: the catalog has no snapshot")]
    sid, sv, nc, nf = (int(v) for v in latest[0])

    def attempt(snap, values):
        return _execute(con, alias, _rolled_back(
            f"INSERT INTO public.ducklake_snapshot (snapshot_id, snapshot_time, {cols}) "
            f"VALUES ({snap}, now(), {', '.join(str(v) for v in values)})"))

    results = []
    for label, snap, values in (
        ("the next snapshot", sid + 1, (sv, nc, nf)),
        ("the next snapshot, next_file_id at the top of its bound", sid + 1, (sv, nc, nf + FILE_ID_STEP)),
    ):
        ok, detail = _rls_accepted(attempt(snap, values))
        results.append((f"{spec.label} role can add {label}", ok, detail))
    for label, snap, values in (
        ("snapshot_id past the next", sid + 2, (sv, nc, nf)),
        ("schema_version below the latest", sid + 1, (sv - 1, nc, nf)),
        ("schema_version above the latest", sid + 1, (sv + 1, nc, nf)),
        ("next_catalog_id below the latest", sid + 1, (sv, nc - 1, nf)),
        ("next_catalog_id above the latest", sid + 1, (sv, nc + 1, nf)),
        ("next_file_id below the latest", sid + 1, (sv, nc, nf - 1)),
        ("next_file_id above its bound", sid + 1, (sv, nc, nf + FILE_ID_STEP + 1)),
    ):
        ok, detail = _rls_refused(attempt(snap, values))
        results.append((f"{spec.label} role CANNOT add a snapshot with {label}", ok, detail))
    return results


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


def prove_catalog_bounds(
    con, alias: str, role: str | None = None, spec: AppendRole = GMAIL,
) -> list[tuple[str, bool, str]]:
    """The role's bounds, as the role itself, over `con` with the role's DSN
    attached as `alias`. `spec` names the role (GMAIL by default)."""
    role = role or spec.role
    results = []
    present = _tables(con, alias)

    missing = [t for t in APPEND_INSERT_TABLES + SHAPE_TABLES if t not in present]
    results.append((
        f"the DuckLake tables the {spec.label}'s grants name exist",
        not missing,
        f"missing {missing}" if missing else "all present",
    ))

    ok, detail = _pg_ok(_execute(con, alias, "SELECT 1 FROM public.ducklake_metadata LIMIT 1"))
    results.append((f"{spec.label} role can read the DuckLake metadata", ok, detail))
    for table in APPEND_INSERT_TABLES:
        if table not in present:
            continue
        ok, detail = _pg_ok(_execute(con, alias, _rolled_back(
            f"INSERT INTO public.{table} SELECT * FROM public.{table} WHERE false")))
        results.append((f"{spec.label} role can INSERT into {table}", ok, detail))
    for table in APPEND_UPDATE_TABLES:
        if table not in present:
            continue
        col = _first_column(con, alias, table)
        ok, detail = _pg_ok(_execute(con, alias, _rolled_back(
            f"UPDATE public.{table} SET {col} = {col} WHERE false")))
        results.append((f"{spec.label} role can UPDATE {table}", ok, detail))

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
            results.append((f"{spec.label} role CANNOT {verb} {table}", ok, detail))
    for table in APPEND_INSERT_TABLES:
        if table not in present:
            continue
        ok, detail = _pg_refused(_execute(con, alias, _rolled_back(
            f"DELETE FROM public.{table} WHERE false")))
        results.append((f"{spec.label} role CANNOT DELETE from {table}", ok, detail))

    ok, detail = _pg_refused(_execute(con, alias, _rolled_back(
        "CREATE TABLE public.gmail_holder_probe (id integer)")))
    results.append((f"{spec.label} role CANNOT CREATE a catalog table", ok, detail))
    ok, detail = _pg_refused(_execute(con, alias, _rolled_back(
        "ALTER TABLE public.ducklake_snapshot ADD COLUMN gmail_holder_probe integer")))
    results.append((f"{spec.label} role CANNOT ALTER a DuckLake table", ok, detail))

    for table in spec.foreign_tables:
        if table not in present:
            continue
        ok, detail = _pg_refused(_execute(con, alias, f"SELECT 1 FROM public.{table} LIMIT 1"))
        results.append((f"{spec.label} role CANNOT read {table}", ok, detail))

    # Its own tables outside DuckLake (the promoter's state row): read,
    # insert and update, each matching no row and rolled back; never delete.
    for table in spec.own_tables:
        if table not in present:
            results.append((f"{spec.label} role's table {table} exists", False, "missing: run 'lake-skeleton.sh up'"))
            continue
        col = _first_column(con, alias, table)
        for verb, sql in (
            ("read", f"SELECT 1 FROM public.{table} LIMIT 1"),
            ("INSERT into", f"INSERT INTO public.{table} SELECT * FROM public.{table} WHERE false"),
            ("UPDATE", f"UPDATE public.{table} SET {col} = {col} WHERE false"),
        ):
            ok, detail = _pg_ok(_execute(con, alias, _rolled_back(sql)))
            results.append((f"{spec.label} role can {verb} {table}", ok, detail))
        ok, detail = _pg_refused(_execute(con, alias, _rolled_back(f"DELETE FROM public.{table} WHERE false")))
        results.append((f"{spec.label} role CANNOT DELETE from {table}", ok, detail))

    # One-word columns: the CHECK is attempted both ways, on an upsert that
    # writes the row whether or not one exists, rolled back.
    for table, column in spec.word_columns:
        if table not in present:
            continue
        for value, want_refused in (("x y", True), ("MissingKekError", False)):
            error = _execute(con, alias, _rolled_back(
                f"INSERT INTO public.{table} (key_loaded, {column}, updated_at) VALUES (false, '{value}', now()) "
                f"ON CONFLICT (id) DO UPDATE SET {column} = '{value}'"))
            if want_refused:
                ok = error is not None and "check constraint" in error.lower()
                detail = "refused by its CHECK" if ok else ("it SUCCEEDED" if error is None else "not a CHECK refusal")
                results.append((f"{spec.label} role CANNOT write a sentence to {table}.{column}", ok, detail))
            else:
                ok, detail = _pg_ok(error)
                results.append((f"{spec.label} role can write a class name to {table}.{column}", ok, detail))

    owned = con.execute(
        f"SELECT count(*) FROM postgres_query('{alias}', "
        f"'SELECT 1 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_roles r ON r.oid = c.relowner "
        f"WHERE r.rolname = current_user')"
    ).fetchone()[0]
    results.append((f"{spec.label} role owns no table", owned == 0, f"{owned} relation(s) owned"))
    flags = con.execute(
        f"SELECT * FROM postgres_query('{alias}', "
        f"'SELECT rolname, rolsuper, rolcreaterole, rolcreatedb, rolbypassrls FROM pg_catalog.pg_roles "
        f"WHERE rolname = current_user')"
    ).fetchone()
    results.append((
        f"{spec.label} role connects as {role}, with no superuser, create or bypass flag",
        flags is not None and flags[0] == role and not any(flags[1:]),
        f"role {flags[0] if flags else None}",
    ))
    return results + prove_row_bounds(con, alias, present, spec)


def _query(con, alias: str, sql: str) -> list:
    return con.execute(
        f"SELECT * FROM postgres_query('{alias}', '{sql.replace(chr(39), chr(39) * 2)}')"
    ).fetchall()


def prove_row_bounds(
    con, alias: str, present: set[str], spec: AppendRole = GMAIL,
) -> list[tuple[str, bool, str]]:
    """Row-level security keeps the role's rows to the Gmail tables (#14215).

    The grants are per catalog table, so they alone let the role add a data
    file to any lake table: #14186 grafted a staging file onto a curated table
    that way. These probes attempt exactly that, in a transaction rolled back,
    and expect the policy, not a privilege, to refuse it.

    The tables outside the Gmail list are found by name here, never through
    public.gmail_ingest_tables(): a probe that asked the function which tables
    are outside it could not see the function widened."""
    results = []
    policy_names = rls_policies(spec.prefix)
    tables = [t for t in policy_names if t in present]

    policies: dict[str, set[str]] = {}
    for table, name in _query(con, alias, "SELECT tablename, policyname FROM pg_catalog.pg_policies WHERE schemaname = 'public'"):
        policies.setdefault(table, set()).add(name)
    on = {r[0]: r[1] for r in _query(con, alias,
          "SELECT relname, relrowsecurity FROM pg_catalog.pg_class "
          "WHERE relnamespace = 'public'::regnamespace AND relkind = 'r'")}
    for table in tables:
        want = set(policy_names[table])
        have = policies.get(table, set())
        good = bool(on.get(table)) and want <= have
        results.append((
            f"row-level security is on for {table}, with its policies",
            good,
            "on, " + ", ".join(sorted(want)) if good
            else f"rls {'on' if on.get(table) else 'OFF'}, missing {sorted(want - have)}",
        ))

    # read_all: the role still reads each table. An empty table cannot show
    # this, so it is a named FAIL until the lake holds data, not a pass.
    for table in tables:
        n = _query(con, alias, f"SELECT count(*) FROM public.{table}")[0][0]
        results.append((f"{spec.label} role reads {table}", n > 0,
                        f"{n} row(s)" if n else "no row visible: the read policy is gone, or the lake holds no data yet"))

    if "ducklake_table" not in present or "ducklake_schema" not in present:
        return results
    live = _query(con, alias,
                  "SELECT t.table_id, s.schema_name, t.table_name FROM public.ducklake_table t "
                  "JOIN public.ducklake_schema s ON s.schema_id = t.schema_id "
                  "WHERE t.end_snapshot IS NULL AND s.end_snapshot IS NULL")
    by_name = {int(i) for i, schema, name in live if schema == "main" and name in GMAIL_LAKE_TABLES}
    others = sorted(int(i) for i, schema, name in live if int(i) not in by_name)
    try:
        resolved = {int(r[0]) for r in _query(con, alias, f"SELECT * FROM {spec.tables_fn}")}
        ok = resolved == by_name and len(by_name) == len(GMAIL_LAKE_TABLES)
        detail = (f"{len(resolved)} table(s), " + (f"exactly the {spec.table_word} tables" if resolved == by_name
                  else f"{len(resolved - by_name)} outside them, {len(by_name - resolved)} of them missing"))
    except Exception as exc:  # noqa: BLE001 - missing, or not executable by the role
        ok, detail = False, f"the function cannot be called ({type(exc).__name__})"
    results.append((
        f"the {spec.table_word} tables resolve for the role, and only they (" + ", ".join(GMAIL_LAKE_TABLES) + ")",
        ok, detail,
    ))

    # A table outside the list: a real one where the lake has one, else an id
    # no table has, which the policy must refuse all the same.
    other = others[0] if others else -1
    where = "another lake table" if others else "no other lake table yet; an unused id"
    if "ducklake_data_file" in present:
        ok, detail = _rls_refused(_execute(con, alias, _rolled_back(
            "INSERT INTO public.ducklake_data_file (data_file_id, table_id, path, path_is_relative) "
            f"VALUES (-1, {other}, 'gmail-holder-probe.parquet', true)")))
        results.append((f"{spec.label} role CANNOT add a data file to a table outside the {spec.table_word} tables",
                        ok, f"{detail} ({where})"))
        if by_name:
            ok, detail = _rls_accepted(_execute(con, alias, _rolled_back(
                "INSERT INTO public.ducklake_data_file (data_file_id, table_id, path, path_is_relative) "
                f"VALUES (-1, {min(by_name)}, 'gmail-holder-probe.parquet', true)")))
            results.append((f"{spec.label} role can add a data file to a {spec.table_word} table, by a relative path", ok, detail))
            ok, detail = _rls_refused(_execute(con, alias, _rolled_back(
                "INSERT INTO public.ducklake_data_file (data_file_id, table_id, path, path_is_relative) "
                f"VALUES (-1, {min(by_name)}, 's3://gmail-holder-probe/x.parquet', false)")))
            results.append((f"{spec.label} role CANNOT add a data file by an absolute path", ok, detail))
    if "ducklake_file_column_stats" in present:
        ok, detail = _rls_refused(_execute(con, alias, _rolled_back(
            f"INSERT INTO public.ducklake_file_column_stats (data_file_id, table_id, column_id) VALUES (-1, {other}, -1)")))
        results.append((f"{spec.label} role CANNOT add file stats for a table outside the {spec.table_word} tables",
                        ok, f"{detail} ({where})"))
        if by_name:
            ok, detail = _rls_accepted(_execute(con, alias, _rolled_back(
                f"INSERT INTO public.ducklake_file_column_stats (data_file_id, table_id, column_id) VALUES (-1, {min(by_name)}, -1)")))
            results.append((f"{spec.label} role can add file stats for a {spec.table_word} table", ok, detail))

    gmail_ids = ", ".join(str(i) for i in sorted(by_name)) or "-1"
    other_ids = ", ".join(str(i) for i in others) or "-1"
    for table in APPEND_UPDATE_TABLES:
        if table not in present:
            continue
        key = ", column_id" if table == "ducklake_table_column_stats" else ""
        val = ", -1" if key else ""
        if by_name:
            ok, detail = _rls_accepted(_execute(con, alias, _rolled_back(
                f"INSERT INTO public.{table} (table_id{key}) VALUES ({min(by_name)}{val})")))
            results.append((f"{spec.label} role can add {table} for a {spec.table_word} table", ok, detail))
        ok, detail = _rls_refused(_execute(con, alias, _rolled_back(
            f"INSERT INTO public.{table} (table_id{key}) VALUES ({other}{val})")))
        results.append((f"{spec.label} role CANNOT add {table} for a table outside the {spec.table_word} tables",
                        ok, f"{detail} ({where})"))

        # Accepted next to refused: an UPDATE of the Gmail tables' stats
        # touches their rows, and one of any other table's touches none. Each
        # side needs a row to touch, read through read_all, or it proves
        # nothing; without one it is a named FAIL.
        mine = _query(con, alias, f"SELECT count(*) FROM public.{table} WHERE table_id IN ({gmail_ids})")[0][0]
        touched = _rows_touched(con, alias, f"UPDATE public.{table} SET table_id = table_id WHERE table_id IN ({gmail_ids})")
        results.append((
            f"{spec.label} role can UPDATE {table} of the {spec.table_word} tables",
            bool(mine) and touched == mine,
            f"touched {touched} of {mine}" if mine else f"not yet: no {spec.table_word} table has a stats row (no ingest yet)",
        ))
        theirs = _query(con, alias, f"SELECT count(*) FROM public.{table} WHERE table_id IN ({other_ids})")[0][0]
        touched = _rows_touched(con, alias, f"UPDATE public.{table} SET table_id = table_id WHERE table_id IN ({other_ids})")
        results.append((
            f"{spec.label} role CANNOT UPDATE {table} of a table outside the {spec.table_word} tables",
            bool(theirs) and touched == 0,
            f"touched {touched} of the {theirs} row(s) it can read" if theirs
            else "not yet: no other lake table has a stats row to probe",
        ))

    if "ducklake_snapshot" in present:
        results += _snapshot_probes(con, alias, spec)

    # A temp table named like the catalog's must not widen the list: the
    # function reads schema-qualified tables, and pg_temp is last on its path.
    # Every live table is renamed into the list in the shadow, so a function
    # that read it would return them all.
    error = _execute(con, alias,
        "DO $$ DECLARE n bigint; BEGIN "
        "CREATE TEMP TABLE ducklake_table AS SELECT * FROM public.ducklake_table; "
        "CREATE TEMP TABLE ducklake_schema AS SELECT * FROM public.ducklake_schema; "
        "UPDATE pg_temp.ducklake_table SET table_name = 'asset_inventory'; "
        "UPDATE pg_temp.ducklake_schema SET schema_name = 'main'; "
        f"SELECT count(*) INTO n FROM {spec.tables_fn}; "
        "RAISE EXCEPTION 'gmail_probe_rows=%', n; END $$")
    found = re.search(r"gmail_probe_rows=(\d+)", error or "")
    if found:
        shadow = int(found.group(1))
        ok = shadow == len(by_name)
        detail = f"{shadow} table(s) under the shadow, {len(by_name)} by name, of {len(by_name) + len(others)} live"
    elif error and "temporary tables" in error.lower():
        ok, detail = True, "the role cannot make temp tables"
    else:
        ok, detail = False, "the probe did not run"
    results.append((f"a temp table shadowing ducklake_table does not widen the {spec.table_word} tables", ok, detail))

    ok, detail = _pg_refused(_execute(con, alias, _rolled_back(
        f"CREATE OR REPLACE FUNCTION {spec.tables_fn} RETURNS SETOF bigint "
        "LANGUAGE sql AS 'SELECT table_id FROM public.ducklake_table'")))
    results.append((f"{spec.label} role CANNOT change which tables are the {spec.table_word} tables", ok, detail))
    return results
