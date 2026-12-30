"""Promotion and the drive's records, against a real catalog and Garage
(system_3 #14179, D2 of #14089; report 1380, C5.1 to C5.3; security c97265,
plan review c97266 on #14179).

Run by tests/lake_promote_drive_unit.sh in the lake image, after lake-skeleton's
own bootstrap made the catalog in `up`'s order. The real `promote()` runs in
this process, with its DuckLake attach, as the 5-minute cron runs it (the
owner) and as the keyed promoter runs it (`lake_promoter`, with a synthetic
key). The explorer's writes are made as `explorer_drive`, over its own DSN.

Every name and byte is invented. Nothing here reaches the served explorer or
the live lake (C7.1).

Each case has a negative control: the guard it is about removed (a function
replaced by a copy without it, then restored from drive.sql), which must turn
the case's own check red, or show the wrong outcome the guard prevents.
"""

from __future__ import annotations

import contextlib
import hashlib
import io
import json
import os
import sys
from datetime import datetime, timezone

import boto3

sys.path[:0] = ["/work", "/work/lake", "/work/kek"]
import catalog  # noqa: E402
import catalog_lock  # noqa: E402
import drive_place  # noqa: E402
import drive_records  # noqa: E402
import lake_ingest  # noqa: E402
import lake_promote_staging as P  # noqa: E402
import layout  # noqa: E402

fails = 0


def check(label: str, ok: bool, detail: str = "") -> bool:
    global fails
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok or not detail else f" — {detail}"))
    if not ok:
        fails += 1
    return bool(ok)


ENV = os.environ
BUCKETS = layout.buckets_from_env(ENV)
LANDING, RAW = BUCKETS["landing"], BUCKETS["raw"]
OWNER_DSN = ENV["LAKE_CATALOG_DSN"]
DRIVE_DSN = ENV["LAKE_CATALOG_DRIVE_DSN"]
PROMOTER_DSN = ENV["LAKE_CATALOG_PROMOTER_DSN"]
DRIVE_SQL = open("/work/lake/drive.sql", encoding="utf-8").read()
NOW = datetime(2026, 12, 26, 12, 0, tzinfo=timezone.utc)


def s3_as(access, secret):
    return boto3.client("s3", endpoint_url=f"http://{ENV['LAKE_S3_ENDPOINT']}", aws_access_key_id=access,
                        aws_secret_access_key=secret, region_name=ENV["LAKE_S3_REGION"])


s3 = s3_as(ENV["AWS_ACCESS_KEY_ID"], ENV["AWS_SECRET_ACCESS_KEY"])
lake_con = lake_ingest._connect_lake(BUCKETS["staging"], ENV["LAKE_S3_ENDPOINT"], ENV["LAKE_S3_REGION"], OWNER_DSN)
store = lake_ingest.DuckDBCatalogStore(lake_con)


def pg(dsn, name):
    return catalog_lock.connect(dsn, name)  # autocommit


OWNER = pg(OWNER_DSN, "test-owner")
EX = pg(DRIVE_DSN, "test-explorer")


def one(conn, sql, params=()):
    row = conn.execute(sql, params).fetchone()
    return row


def val(conn, sql, params=()):
    row = one(conn, sql, params)
    return row[0] if row else None


RAW_ID = val(OWNER, "SELECT id FROM drive.buckets WHERE kind = 'raw'")
LANDING_ID = val(OWNER, "SELECT id FROM drive.buckets WHERE kind = 'landing'")


def new_bucket(name):
    return val(EX, "INSERT INTO drive.buckets (kind, name) VALUES ('operator', %s) RETURNING id", (name,))


def new_folder(bucket, kind, name, parent=None):
    return val(EX, "INSERT INTO drive.items (kind, bucket_id, bucket_kind, parent_id, name) "
                   "VALUES ('folder', %s, %s, %s, %s) RETURNING id", (bucket, kind, parent, name))


def waiting_row(upload_id, name, dest_bucket, dest_kind, dest_parent=None):
    return val(EX, "INSERT INTO drive.items (kind, bucket_id, bucket_kind, name, upload_id, dest_bucket_id, "
                   "dest_bucket_kind, dest_parent_id) VALUES ('file', %s, 'landing', %s, %s, %s, %s, %s) "
                   "RETURNING id", (LANDING_ID, name, upload_id, dest_bucket, dest_kind, dest_parent))


def row(item_id):
    r = one(OWNER, "SELECT bucket_kind, bucket_id, parent_id, sha256, dest_bucket_id, version, "
                   "trashed_at IS NOT NULL, name FROM drive.items WHERE id = %s", (item_id,))
    keys = ("bucket_kind", "bucket_id", "parent_id", "sha256", "dest", "version", "trashed", "name")
    return dict(zip(keys, r)) if r else None


SEQ = [0]


def stage(upload_id, *, filename="invented-note.txt", data=None, sensitivity="normal", cat="docs"):
    SEQ[0] += 1
    data = data if data is not None else f"SYNTHETIC upload {upload_id} {SEQ[0]}\n".encode()
    digest = hashlib.sha256(data).hexdigest()
    s3.put_object(Bucket=LANDING, Key=P._object_key(upload_id), Body=data)
    s3.put_object(Bucket=LANDING, Key=P._manifest_key(upload_id), Body=json.dumps({
        "claimed_sha256": digest, "bucket": cat, "sensitivity": sensitivity,
        "source_filename": filename, "mime": "text/plain", "size_bytes": len(data),
        "upload_time": "2026-12-26T00:00:00Z",
    }).encode())
    return digest


def staged(upload_id):
    listing = s3.list_objects_v2(Bucket=LANDING, Prefix=f"{P.LANDING_PREFIX}{upload_id}/")
    return len(listing.get("Contents") or [])


def clear_landing():
    for page in s3.get_paginator("list_objects_v2").paginate(Bucket=LANDING):
        for o in page.get("Contents") or []:
            s3.delete_object(Bucket=LANDING, Key=o["Key"])


def asset(digest):
    return lake_con.execute("SELECT object_key, dataset_id, sensitivity FROM asset_inventory WHERE sha256 = ?",
                            [digest]).fetchone()


