"""The comparison half of `lake-skeleton.sh restore-test` (system_3 #14251).

`restore-test` restores the newest backup snapshot into a throwaway Garage and
a throwaway Postgres, then runs this script three times in the lake client
image. No run is on both the throwaway network and the live one:

  restored  on the throwaway stack's internal network. DuckLake attached
            READ_ONLY over the restored catalog and Garage. Writes
            restored.json: the catalog's newest snapshot version S and its
            time, every table's row count, every asset_inventory row with the
            sha256 of its restored object's bytes, and the raw bucket's keys.

  live      on the live lake's network, with the explorer's read-only key and
            the explorer_ro catalog role. Attaches the live catalog AT
            snapshot version S (SNAPSHOT_VERSION), so rows added since the
            backup do not count. Writes live.json: that snapshot's time, every
            DuckLake table's row count at S, the asset_inventory rows at S,
            the sha256 of the stored bytes of each `high` object only, and,
            from the catalog at head, whether it still lists each key the
            verdict needs to ask about (below).

  compare   with no network. Reads both files and prints the findings and one
            verdict line. Exit 0 on PASS, 1 on FAIL.

The JSON holds counts, object keys (content addresses) and digests: never an
object's content, a source path or a credential. The credentials reach each
run as one 0600 file mounted read-only at /secrets/creds and read here, never
through the container's environment, which `docker inspect` and
/proc/<pid>/environ show (security c98129 on #14251, condition 1).

The checks, each a named finding. PASS needs every one green:

  0  the restored catalog has at least one asset_inventory row. Zero rows is
     a FAIL, not a green: an empty restore checked nothing.
  1  the live catalog has snapshot S, with the same time. Otherwise the dump
     is not from this catalog's history and nothing below compares.
  2  asset_inventory at S is the same set of (sha256, object_key, sensitivity)
     restored and live, and every DuckLake table has the same row count at S.
     The catalog's plain Postgres tables (staged_uploads and the like) cannot
     be read at S and are not counted: they change after a faithful backup.
  3  every row's object, as restored: a `normal` object's bytes hash to the
     row's sha256 (the plaintext digest; a normal object is stored as-is). A
     `high` object is stored as ciphertext and the KEK is not on the cell, so
     its restored bytes are compared by hash with the live stored bytes. A
     read error is a FAIL: a missing block fails mid-stream, and a listing
     would not show it.
  4  every object in the restored raw bucket has a catalog row (check 7 of
     lake_verify_at_rest.py). The writers put the object first and add its
     row after (lake_ingest.py, lake_promote_staging.py), and the backup
     dumps the catalog before it snapshots Garage, so an object written in
     between is restored with no row in the dump. When the live catalog at
     head has a row for its key, it is named "catalogued after the dump",
     not failed. With no row at head either, it is a FAIL.

A `high` row whose live object is gone cannot be compared. When the live
catalog at head no longer lists its key (removed through the catalog), it is
counted and named. When head still lists it, the live object is lost and the
backup is its only copy: a FAIL (security c98129 on #14251, Q2). A run in
which no object at all was compared is a FAIL.

Without a lake: `python scripts/lake_restore_compare.py --self-test` plants
each failure in in-memory results and checks that each one turns the verdict.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
from urllib.parse import unquote, urlsplit

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(_HERE, "lake"))

SENSITIVITY_HIGH = "high"
CHUNK = 1 << 20

CHECK_ROWS = "0-rows"
CHECK_SNAPSHOT = "1-snapshot"
CHECK_CATALOG = "2-catalog"
CHECK_OBJECTS = "3-objects"
CHECK_UNCATALOGUED = "4-uncatalogued"
CHECKS = (CHECK_ROWS, CHECK_SNAPSHOT, CHECK_CATALOG, CHECK_OBJECTS, CHECK_UNCATALOGUED)

TABLES_QUERY = """
    SELECT schema_name, table_name FROM duckdb_tables()
    WHERE database_name = 'lake' ORDER BY schema_name, table_name