def n_assets(digest):
    return lake_con.execute("SELECT count(*) FROM asset_inventory WHERE sha256 = ?", [digest]).fetchone()[0]


def run(*, drive=None, place=False, **kw):
    own = drive is None
    drive = drive if drive is not None else drive_records.DriveRecords.connect(OWNER_DSN)
    try:
        return P.promote(s3=s3, landing_bucket=LANDING, bucket=RAW, store=store, normal_only=True,
                         now=NOW, drive=drive, place=place, **kw)
    finally:
        if own:
            drive.close()


def reason(summary, upload_id):
    for f in summary["failed"]:
        if f["upload_id"] == upload_id:
            return f.get("reason") or f["error_class"]
    return None


# --- guard removal: a function replaced by a copy, then restored -------------

def fn_block(name):
    start = DRIVE_SQL.index(f"CREATE OR REPLACE FUNCTION drive.{name}(")
    end = DRIVE_SQL.index("$fn$;", DRIVE_SQL.index("AS $fn$", start) + 7) + len("$fn$;")
    return DRIVE_SQL[start:end]


@contextlib.contextmanager
def swapped(name, *pairs):
    """drive.<name> with each (old, new) replaced, for the block's life."""
    original = fn_block(name)
    changed = original
    for old, new in pairs:
        assert changed.count(old) >= 1, f"{name}: {old!r} not found"
        changed = changed.replace(old, new)
    OWNER.execute(changed)
    try:
        yield
    finally:
        OWNER.execute(original)


NO_ROW_LOCK = ("   FOR UPDATE;", ";")
NO_SHARE_LOCKS = (" FOR SHARE;", ";")
STATE_ALWAYS_WAITING = ("BEGIN\n  SELECT i.bucket_kind",
                        "BEGIN\n  IF (SELECT bucket_kind FROM drive.items WHERE id = item) = 'landing' THEN "
                        "RETURN 'waiting'; END IF;\n  SELECT i.bucket_kind")


# ===========================================================================
print("promote() refuses a run that writes with no drive:")
try:
    P.promote(s3=s3, landing_bucket=LANDING, bucket=RAW, store=store, normal_only=True, now=NOW)
    check("promote() with no drive= refuses", False, "it ran")
except ValueError as exc:
    check("promote() with no drive= refuses before it reads anything", "drive" in str(exc), str(exc))

# ===========================================================================
print("privileges: the ledger, the functions, and lake_promoter's reach:")
for role in ("explorer_drive", "explorer_ro", "lake_promoter", "gmail_ingest"):
    privs = {p: val(OWNER, "SELECT has_table_privilege(%s, 'drive.placed_files', %s)", (role, p))
             for p in ("SELECT", "INSERT", "UPDATE", "DELETE")}
    check(f"{role} has no privilege on drive.placed_files", not any(privs.values()), str(privs))
check("control: explorer_drive does have SELECT, INSERT and UPDATE on drive.items (the reads are real)",
      all(val(OWNER, "SELECT has_table_privilege('explorer_drive', 'drive.items', %s)", (p,))
          for p in ("SELECT", "INSERT", "UPDATE")))
acl = val(OWNER, "SELECT count(*) FROM pg_default_acl d JOIN pg_namespace n ON n.oid = d.defaclnamespace "
                 "WHERE n.nspname = 'drive'")
check("no default privilege is set in schema drive, so no new table inherits a grant", acl == 0, str(acl))
for fn in ("take_upload", "file_upload"):
    check(f"lake_promoter may EXECUTE drive.{fn}",
          val(OWNER, f"SELECT has_function_privilege('lake_promoter', 'drive.{fn}(text, text)', 'EXECUTE')"))
    check(f"explorer_drive and explorer_ro may not EXECUTE drive.{fn} (PUBLIC's default is revoked)",
          not any(val(OWNER, f"SELECT has_function_privilege(%s, 'drive.{fn}(text, text)', 'EXECUTE')", (r,))
                  for r in ("explorer_drive", "explorer_ro")))

PROMOTER = pg(PROMOTER_DSN, "test-promoter")


def refused(conn, sql, params=()):
    try:
        conn.execute(sql, params)
        return False
    except Exception as exc:  # noqa: BLE001
        conn.rollback() if not conn.autocommit else None
        return "permission denied" in str(exc)


direct = {
    "SELECT on drive.items": ("SELECT count(*) FROM drive.items", ()),
    "UPDATE on drive.items": ("UPDATE drive.items SET name = name WHERE false", ()),
    "INSERT on drive.events": ("INSERT INTO drive.events (subject, action, outcome) VALUES ('t', 'x', 'ok')", ()),
}
for label, (sql, params) in direct.items():
    check(f"lake_promoter is refused a direct {label}", refused(PROMOTER, sql, params))
OWNER.execute("GRANT SELECT, UPDATE ON drive.items TO lake_promoter")
OWNER.execute("GRANT INSERT ON drive.events TO lake_promoter")
try:
    for label, (sql, params) in direct.items():
        check(f"control: with the grant added, the same direct {label} goes through",
              not refused(PROMOTER, sql, params))
finally:
    OWNER.execute("REVOKE SELECT, UPDATE ON drive.items FROM lake_promoter")
    OWNER.execute("REVOKE INSERT ON drive.events FROM lake_promoter")
    OWNER.execute("DELETE FROM drive.events WHERE subject = 't'")


def out_columns(fn):
    names, modes = one(OWNER, "SELECT proargnames, proargmodes FROM pg_proc p JOIN pg_namespace n "
                              "ON n.oid = p.pronamespace WHERE n.nspname = 'drive' AND p.proname = %s", (fn,))
    return [n for n, m in zip(names, modes) if m in ("o", "t")]


check("C5.1: take_upload returns (state, item_id) and nothing else: no name, no destination",
      out_columns("take_upload") == ["state", "item_id"], str(out_columns("take_upload")))
OWNER.execute(fn_block("take_upload")
              .replace("drive.take_upload(", "drive.take_upload_planted(")
              .replace("RETURNS TABLE (state text, item_id bigint)", "RETURNS TABLE (state text, item_id bigint, name text)"))
check("control: a planted copy that also returns the name turns that check red",
      out_columns("take_upload_planted") != ["state", "item_id"], str(out_columns("take_upload_planted")))
OWNER.execute("DROP FUNCTION drive.take_upload_planted(text, text)")

print("every deferred trigger in the drive is one file_upload makes IMMEDIATE (security c97303):")


def deferred_triggers():
    return {r[0] for r in OWNER.execute(
        "SELECT t.tgname FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid "
        "JOIN pg_namespace n ON n.oid = c.relnamespace "
        "WHERE n.nspname = 'drive' AND t.tgdeferrable AND NOT t.tgisinternal").fetchall()}


def made_immediate():
    import re
    return set(re.findall(r"SET CONSTRAINTS drive\.([a-z_]+) IMMEDIATE;", fn_block("file_upload")))


check("the deferred triggers on the drive's tables are exactly those file_upload sets IMMEDIATE",
      deferred_triggers() == made_immediate() and made_immediate() == {"items_parent_in_bucket"},
      f"deferred={sorted(deferred_triggers())} immediate={sorted(made_immediate())}")
OWNER.execute("CREATE CONSTRAINT TRIGGER planted_deferred AFTER INSERT ON drive.events "
              "DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION drive.items_parent_in_bucket()")
try:
    check("control: a new deferred trigger on a drive table turns that check red, by name",
          "planted_deferred" in deferred_triggers() - made_immediate(), str(sorted(deferred_triggers())))
finally:
    OWNER.execute("DROP TRIGGER planted_deferred ON drive.events")

# ===========================================================================
print("valid destinations: an operator bucket's folder, and Raw:")
clear_landing()
taxes = new_bucket("Invented Taxes")
y2026 = new_folder(taxes, "operator", "Filing Year")
d1 = stage("up-valid-op", filename="came-in-as-a.txt")
i1 = waiting_row("up-valid-op", "invoice-a.txt", taxes, "operator", y2026)
d2 = stage("up-valid-raw")
i2 = waiting_row("up-valid-raw", "invoice-b.txt", RAW_ID, "raw")
real_summary = summary = run()
r1, r2 = row(i1), row(i2)
check("both are promoted", summary["written_normal"] == 2 and not summary["failed"], str(summary["failed"]))
check("the operator upload is filed in its folder, under the name it chose, with its digest",
      r1["bucket_kind"] == "operator" and r1["bucket_id"] == taxes and r1["parent_id"] == y2026
      and r1["sha256"] == d1 and r1["dest"] is None and r1["name"] == "invoice-a.txt", str(r1))
check("the Raw upload is filed at Raw's root", r2["bucket_kind"] == "raw" and r2["parent_id"] is None
      and r2["sha256"] == d2, str(r2))
check("both staged copies are gone", staged("up-valid-op") == 0 and staged("up-valid-raw") == 0)
ledger = val(OWNER, "SELECT how FROM drive.placed_files WHERE sha256 = %s AND item_id = %s", (d1, i1))
check("the filing is in the ledger, in the same commit", ledger == "promoted", str(ledger))
ev = val(OWNER, "SELECT count(*) FROM drive.events WHERE subject = 'lake-promoter' AND action = 'promote' "
                "AND outcome = 'ok' AND item_ids = ARRAY[%s::bigint]", (i1,))
check("the filing appends a drive.events row naming the item by id only", ev == 1, str(ev))


def key_is_the_manifests(digest):
    a = asset(digest)
    return a == (P._raw_key({"bucket": "docs"}, NOW, digest), "explorer-upload:docs",
                 catalog.SENSITIVITY_NORMAL), a


ok, a1 = key_is_the_manifests(d1)
check("C5.1: the storage key, dataset_id and sensitivity are the manifest's, as before D2", ok, str(a1))
DRIVE_WORDS = ("Invented", "Taxes", "Filing", "invoice")
check("C5.1: no drive name reaches the storage key or the dataset_id",
      not any(w in a1[0] or w in a1[1] for w in DRIVE_WORDS), str(a1))
# control: a promoter that let a drive name into the key
real_raw_key = P._raw_key
d_leak = stage("up-leak")
waiting_row("up-leak", "leak.txt", taxes, "operator", y2026)
P._raw_key = lambda m, now, sha: real_raw_key(m, now, sha) + "-Invented"
try:
    run()
finally:
    P._raw_key = real_raw_key
a_leak = asset(d_leak)
check("control: a promoter that puts a drive name in the key turns that check red",
      a_leak is not None and any(w in a_leak[0] for w in DRIVE_WORDS), str(a_leak))
# control: with the drive skipped, the row stays waiting
d3 = stage("up-control-nodrive")
i3 = waiting_row("up-control-nodrive", "invoice-c.txt", taxes, "operator", y2026)
run(drive=drive_records.NoDriveRecords())
check("control: with the drive step skipped, the waiting row is never filed (the filing check turns red)",
      row(i3)["bucket_kind"] == "landing", str(row(i3)))
OWNER.execute("DELETE FROM drive.items WHERE id = %s", (i3,))

# ===========================================================================
print("an invalid destination is not promoted: failed, with its reason, still staged:")
clear_landing()
bad = {}
gone = new_folder(taxes, "operator", "to be trashed")
bad["up-bad-folder-trashed"] = (stage("up-bad-folder-trashed"),
                                waiting_row("up-bad-folder-trashed", "t.txt", taxes, "operator", gone),
                                "destination_in_trash")
EX.execute("UPDATE drive.items SET trashed_at = now() WHERE id = %s", (gone,))
empty = new_bucket("Invented Empty")
bad["up-bad-bucket-trashed"] = (stage("up-bad-bucket-trashed"),
                                waiting_row("up-bad-bucket-trashed", "e.txt", empty, "operator"),
                                "destination_in_trash")
EX.execute("UPDATE drive.buckets SET trashed_at = now() WHERE id = %s", (empty,))
bad["up-bad-name"] = (stage("up-bad-name"), waiting_row("up-bad-name", "INVOICE-A.txt", taxes, "operator", y2026),
                      "name_taken")
other = new_bucket("Invented Elsewhere")
moving = new_folder(taxes, "operator", "moving")
bad["up-bad-moved"] = (stage("up-bad-moved"), waiting_row("up-bad-moved", "m.txt", taxes, "operator", moving),
                       "destination_missing")