"""
ASSET_QUERY = "SELECT sha256, object_key, sensitivity FROM lake.main.asset_inventory"


# --------------------------------------------------------------------------
# The verdict engine: pure, so the self-test can drive it.
# --------------------------------------------------------------------------

def compare(restored: dict, live: dict) -> list[tuple[str, bool, str]]:
    """Findings as (check, ok, detail). Every check yields at least one."""
    findings: list[tuple[str, bool, str]] = []

    def add(check, ok, detail):
        findings.append((check, ok, detail))

    if restored.get("error"):
        add(CHECK_ROWS, False, f"the restored lake could not be read: {restored['error']}")
        return findings
    rows = restored.get("rows") or []
    add(CHECK_ROWS, bool(rows), f"{len(rows)} asset_inventory row(s) restored"
        if rows else "the restored catalog has no asset_inventory rows")

    if live.get("error"):
        add(CHECK_SNAPSHOT, False, f"the live catalog could not be read at snapshot "
            f"{restored.get('snapshot')}: {live['error']}")
        return findings
    same_snapshot = (live.get("snapshot") == restored.get("snapshot")
                     and live.get("snapshot_time") == restored.get("snapshot_time"))
    add(CHECK_SNAPSHOT, same_snapshot,
        f"snapshot {restored.get('snapshot')} at {restored.get('snapshot_time')}"
        + ("" if same_snapshot else f"; live has {live.get('snapshot')} at "
           f"{live.get('snapshot_time')}"))
    if not same_snapshot:
        return findings

    def triples(rs):
        return {(r["sha256"], r["object_key"], r["sensitivity"]) for r in rs}
    r_set, l_set = triples(rows), triples(live.get("rows") or [])
    only_r, only_l = sorted(r_set - l_set), sorted(l_set - r_set)
    if not only_r and not only_l:
        add(CHECK_CATALOG, True, f"asset_inventory: the same {len(r_set)} row(s) restored and live")
    for t in only_l:
        add(CHECK_CATALOG, False, f"asset_inventory row missing from the restore: {t[1]}")
    for t in only_r:
        add(CHECK_CATALOG, False, f"asset_inventory row not in the live catalog at S: {t[1]}")
    r_tables, l_tables = restored.get("tables") or {}, live.get("tables") or {}
    bad_tables = 0
    for name in sorted(set(r_tables) | set(l_tables)):
        if r_tables.get(name) != l_tables.get(name):
            bad_tables += 1
            add(CHECK_CATALOG, False, f"table {name}: {r_tables.get(name)} row(s) restored, "
                f"{l_tables.get(name)} live at S")
    if not bad_tables:
        add(CHECK_CATALOG, True, f"{len(r_tables)} table(s) have the same row counts")

    live_high = live.get("high_digests") or {}
    at_head = live.get("listed_at_head") or {}
    normal_ok = high_ok = 0
    gone: list[str] = []
    for r in rows:
        key, got = r["object_key"], r.get("restored_sha256")
        if r.get("restored_error"):
            add(CHECK_OBJECTS, False, f"{key}: could not be read from the restore: "
                f"{r['restored_error']}")
            continue
        if r["sensitivity"] == SENSITIVITY_HIGH:
            want = live_high.get(key)
            if want is None:
                add(CHECK_OBJECTS, False, f"{key}: high, not compared (no live digest)")
            elif want == "gone" and at_head.get(key) is False:
                gone.append(key)
            elif want == "gone":
                add(CHECK_OBJECTS, False, f"{key}: high, gone from the live lake while the live "
                    "catalog still lists it; the backup holds the only copy")
            elif isinstance(want, str) and want.startswith("error:"):
                add(CHECK_OBJECTS, False, f"{key}: high, the live object could not be read: "
                    f"{want[6:]}")
            elif got == want:
                high_ok += 1
            else:
                add(CHECK_OBJECTS, False, f"{key}: high, the restored bytes differ from the live ones")
        elif got == r["sha256"]:
            normal_ok += 1
        else:
            add(CHECK_OBJECTS, False, f"{key}: normal, the restored bytes do not hash to the "
                "catalog's sha256")
    compared = normal_ok + high_ok
    add(CHECK_OBJECTS, compared > 0,
        f"{normal_ok} normal object(s) match the catalog, {high_ok} high object(s) match the "
        f"live lake" + (f", {len(gone)} high object(s) removed from the live lake and its "
                        f"catalog since S, not compared: {', '.join(gone)}" if gone else ""))

    catalogued = {r["object_key"] for r in rows}
    if restored.get("raw_keys") is None:
        add(CHECK_UNCATALOGUED, False, "the restored raw bucket could not be listed")
    else:
        extra = sorted(set(restored["raw_keys"]) - catalogued)
        late = [k for k in extra if at_head.get(k) is True]
        for k in extra:
            if at_head.get(k) is not True:
                add(CHECK_UNCATALOGUED, False, f"{k}: in the restored raw bucket with no catalog "
                    "row, here or in the live catalog")
        if len(late) == len(extra):
            add(CHECK_UNCATALOGUED, True, f"{len(restored['raw_keys']) - len(late)} raw object(s), "
                "each with a catalog row" + (f"; {len(late)} catalogued after the dump: "
                                             f"{', '.join(late)}" if late else ""))
    return findings


def verdict(findings) -> bool:
    seen = {check for check, _, _ in findings}
    return all(ok for _, ok, _ in findings) and all(c in seen for c in CHECKS)


def summary(restored: dict, live: dict) -> str:
    rows = restored.get("rows") or []
    high = sum(1 for r in rows if r["sensitivity"] == SENSITIVITY_HIGH)
    return (f"{len(rows)} object(s) hashed ({len(rows) - high} normal, {high} high), "
            f"{len(restored.get('tables') or {})} table(s) at catalog version "
            f"{restored.get('snapshot')}")


# --------------------------------------------------------------------------
# Live adapters: the restored lake and the live lake.
# --------------------------------------------------------------------------

CREDS_PATH = "/secrets/creds"
REDACTED = "<redacted>"
# The password in a URL's userinfo (scheme://user:PASSWORD@host) and in a
# libpq key=value string (password=PASSWORD).
_URL_PASSWORD = re.compile(r"([A-Za-z][A-Za-z0-9+.-]*://[^:/@\s\"']*:)[^@\s\"']*@")
_KV_PASSWORD = re.compile(r"(password\s*=\s*)('[^']*'|[^\s\"']+)", re.IGNORECASE)


def read_creds(path: str = CREDS_PATH) -> dict[str, str]:
    """KEY=VALUE lines from the mounted 0600 file. Never from os.environ."""
    out = {}
    with open(path) as f:
        for line in f:
            line = line.rstrip("\n")
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                out[k] = v
    return out


def _redact(text: str, conf: dict | None) -> str:
    """text with every credential taken out (security c98200 on #14251).

    A failed DuckDB or Postgres attach puts the whole DSN, password included,
    in its message. So every non-empty value of the creds file goes, longest
    first, with the password of any DSN in it both as written and
    percent-decoded, and then any URL or key=value password left over.
    Redact before truncating: a cut must never leave part of a secret.
    """
    values = set()
    for v in (conf or {}).values():
        if not v:
            continue
        values.add(v)
        try:
            password = urlsplit(v).password
        except ValueError:
            password = None
        if password:
            values |= {password, unquote(password)}
    for v in sorted(values, key=len, reverse=True):
        text = text.replace(v, REDACTED)
    text = _URL_PASSWORD.sub(lambda m: m.group(1) + REDACTED + "@", text)
    return _KV_PASSWORD.sub(lambda m: m.group(1) + REDACTED, text)


def _error(exc: BaseException, conf: dict | None, limit: int) -> str:
    """One exception as a finding's text: redacted, then cut to limit."""
    return f"{type(exc).__name__}: {_redact(str(exc), conf)[:limit]}"


def _connect(conf: dict, snapshot=None):
    """DuckLake READ_ONLY over conf's catalog DSN and S3 endpoint.

    With `snapshot`, attached at that version: the catalog as it was then,
    tables dropped since included.
    """
    import duckdb
    import layout

    buckets = layout.buckets_from_env(conf)
    con = duckdb.connect()
    for extension in ("httpfs", "postgres", "ducklake"):
        con.execute(f"LOAD {extension}")
    # As lake_verify_at_rest.py::_connect_lake: DuckDB takes no bound
    # parameters in CREATE SECRET. The values come from this run's env file.
    con.execute(
        f"""CREATE OR REPLACE SECRET garage (
            TYPE s3, KEY_ID '{conf["AWS_ACCESS_KEY_ID"]}',
            SECRET '{conf["AWS_SECRET_ACCESS_KEY"]}',
            ENDPOINT '{conf["LAKE_S3_ENDPOINT"]}',
            REGION '{conf.get("LAKE_S3_REGION", "garage")}',
            URL_STYLE 'path', USE_SSL false)"""
    )
    options = f"DATA_PATH '{layout.data_path(buckets['staging'])}', READ_ONLY"
    if snapshot is not None:
        options += f", SNAPSHOT_VERSION {int(snapshot)}"
    con.execute(f"ATTACH 'ducklake:postgres:{conf['LAKE_CATALOG_DSN']}' AS lake ({options})")
    return con, buckets


def _s3(conf: dict):
    import boto3

    return boto3.client(
        "s3", endpoint_url=f"http://{conf['LAKE_S3_ENDPOINT']}",
        aws_access_key_id=conf["AWS_ACCESS_KEY_ID"],
        aws_secret_access_key=conf["AWS_SECRET_ACCESS_KEY"],
        region_name=conf.get("LAKE_S3_REGION", "garage"))


def _digest(s3, bucket, key) -> str:
    body = s3.get_object(Bucket=bucket, Key=key)["Body"]
    h = hashlib.sha256()
    for chunk in iter(lambda: body.read(CHUNK), b""):
        h.update(chunk)
    return h.hexdigest()


def _snapshot_time(con, version) -> str | None:
    row = con.execute("SELECT snapshot_time FROM ducklake_snapshots('lake') WHERE snapshot_id = ?",
                      [version]).fetchone()
    return None if row is None else str(row[0])


def _table_counts(con) -> dict[str, int]:
    return {f"{s}.{t}": con.execute(f'SELECT count(*) FROM lake."{s}"."{t}"').fetchone()[0]
            for s, t in con.execute(TABLES_QUERY).fetchall()}


def _rows(con) -> list[dict]:
    return [{"sha256": a, "object_key": b, "sensitivity": c}
            for a, b, c in con.execute(ASSET_QUERY).fetchall()]


def read_restored(conf: dict) -> dict:
    con, buckets = _connect(conf)
    snapshot = con.execute("SELECT max(snapshot_id) FROM ducklake_snapshots('lake')").fetchone()[0]
    out = {"snapshot": snapshot, "snapshot_time": _snapshot_time(con, snapshot),
           "tables": _table_counts(con), "rows": _rows(con)}
    s3 = _s3(conf)
    for r in out["rows"]:
        try:
            r["restored_sha256"] = _digest(s3, buckets["raw"], r["object_key"])
        except Exception as exc:  # a missing object or block: a finding, not a crash
            r["restored_error"] = _error(exc, conf, 160)
    try:
        out["raw_keys"] = [o["Key"] for page in s3.get_paginator("list_objects_v2").paginate(
            Bucket=buckets["raw"]) for o in page.get("Contents", [])]
    except Exception:
        out["raw_keys"] = None
    return out


def read_live(conf: dict, restored: dict) -> dict:
    snapshot = restored.get("snapshot")
    if snapshot is None:
        return {"error": "the restored catalog named no snapshot"}
    try:
        con, buckets = _connect(conf, snapshot)
        head, _ = _connect(conf)
    except Exception as exc:
        return {"error": _error(exc, conf, 200)}
    out = {"snapshot": snapshot, "snapshot_time": _snapshot_time(con, snapshot),
           "tables": _table_counts(con), "rows": _rows(con), "high_digests": {}}
    # The keys the verdict asks head about: every high key (one gone from the
    # live lake is a removal only if head no longer lists it) and every
    # restored object with no row in the dump (catalogued after it, or not).
    rows = restored.get("rows") or []
    ask = {r["object_key"] for r in rows if r["sensitivity"] == SENSITIVITY_HIGH}
    ask |= set(restored.get("raw_keys") or []) - {r["object_key"] for r in rows}
    listed = {k for (k,) in head.execute("SELECT object_key FROM lake.main.asset_inventory")
              .fetchall()}
    out["listed_at_head"] = {k: k in listed for k in sorted(ask)}
    s3 = _s3(conf)
    for r in restored.get("rows") or []:
        if r["sensitivity"] != SENSITIVITY_HIGH:
            continue
        key = r["object_key"]
        try:
            out["high_digests"][key] = _digest(s3, buckets["raw"], key)
        except Exception as exc:
            code = getattr(exc, "response", {}).get("Error", {}).get("Code", "")
            out["high_digests"][key] = ("gone" if code in ("NoSuchKey", "404")
                                        else "error:" + _error(exc, conf, 160))
    return out


# --------------------------------------------------------------------------
# Self-test: every finding fires on a plant.
# --------------------------------------------------------------------------

def _self_test() -> bool:
    ok_all = True

    def check(label, cond):
        nonlocal ok_all
        ok_all &= bool(cond)
        print(f"[{'PASS' if cond else 'FAIL'}] {label}")

    n = hashlib.sha256(b"normal").hexdigest()
    h = hashlib.sha256(b"high plaintext").hexdigest()
    cipher = hashlib.sha256(b"AOBJ ciphertext").hexdigest()

    def good():
        restored = {"snapshot": 7, "snapshot_time": "t7",
                    "tables": {"main.asset_inventory": 2, "curated.x": 3},
                    "rows": [{"sha256": n, "object_key": "k/" + n, "sensitivity": "normal",
                              "restored_sha256": n},
                             {"sha256": h, "object_key": "k/" + h, "sensitivity": "high",
                              "restored_sha256": cipher}],
                    "raw_keys": ["k/" + n, "k/" + h]}
        live = {"snapshot": 7, "snapshot_time": "t7",
                "tables": {"main.asset_inventory": 2, "curated.x": 3},
                "rows": [{k: r[k] for k in ("sha256", "object_key", "sensitivity")}
                         for r in restored["rows"]],
                "high_digests": {"k/" + h: cipher}}
        return restored, live

    def red(mutate):
        r, live = good()
        mutate(r, live)
        return not verdict(compare(r, live))

    check("a faithful restore is green", verdict(compare(*good())))
    check("zero rows is red", red(lambda r, l: (r["rows"].clear(), l["rows"].clear(),
                                                r["raw_keys"].clear())))
    check("a restore that could not be read is red", red(lambda r, l: r.update(error="x")))
    check("a live read that failed is red", red(lambda r, l: l.update(error="x")))
    check("another snapshot time is red", red(lambda r, l: l.update(snapshot_time="t8")))
    check("a row missing from the restore is red", red(lambda r, l: l["rows"].append(
        {"sha256": "c" * 64, "object_key": "k/c", "sensitivity": "normal"})))
    check("a table count that differs is red", red(lambda r, l: l["tables"].update({"curated.x": 4})))
    check("a missing object (read error) is red", red(lambda r, l: r["rows"][0].update(
        restored_sha256=None, restored_error="NoSuchKey")))
    check("an altered normal object is red", red(lambda r, l: r["rows"][0].update(
        restored_sha256="d" * 64)))
    check("an altered high object is red", red(lambda r, l: l["high_digests"].update(
        {"k/" + h: "e" * 64})))
    check("a high object with no live digest is red", red(lambda r, l: l["high_digests"].clear()))
    check("an uncatalogued raw object is red", red(lambda r, l: r["raw_keys"].append("k/stray")))
    check("an unlistable raw bucket is red", red(lambda r, l: r.update(raw_keys=None)))
    check("a creds file is read, not the environment",
          _creds_self_test())
    for label, ok in _redact_self_test():
        check(label, ok)
    r, live = good()
    live["high_digests"]["k/" + h] = "gone"
    live["listed_at_head"] = {"k/" + h: True}
    check("a high object gone from live while head still lists it is red",
          not verdict(compare(r, live)))
    live["listed_at_head"] = {}
    check("a high object gone from live with no head answer is red", not verdict(compare(r, live)))
    live["listed_at_head"] = {"k/" + h: False}
    check("a high object removed from live and its catalog is named by key, not red",
          verdict(compare(r, live))
          and f"since S, not compared: k/{h}" in " ".join(d for _, _, d in compare(r, live)))
    r2, l2 = good()
    r2["raw_keys"].append("k/late")
    l2["listed_at_head"] = {"k/late": True}
    check("an object catalogued after the dump is named, not red", verdict(compare(r2, l2))
          and "catalogued after the dump: k/late" in " ".join(d for _, _, d in compare(r2, l2)))
    l2["listed_at_head"] = {"k/late": False}
    check("an object with no row in the dump or at head is red", not verdict(compare(r2, l2)))
    r["rows"] = [r["rows"][1]]
    r["raw_keys"] = ["k/" + h]
    live["rows"] = [live["rows"][1]]
    live["tables"] = r["tables"] = {"main.asset_inventory": 1}
    check("nothing compared at all is red", not verdict(compare(r, live)))
    return ok_all


def _redact_self_test() -> list[tuple[str, bool]]:
    """Each plant, and its control: the unredacted text does hold the secret."""
    pw = "Pl@nt3d:pw/1"
    dsn = f"postgresql://explorer_ro:{pw.replace('@', '%40').replace(':', '%3A').replace('/', '%2F')}@h:5432/d"
    conf = {"LAKE_CATALOG_DSN": dsn, "AWS_SECRET_ACCESS_KEY": "s3cr3tKEYvalue", "EMPTY": ""}
    attach = (f'IO Error: Failed to attach DuckLake MetaData "__ducklake_metadata_lake" at path '
              f'+ "postgres:{dsn}": connection refused')
    libpq = f"connection to server failed: host=h user=explorer_ro password={pw} dbname=d"
    other = "Unable to connect to Postgres at \"postgresql://someone:else@x/y\""
    # The secret straddles position 200: a cut before redacting leaves a part.
    straddle = "x" * 195 + "s3cr3tKEYvalue"
    out = []
    for label, text, secrets in (
            ("a failed DuckLake attach", attach, [dsn, pw, "Pl%40nt3d"]),
            ("a libpq password=", libpq, [pw]),
            ("a DSN not from the creds file", other, ["else"]),
            ("a secret cut by the length limit", straddle, ["s3cr3"])):
        red = _error(RuntimeError(text), conf, 200)
        held = any(x in text[:200] for x in secrets)  # what a cut-first version keeps
        out.append((f"_redact: {label} keeps no credential (control: the raw text holds one)",
                    held and not any(x in red for x in secrets) and REDACTED[:5] in red))
    out.append(("_redact: text with no credential is unchanged",
                _redact("NoSuchKey: k/abc", conf) == "NoSuchKey: k/abc"))
    return out


def _creds_self_test() -> bool:
    import tempfile

    with tempfile.NamedTemporaryFile("w", delete=False) as f:
        f.write("# comment\nAWS_SECRET_ACCESS_KEY=s=cret\nLAKE_CATALOG_DSN=postgresql://u:p@h/d\n")
    try:
        os.environ.pop("AWS_SECRET_ACCESS_KEY", None)
        got = read_creds(f.name)
        return (got == {"AWS_SECRET_ACCESS_KEY": "s=cret",
                        "LAKE_CATALOG_DSN": "postgresql://u:p@h/d"}
                and "AWS_SECRET_ACCESS_KEY" not in os.environ)
    finally:
        os.unlink(f.name)


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    sub = p.add_subparsers(dest="mode")
    a = sub.add_parser("restored")
    a.add_argument("--out", required=True)
    b = sub.add_parser("live")
    b.add_argument("--restored", required=True)
    b.add_argument("--out", required=True)
    c = sub.add_parser("compare")
    c.add_argument("--restored", required=True)
    c.add_argument("--live", required=True)
    c.add_argument("--label", default="", help="the snapshot, for the verdict line")
    p.add_argument("--self-test", action="store_true")
    p.add_argument("--creds", default=CREDS_PATH, help="the mounted 0600 credentials file")
    args = p.parse_args(argv)

    if args.self_test:
        return 0 if _self_test() else 1
    conf: dict = {}
    try:
        return _run(args, conf)
    except Exception as exc:
        # Nothing reaches stderr as a raw traceback: its message is an
        # exception's text, which may hold a DSN (c98200).
        print(f"lake_restore_compare {args.mode}: {_error(exc, conf, 300)}", file=sys.stderr)
        return 2


def _run(args, conf: dict) -> int:
    """One mode. conf is filled in place, so main's guard can redact with it."""
    if args.mode in ("restored", "live"):
        conf.update(read_creds(args.creds))
    if args.mode == "restored":
        try:
            out = read_restored(conf)
        except Exception as exc:
            out = {"error": _error(exc, conf, 200)}
        with open(args.out, "w") as f:
            json.dump(out, f)
        return 0
    if args.mode == "live":
        with open(args.restored) as f:
            restored = json.load(f)
        try:
            out = read_live(conf, restored)
        except Exception as exc:  # past the attach, e.g. a catalog restart mid-read
            out = {"error": _error(exc, conf, 200)}
        with open(args.out, "w") as f:
            json.dump(out, f)
        return 0
    if args.mode == "compare":
        with open(args.restored) as f:
            restored = json.load(f)
        with open(args.live) as f:
            live = json.load(f)
        findings = compare(restored, live)
        for check, ok, detail in findings:
            print(f"  [{'PASS' if ok else 'FAIL'}] {check}: {detail}")
        green = verdict(findings)
        label = f"snapshot {args.label}: " if args.label else ""
        if green:
            print(f"restore-test: PASS - {label}{summary(restored, live)}")
            return 0
        bad = sum(1 for _, ok, _ in findings if not ok)
        print(f"restore-test: FAIL - {label}{bad} finding(s) failed (above)")
        return 1
    print("lake_restore_compare: no mode given (restored, live or compare)", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