EX.execute("UPDATE drive.items SET bucket_id = %s WHERE id = %s", (other, moving))
summary = run()
for upload_id, (digest, item, want) in bad.items():
    check(f"{want} ({upload_id}): not promoted, failed with that reason, still staged, nothing catalogued",
          reason(summary, upload_id) == want and staged(upload_id) == 2 and asset(digest) is None
          and row(item)["bucket_kind"] == "landing",
          f"reason={reason(summary, upload_id)} staged={staged(upload_id)} asset={asset(digest)}")
check("and nothing was written to raw", summary["written_normal"] == 0, str(summary["written_normal"]))
with swapped("upload_state", STATE_ALWAYS_WAITING):
    summary = run()
reasons = {u: reason(summary, u) for u in bad}
check("control: without upload_state's checks, none of the four gets its own reason",
      all(reasons[u] != bad[u][2] for u in bad), str(reasons))
check("control: the rows still never leave Landing (D1's limits are the backstop, C3.2)",
      all(row(bad[u][1])["bucket_kind"] == "landing" for u in bad), str({u: row(bad[u][1]) for u in bad}))
for u in bad:
    OWNER.execute("DELETE FROM drive.items WHERE id = %s", (bad[u][1],))
clear_landing()

# ===========================================================================
print("no record: an upload made before the drive goes to Raw's root, by the placer:")
d_none = stage("up-no-record", filename="pre-drive-note.txt")
d_hostile = stage("up-no-record-hostile", filename="‮evil\u0007.txt")
summary = run(place=False)
check("control: with the placer off, the promoted upload has no place (the next check would be red)",
      val(OWNER, "SELECT count(*) FROM drive.items WHERE sha256 = %s", (d_none,)) == 0)
summary = run(place=True)
placed = one(OWNER, "SELECT bucket_kind, parent_id, name FROM drive.items WHERE sha256 = %s", (d_none,))
check("filed at Raw's root, under its file name, after the loop", placed == ("raw", None, "pre-drive-note.txt"),
      str(placed))
check("a file name the drive refuses is replaced by the digest's first 12 hex characters",
      val(OWNER, "SELECT name FROM drive.items WHERE sha256 = %s", (d_hostile,)) == d_hostile[:12])
ok, a_h = key_is_the_manifests(d_hostile)
check("C5.1: the hostile name changed nothing stored: key, dataset_id, sensitivity", ok, str(a_h))
check("the placement is in the ledger as placed",
      val(OWNER, "SELECT how FROM drive.placed_files WHERE sha256 = %s", (d_none,)) == "placed")
clear_landing()

# ===========================================================================
print("Trash and promotion cannot cross (C5.3):")
d_a = stage("up-trash-first")
i_a = waiting_row("up-trash-first", "a.txt", taxes, "operator", y2026)
EX.execute("UPDATE drive.items SET trashed_at = now() WHERE id = %s", (i_a,))
summary = run()
check("(a) a waiting upload already in Trash is not promoted: counted in Trash, not failed, still staged",
      summary["in_trash"] == 1 and not summary["failed"] and staged("up-trash-first") == 2
      and row(i_a)["bucket_kind"] == "landing" and asset(d_a) is None, str(summary["failed"]))
OWNER.execute("DELETE FROM drive.items WHERE id = %s", (i_a,))
clear_landing()


def race(dest_bucket, dest_kind, dest_parent, upload_id, *, commit_early=False):
    """The promoter pauses between take_upload and file_upload, then again
    during the copy. In the first pause the explorer tries its Trash write;
    in the second a second session tries SELECT ... FOR UPDATE NOWAIT.
    Only this upload's own steps pause; the stage holds no other upload."""
    clear_landing()
    digest = stage(upload_id)
    item = waiting_row(upload_id, f"{upload_id}.txt", dest_bucket, dest_kind, dest_parent)
    version = row(item)["version"]
    seen = {}
    real_file = drive_records.DriveRecords.file
    real_copy = P.promote_normal

    def paused_file(self, uid, sha):
        if uid != upload_id:
            return real_file(self, uid, sha)
        seen["mine"] = True
        try:
            con = pg(DRIVE_DSN, "test-race-explorer")
            con.execute("SET lock_timeout = '2s'")
            n = con.execute("UPDATE drive.items SET trashed_at = now() WHERE id = %s AND version = %s",
                            (item, version)).rowcount
            seen["gap"] = "went through" if n == 1 else f"{n} rows"
        except Exception as exc:  # noqa: BLE001
            seen["gap"] = "lock timeout" if "lock timeout" in str(exc) else type(exc).__name__
        result = real_file(self, uid, sha)
        if commit_early:
            self.commit()
        return result

    def paused_copy(*a, **k):
        if not seen.pop("mine", False):
            return real_copy(*a, **k)
        try:
            con = pg(OWNER_DSN, "test-race-nowait")
            con.execute("SELECT 1 FROM drive.items WHERE id = %s FOR UPDATE NOWAIT", (item,))
            seen["copy"] = "took the row"
        except Exception as exc:  # noqa: BLE001
            seen["copy"] = "refused" if "could not obtain lock" in str(exc) else type(exc).__name__
        return real_copy(*a, **k)

    drive_records.DriveRecords.file = paused_file
    P.promote_normal = paused_copy
    try:
        summary = run()
    finally:
        drive_records.DriveRecords.file = real_file
        P.promote_normal = real_copy
    return digest, item, version, seen, summary


_, i_b, v_b, seen, summary = race(taxes, "operator", y2026, "up-race-op")
check("(b) in the gap between take and file, the explorer's Trash write waits (its 2 s lock timeout)",
      seen.get("gap") == "lock timeout", str(seen))
check("    during the copy, a second session's SELECT ... FOR UPDATE NOWAIT is refused",
      seen.get("copy") == "refused", str(seen))
check("    and the upload is promoted and filed, not in Trash",
      row(i_b)["bucket_kind"] == "operator" and not row(i_b)["trashed"], str(row(i_b)))
n = EX.execute("UPDATE drive.items SET trashed_at = now() WHERE id = %s AND version = %s", (i_b, v_b)).rowcount
check("    after the commit, the same write by id and the version it read changes nothing",
      n == 0 and not row(i_b)["trashed"], f"{n} rows, {row(i_b)}")
EX.execute("UPDATE drive.items SET trashed_at = now() WHERE id = %s", (i_b,))
check("    a write by id alone marks the filed item: in Trash in its bucket, not back in view",
      row(i_b)["trashed"] and row(i_b)["bucket_kind"] == "operator", str(row(i_b)))
_, i_r, _, seen, summary = race(RAW_ID, "raw", None, "up-race-raw")
try:
    EX.execute("UPDATE drive.items SET trashed_at = now() WHERE id = %s", (i_r,))
    raw_refused = False
except Exception as exc:  # noqa: BLE001
    raw_refused = "raw_item_never_trashed" in str(exc)
check("    on a Raw destination that write is refused (raw_item_never_trashed): nothing in Raw is deleted",
      raw_refused and row(i_r)["bucket_kind"] == "raw" and not row(i_r)["trashed"], str(row(i_r)))

with swapped("take_upload", NO_ROW_LOCK, NO_SHARE_LOCKS):
    _, i_c1, _, seen, summary = race(taxes, "operator", y2026, "up-race-ctl1")
check("control: without FOR UPDATE, the explorer's Trash write goes through in the gap",
      seen.get("gap") == "went through", str(seen))
check("    and file_upload's own check then refuses it: counted in Trash, still staged",
      summary["in_trash"] == 1 and staged("up-race-ctl1") == 2 and row(i_c1)["bucket_kind"] == "landing",
      str(summary["failed"]))
with swapped("take_upload", NO_ROW_LOCK, NO_SHARE_LOCKS), swapped("upload_state", STATE_ALWAYS_WAITING):
    d_c2, i_c2, _, seen, summary = race(taxes, "operator", y2026, "up-race-ctl2")
    _, i_c3, _, seen3, summary3 = race(RAW_ID, "raw", None, "up-race-ctl3")
check("control: without FOR UPDATE and the re-check, a trashed upload is filed into the operator bucket",
      seen.get("gap") == "went through" and row(i_c2)["bucket_kind"] == "operator" and row(i_c2)["trashed"]
      and asset(d_c2) is not None, f"{seen} {row(i_c2)}")
check("    and on Raw the filing is refused by raw_item_never_trashed",
      seen3.get("gap") == "went through" and row(i_c3)["bucket_kind"] == "landing"
      and reason(summary3, "up-race-ctl3") is not None, f"{seen3} {summary3['failed']}")
_, i_c4, _, seen, summary = race(taxes, "operator", y2026, "up-race-ctl4", commit_early=True)
check("control: a run that commits before the copy lets the second session's NOWAIT through",
      seen.get("copy") == "took the row", str(seen))
clear_landing()

# ===========================================================================
print("a stop between the catalog row and the drive's commit is finished by the next run:")
d_x = stage("up-crash")
i_x = waiting_row("up-crash", "crash.txt", taxes, "operator", y2026)
real_commit = drive_records.DriveRecords.commit
calls = []


def commit_fails_once(self):
    if not calls:
        calls.append(1)
        self.rollback()
        raise RuntimeError("stopped here")
    return real_commit(self)


drive_records.DriveRecords.commit = commit_fails_once
try:
    run()
finally:
    drive_records.DriveRecords.commit = real_commit
check("the first run leaves the catalog row, the row waiting, and the stage in place",
      asset(d_x) is not None and row(i_x)["bucket_kind"] == "landing" and staged("up-crash") == 2, str(row(i_x)))
summary = run(place=True)
check("the next run, the whole entry point with the placer, files it once and cleans the stage",
      row(i_x)["bucket_kind"] == "operator" and staged("up-crash") == 0 and summary["skipped"] == 1, str(summary))
check("    catalogued once, and given no second place in Raw",
      n_assets(d_x) == 1 and val(OWNER, "SELECT count(*) FROM drive.items WHERE sha256 = %s", (d_x,)) == 1)
d_y = stage("up-crash-ctl")
i_y = waiting_row("up-crash-ctl", "crash-ctl.txt", taxes, "operator", y2026)
calls.clear()
drive_records.DriveRecords.commit = commit_fails_once
try:
    run()
finally:
    drive_records.DriveRecords.commit = real_commit
real_FILE = P.FILE
P.FILE = frozenset()
try:
    run()
finally:
    P.FILE = real_FILE
check("control: without the duplicate path's filing, the row stays in Landing for good",
      row(i_y)["bucket_kind"] == "landing" and staged("up-crash-ctl") == 0, str(row(i_y)))
OWNER.execute("DELETE FROM drive.items WHERE id = %s", (i_y,))
clear_landing()

# ===========================================================================
print("every failure after file_upload rolls the filing back (security c97280):")


def untouched(item, digest):
    """Back in Landing as it was: no event and no ledger row for it."""
    r = row(item)
    events = val(OWNER, "SELECT count(*) FROM drive.events WHERE item_ids = ARRAY[%s::bigint]", (item,))
    ledger = val(OWNER, "SELECT count(*) FROM drive.placed_files WHERE sha256 = %s", (digest,))
    return (r["bucket_kind"] == "landing" and r["sha256"] is None and r["dest"] is not None
            and events == 0 and ledger == 0), f"{r} events={events} ledger={ledger}"


def after_file(action):
    """drive.file, then `action(upload_id)`: the failure lands after the filing."""
    real = drive_records.DriveRecords.file

    def wrapped(self, uid, sha):
        out = real(self, uid, sha)
        action(uid)
        return out
    return real, wrapped


def overwrite(uid):
    s3.put_object(Bucket=LANDING, Key=P._object_key(uid), Body=b"SYNTHETIC other bytes\n")


def remove(uid):
    s3.delete_object(Bucket=LANDING, Key=P._object_key(uid))


class Refuse(Exception):
    pass


def failing_row(*a, **k):
    raise Refuse("the catalog row was refused")


injections = {
    "the copy fails (the staged object is gone)": ("up-rb-copy", remove, None),
    "the raw copy's digest does not match": ("up-rb-digest", overwrite, None),
    "the catalog row fails": ("up-rb-row", None, failing_row),
}


def inject(upload_id, action, add_asset, *, rollback_removed=False):
    clear_landing()
    digest = stage(upload_id)
    item = waiting_row(upload_id, f"{upload_id}.txt", taxes, "operator", y2026)
    good_id = f"up-rb-zz-good-{SEQ[0]}"  # after it in the listing: a later upload's commit
    stage(good_id)
    good_item = waiting_row(good_id, f"{good_id}.txt", taxes, "operator", y2026)
    real_file, wrapped = after_file(action or (lambda uid: None))
    real_add, real_rollback = store.add_asset, drive_records.DriveRecords.rollback

    def file_only_for(self, uid, sha):
        return (wrapped if uid == upload_id else real_file)(self, uid, sha)

    def add_only_for(row_):
        if add_asset is not None and digest in row_:
            return add_asset(row_)
        return real_add(row_)
    drive_records.DriveRecords.file = file_only_for
    store.add_asset = add_only_for
    if rollback_removed:
        drive_records.DriveRecords.rollback = lambda self: None
    try:
        summary = run()
    finally:
        drive_records.DriveRecords.file = real_file
        store.add_asset = real_add
        drive_records.DriveRecords.rollback = real_rollback
    return digest, item, good_item, summary


for label, (upload_id, action, add_asset) in injections.items():
    digest, item, good_item, summary = inject(upload_id, action, add_asset)
    ok, detail = untouched(item, digest)
    check(f"{label}: counted failed; the row is back in Landing, with no event and no ledger row",
          reason(summary, upload_id) is not None and ok, f"{summary['failed']} {detail}")
    check("    and the next upload's commit carries none of it: that one alone is filed",
          row(good_item)["bucket_kind"] == "operator" and row(item)["bucket_kind"] == "landing")
    in_raw = [o for o in s3.list_objects_v2(Bucket=RAW).get("Contents") or [] if o["Key"].endswith(digest)]
    if add_asset is None:
        check("    nothing of it is catalogued, and nothing of it is left in raw", asset(digest) is None and not in_raw)
    else:
        # As before D2: the verified copy stays in raw, under the key the
        # next run writes again, and no catalog row points at it.
        check("    nothing of it is catalogued; its verified copy stays in raw, as before D2",
              asset(digest) is None and len(in_raw) == 1, str(in_raw))
    OWNER.execute("DELETE FROM drive.items WHERE id = %s", (item,))
digest, item, good_item, summary = inject("up-rb-ctl", remove, None, rollback_removed=True)
r = row(item)
check("control: with the rollback removed, the next upload's commit files the failed one: a filed row, no bytes",
      r["bucket_kind"] == "operator" and r["sha256"] == digest and asset(digest) is None,
      f"{r} {summary['failed']}")
OWNER.execute("DELETE FROM drive.items WHERE id = %s", (item,))
OWNER.execute("DELETE FROM drive.placed_files WHERE sha256 = %s", (digest,))
clear_landing()

# ===========================================================================
print("the same file again, to Raw, where it already has its place:")
same = b"SYNTHETIC the same bytes twice\n"
d_s = stage("up-same-1", data=same)
waiting_row("up-same-1", "same-1.txt", RAW_ID, "raw")
run()
stage("up-same-2", data=same)
i_s2 = waiting_row("up-same-2", "same-2.txt", RAW_ID, "raw")
summary = run()
check("the second upload's waiting row is dropped, and the file keeps its one Raw place",
      row(i_s2) is None and staged("up-same-2") == 0
      and val(OWNER, "SELECT count(*) FROM drive.items WHERE bucket_kind = 'raw' AND sha256 = %s", (d_s,)) == 1)
clear_landing()

# ===========================================================================
print("the placer:")


def catalogue(digest, path, at):
    store.add_asset(catalog.asset_row(
        sha256=digest, object_key=f"synthetic-fixtures/2999/01/01/{digest}", source_path=path,
        mime="text/plain", size_bytes=1, kind="document", sensitivity=catalog.SENSITIVITY_NORMAL,
        sensitivity_source="declared", wrapped_dek=None, ingested_at=at, ingest_run_id="RUN-PLACER",
        dataset_id="synthetic:placer", kek_version=None))


def h(s):
    return hashlib.sha256(s.encode()).hexdigest()


def place_now(staged_digests=frozenset(), **kw):
    drive = drive_records.DriveRecords.connect(OWNER_DSN)
    try:
        return drive_place.place(store, drive, set(staged_digests), **kw)
    finally:
        drive.close()


def where(digest):
    """The item's path in Raw, as names from the root."""
    r = one(OWNER, "SELECT id, name, parent_id FROM drive.items WHERE sha256 = %s AND bucket_kind = 'raw'", (digest,))
    if r is None:
        return None
    names, parent = [r[1]], r[2]
    while parent is not None:
        n, parent = one(OWNER, "SELECT name, parent_id FROM drive.items WHERE id = %s", (parent,))
        names.insert(0, n)
    return "/".join(names)


p_deep, p_first, p_second, p_derived = h("deep"), h("first"), h("second"), h("derived")
p_badseg, p_blocker, p_blocked = h("badseg"), h("blocker"), h("blocked")
catalogue(p_deep, "/invented/2026/deep.txt", "2026-01-01 00:00:00")
catalogue(p_second, "/invented/2026/same.txt", "2026-01-03 00:00:00")
catalogue(p_first, "/invented/2026/same.txt", "2026-01-02 00:00:00")
catalogue(p_derived, "/invented/.derived/x.txt", "2026-01-04 00:00:00")
catalogue(p_badseg, "/invented/bad‮seg/y.txt", "2026-01-05 00:00:00")
catalogue(p_blocker, "/blocker", "2026-01-06 00:00:00")
catalogue(p_blocked, "/blocker/z.txt", "2026-01-07 00:00:00")
result = place_now()
check("a file is placed at its catalogued path, its folders made", where(p_deep) == "invented/2026/deep.txt",
      str(where(p_deep)))
check("a clash takes ' (2)', in ingested_at order", (where(p_first), where(p_second)) ==
      ("invented/2026/same.txt", "invented/2026/same (2).txt"), f"{where(p_first)} {where(p_second)}")
check("a derived path is skipped", where(p_derived) is None, str(where(p_derived)))
check("a segment the drive refuses puts the file at Raw's root, named by 12 hex",
      where(p_badseg) == p_badseg[:12], str(where(p_badseg)))
check("a folder name held by a file puts the file at Raw's root, and makes no empty folder",
      where(p_blocked) == p_blocked[:12]
      and val(OWNER, "SELECT count(*) FROM drive.items WHERE kind = 'folder' AND name = 'blocker'") == 0,
      str(where(p_blocked)))
check("a second run places nothing more", place_now()["placed"] == 0)
# staged digests are left to promotion (c97266 Q1)
p_staged = h("staged")
catalogue(p_staged, "/invented/staged.txt", "2026-01-08 00:00:00")
place_now(staged_digests={p_staged})
check("a digest a staged manifest still claims is not placed", where(p_staged) is None)
place_now()
check("control: without the staged skip, it is placed (pre-empting promotion's filing)",
      where(p_staged) == "invented/staged.txt", str(where(p_staged)))
# the ledger keeps a removed file out (C5.3)
d_rm = stage("up-removed")
i_rm = waiting_row("up-removed", "removed.txt", taxes, "operator", y2026)
run()
OWNER.execute("DELETE FROM drive.items WHERE id = %s", (i_rm,))  # as D3 removes it
place_now()
check("a file filed then removed (as D3 removes it) is not placed again: the ledger holds it",
      val(OWNER, "SELECT count(*) FROM drive.items WHERE sha256 = %s", (d_rm,)) == 0)
OWNER.execute("DELETE FROM drive.placed_files WHERE sha256 = %s", (d_rm,))
place_now()
check("control: without its ledger row, the removed file is placed back in view",
      val(OWNER, "SELECT count(*) FROM drive.items WHERE sha256 = %s", (d_rm,)) == 1)

# ===========================================================================
print("the keyed run, as lake_promoter, files through the two functions:")
clear_landing()
kek = os.urandom(32)
d_k = stage("up-keyed", sensitivity="high", cat="medical")
i_k = waiting_row("up-keyed", "keyed.txt", taxes, "operator", y2026)
pro_s3 = s3_as(ENV["LAKE_S3_PROMOTER_ACCESS_KEY"], ENV["LAKE_S3_PROMOTER_SECRET_KEY"])
pro_con = lake_ingest._connect_lake(BUCKETS["staging"], ENV["LAKE_S3_ENDPOINT"], ENV["LAKE_S3_REGION"], PROMOTER_DSN)
pro_drive = drive_records.DriveRecords.connect(PROMOTER_DSN)
try:
    summary = P.promote_keyed(s3=pro_s3, landing_bucket=LANDING, bucket=RAW,
                              store=lake_ingest.DuckDBCatalogStore(pro_con), kek=kek,
                              expected_fingerprint=P.fingerprint(kek), catalog_lock=contextlib.nullcontext(),
                              drive=pro_drive, now=NOW, spool_dir="/tmp")
finally:
    pro_drive.close()
check("the high upload is promoted and filed in its folder by lake_promoter",
      summary["written_high"] == 1 and row(i_k)["bucket_kind"] == "operator" and row(i_k)["sha256"] == d_k
      and staged("up-keyed") == 0, f"{summary['failed']} {row(i_k)}")
d_k3 = stage("up-keyed-deferred", sensitivity="high", cat="medical")
i_k3 = waiting_row("up-keyed-deferred", "keyed3.txt", taxes, "operator", y2026)
with swapped("file_upload", ("  SET CONSTRAINTS drive.items_parent_in_bucket IMMEDIATE;\n", "")):
    pro_drive = drive_records.DriveRecords.connect(PROMOTER_DSN)
    try:
        summary = P.promote_keyed(s3=pro_s3, landing_bucket=LANDING, bucket=RAW,
                                  store=lake_ingest.DuckDBCatalogStore(pro_con), kek=kek,
                                  expected_fingerprint=P.fingerprint(kek), catalog_lock=contextlib.nullcontext(),
                                  drive=pro_drive, now=NOW, spool_dir="/tmp")
    finally:
        pro_drive.close()
check("control: with the parent check left deferred, lake_promoter's commit is refused and the row stays waiting",
      any("permission denied" in f.get("error", "") for f in summary["failed"])
      and row(i_k3)["bucket_kind"] == "landing", f"{summary['failed']} {row(i_k3)}")
OWNER.execute("DELETE FROM drive.items WHERE id = %s", (i_k3,))
clear_landing()
pro_drive = drive_records.DriveRecords.connect(PROMOTER_DSN)
state = pro_drive.take("up-keyed", d_k)
pro_drive.rollback()
check("take_upload on an upload no longer in Landing returns `filed`, with no id and no lock",
      state == ("filed", None), str(state))
try:
    pro_drive.file("up-keyed", d_k)
    file_reason = None
except drive_records.DriveRefused as exc:
    file_reason = exc.reason
check("file_upload on it is refused: not_waiting", file_reason == "not_waiting", str(file_reason))
with swapped("take_upload", ("   WHERE i.upload_id = p_upload_id AND i.bucket_kind = 'landing'\n   FOR UPDATE;",
                             "   WHERE i.upload_id = p_upload_id\n   FOR UPDATE;")):
    state = pro_drive.take("up-keyed", d_k)
    pro_drive.rollback()
check("control: a take_upload without the Landing predicate locks the filed item and returns its id",
      state[1] == i_k, str(state))
pro_drive.close()
# no grant, no filing: the keyed run fails closed
OWNER.execute("REVOKE EXECUTE ON FUNCTION drive.take_upload(text, text) FROM lake_promoter")
d_k2 = stage("up-keyed-noexec", sensitivity="high", cat="medical")
waiting_row("up-keyed-noexec", "keyed2.txt", taxes, "operator", y2026)
pro_drive = drive_records.DriveRecords.connect(PROMOTER_DSN)
try:
    summary = P.promote_keyed(s3=pro_s3, landing_bucket=LANDING, bucket=RAW,
                              store=lake_ingest.DuckDBCatalogStore(pro_con), kek=kek,
                              expected_fingerprint=P.fingerprint(kek), catalog_lock=contextlib.nullcontext(),
                              drive=pro_drive, now=NOW, spool_dir="/tmp")
finally:
    pro_drive.close()
    OWNER.execute("GRANT EXECUTE ON FUNCTION drive.take_upload(text, text) TO lake_promoter")
check("without EXECUTE, the keyed run promotes nothing: drive_unreadable, still staged, nothing catalogued",
      reason(summary, "up-keyed-noexec") == "drive_unreadable" and staged("up-keyed-noexec") == 2
      and asset(d_k2) is None, str(summary["failed"]))
# control (c97534 F4): a take that reads the missing grant as "no record"
# promotes the upload, as if it had no drive place to keep
OWNER.execute("REVOKE EXECUTE ON FUNCTION drive.take_upload(text, text) FROM lake_promoter")
_real_take = drive_records.DriveRecords.take


def _take_none_on_error(self, upload_id, sha256):
    try:
        return _real_take(self, upload_id, sha256)
    except drive_records.DriveRefused:
        return ("none", None)


drive_records.DriveRecords.take = _take_none_on_error
pro_drive = drive_records.DriveRecords.connect(PROMOTER_DSN)
try:
    summary = P.promote_keyed(s3=pro_s3, landing_bucket=LANDING, bucket=RAW,
                              store=lake_ingest.DuckDBCatalogStore(pro_con), kek=kek,
                              expected_fingerprint=P.fingerprint(kek), catalog_lock=contextlib.nullcontext(),
                              drive=pro_drive, now=NOW, spool_dir="/tmp")
finally:
    drive_records.DriveRecords.take = _real_take
    pro_drive.close()
    OWNER.execute("GRANT EXECUTE ON FUNCTION drive.take_upload(text, text) TO lake_promoter")
check("control: a take that reads no EXECUTE as no record promotes the upload past its waiting row",
      asset(d_k2) is not None and staged("up-keyed-noexec") == 0, str(summary))
clear_landing()

# ===========================================================================
print("an upload claiming a catalogued digest with other bytes is read, never filed (security R1, c99803):")


def stage_claiming(upload_id, claimed, *, sensitivity, cat):
    """Bytes of their own under a manifest that claims another file's digest."""
    data = f"SYNTHETIC other bytes {upload_id}\n".encode()
    s3.put_object(Bucket=LANDING, Key=P._object_key(upload_id), Body=data)
    s3.put_object(Bucket=LANDING, Key=P._manifest_key(upload_id), Body=json.dumps({
        "claimed_sha256": claimed, "bucket": cat, "sensitivity": sensitivity,
        "source_filename": "invented-claim.txt", "mime": "text/plain", "size_bytes": len(data),
        "upload_time": "2026-12-26T00:00:00Z",
    }).encode())


def keyed_run():
    drv = drive_records.DriveRecords.connect(PROMOTER_DSN)
    try:
        return P.promote_keyed(s3=pro_s3, landing_bucket=LANDING, bucket=RAW,
                               store=lake_ingest.DuckDBCatalogStore(pro_con), kek=kek,
                               expected_fingerprint=P.fingerprint(kek), catalog_lock=contextlib.nullcontext(),
                               drive=drv, now=NOW, spool_dir="/tmp")
    finally:
        drv.close()


def manual_run():
    drv = drive_records.DriveRecords.connect(OWNER_DSN)
    try:
        return P.promote(s3=s3, landing_bucket=LANDING, bucket=RAW, store=store, now=NOW, drive=drv,
                         kek=kek, spool_dir="/tmp")
    finally:
        drv.close()


def claim_refused(summary, item, upload_id, claimed):
    r = row(item)
    return (r["bucket_kind"] == "landing" and r["sha256"] is None and staged(upload_id) == 2
            and reason(summary, upload_id) == "ValueError" and n_assets(claimed) == 1)


clear_landing()
CLAIMED = d_k  # catalogued above by the keyed run, and filed in its folder
for mode, runner, sens, cat in (("keyed (high_only)", keyed_run, "high", "medical"),
                                ("manual verb", manual_run, "normal", "docs")):
    uid = f"up-claim-{mode.split()[0]}"
    stage_claiming(uid, CLAIMED, sensitivity=sens, cat=cat)
    item = waiting_row(uid, f"claim-{mode.split()[0]}.txt", taxes, "operator", y2026)
    summary = runner()
    check(f"{mode}: not filed, still in Landing, still staged, counted failed",
          claim_refused(summary, item, uid, CLAIMED), f"{summary['failed']} {row(item)} staged={staged(uid)}")
    OWNER.execute("DELETE FROM drive.items WHERE id = %s", (item,))
    clear_landing()

# control: with the duplicate path's read removed (every claim taken as read),
# the keyed run files the row under the claimed digest and deletes the bytes.
uid = "up-claim-ctl"
stage_claiming(uid, CLAIMED, sensitivity="high", cat="medical")
item = waiting_row(uid, "claim-ctl.txt", taxes, "operator", y2026)
_real_verify = P.verify_staged_object
P.verify_staged_object = lambda s3_, bucket_, upload_id, claimed: (True, 0)
try:
    summary = keyed_run()
finally:
    P.verify_staged_object = _real_verify
check("control: with the read removed, the keyed run files it under the claimed digest and deletes the bytes",
      row(item)["bucket_kind"] == "operator" and row(item)["sha256"] == CLAIMED and staged(uid) == 0,
      f"{summary['failed']} {row(item)} staged={staged(uid)}")
OWNER.execute("DELETE FROM drive.items WHERE id = %s", (item,))
clear_landing()

# ===========================================================================
print("a dry run says it checked no destination:")
stage("up-dry")
out = io.StringIO()
with contextlib.redirect_stdout(out):
    P.main(["--dry-run"])
check("the dry run's report says no destination was checked", "no destination was checked" in out.getvalue(),
      out.getvalue()[-300:])
out = io.StringIO()
with contextlib.redirect_stdout(out):
    P._report(real_summary)
check("control: a real run's report does not say it", "no destination was checked" not in out.getvalue())
clear_landing()

print()
print(f"promotion and the drive: {'all checks passed' if not fails else f'{fails} check(s) failed'}")
sys.exit(1 if fails else 0)
