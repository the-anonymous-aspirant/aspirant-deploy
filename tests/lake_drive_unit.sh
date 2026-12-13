#!/usr/bin/env bash
#
# Test surface for the explorer drive's records and role (system_3 #14178, D1
# of #14089; security c89672 on #14088, report 1380: C1.1, C1.2, C1.5, C3.2
# and C6.3): scripts/lake/drive.sql and lake-skeleton.sh's bootstrap_drive, as
# `up` runs them, and the probes `verify` runs (scripts/lake_drive_grants.py).
#
#   1. static checks, on the host, no docker: the role's grants, the place of
#      bootstrap_drive in `up`, the env template, `explorer-env`'s map, and
#      which compose services are handed the drive DSN.
#
#   2. against a REAL Postgres, throwaway, on a network of this script's own:
#        - bootstrap_catalog_role and bootstrap_drive, each run twice;
#        - every limit Decision 2 sets, attempted as explorer_drive in direct
#          SQL (C3.7), together with the writes each one must still allow;
#        - for every refusal, a negative control: the same attempt with that
#          one guard switched off, in the same rolled-back transaction, must
#          go through. So each check proves its own guard does the refusing;
#        - verify's probes, logged in with the real DSNs of explorer_drive and
#          explorer_ro, over the lake image's duckdb, as verify runs them.
#
# Every bucket, folder and file name is invented. Passwords are per-run and
# removed with the run. Nothing here reaches the real lake.
#
# Usage: ./tests/lake_drive_unit.sh
#   Requires docker for suite 2, the catalog image docker-compose.lake-skeleton.yml
#   pins (or postgres:16-alpine), and aspirant-lake-duckdb:local.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
REPO="$PWD"
SKEL=scripts/lake-skeleton.sh
COMPOSE=docker-compose.lake-skeleton.yml
SQLFILE=scripts/lake/drive.sql
fails=0
pass() { echo "  [PASS] $1"; }
fail() { echo "  [FAIL] $1${2:+ — $2}"; fails=$((fails + 1)); }

echo "static: the role, its place in 'up', and who is handed its DSN:"
fn="$(sed -n '/^bootstrap_drive() {/,/^}/p' "$SKEL")"
grants="$(printf '%s\n' "$fn" | grep -E '^GRANT ' | sort | tr '\n' '|')"
want='GRANT CONNECT ON DATABASE lake_catalog_skeleton TO $CATALOG_DRIVE_ROLE;|GRANT INSERT ON drive.events TO $CATALOG_DRIVE_ROLE;|GRANT SELECT, INSERT, UPDATE ON drive.buckets, drive.items TO $CATALOG_DRIVE_ROLE;|GRANT USAGE ON SCHEMA drive TO $CATALOG_DRIVE_ROLE;|'
if [ "$grants" = "$want" ]; then pass "grants: CONNECT, USAGE on drive, read-write on its records, append on events"; else fail "unexpected grants" "$grants"; fi
revokes="$(printf '%s\n' "$fn" | grep -cE '^REVOKE ALL ON (SCHEMA public|ALL TABLES IN SCHEMA public|SCHEMA drive|ALL TABLES IN SCHEMA drive) FROM \$CATALOG_DRIVE_ROLE;$' || true)"
if [ "$revokes" = 4 ]; then pass "every run revokes all on public and on drive before granting"; else fail "the bootstrap does not revoke before it grants" "$revokes of 4"; fi
# drive.fold is generated; a hand edit, or a Python whose Unicode folds
# differently, shows here (the version line itself may differ).
if diff <(sed -n '/^-- BEGIN generated/,/^-- END generated/p' "$SQLFILE" | tail -n +2) \
        <(python3 scripts/lake/drive_fold.py | tail -n +2) >/dev/null; then
  pass "drive.sql's fold is what scripts/lake/drive_fold.py generates"
else
  fail "drive.sql's fold differs from scripts/lake/drive_fold.py's output; regenerate it"
fi
if grep -qiE '^[^-]*\bGRANT\b' "$SQLFILE"; then fail "drive.sql grants something; the grants belong to bootstrap_drive"; else pass "drive.sql grants nothing"; fi
if grep -q 'REVOKE ALL ON SCHEMA drive FROM PUBLIC;' "$SQLFILE"; then pass "drive.sql revokes the schema from PUBLIC"; else fail "drive.sql leaves the schema to PUBLIC"; fi
up_body="$(sed -n '/^  up)$/,/^    ;;$/p' "$SKEL")"
if printf '%s\n' "$up_body" | grep -q '^    bootstrap_drive$'; then pass "'up' runs bootstrap_drive"; else fail "'up' does not run bootstrap_drive"; fi
if grep -q '^LAKE_CATALOG_DRIVE_PASSWORD=pending$' "$SKEL" && grep -q '^LAKE_CATALOG_DRIVE_DSN=pending$' "$SKEL"; then
  pass "the env template carries the role's two lines"
else
  fail "the env template lacks the role's lines"
fi
if grep -q '^  "LAKE_DRIVE_DSN=LAKE_CATALOG_DRIVE_DSN"$' "$SKEL"; then pass "explorer-env check and sync carry the drive DSN"; else fail "explorer-env does not carry the drive DSN"; fi
if grep -q '^  rotate-explorer-drive)$' "$SKEL"; then pass "rotate-explorer-drive exists"; else fail "no rotate-explorer-drive verb"; fi
holders="$(python3 - <<'PY'
import re
out = []
for path in ("docker-compose.yml", "docker-compose.dev.yml", "docker-compose.lake-skeleton.yml"):
    svc = None
    for line in open(path):
        m = re.match(r"^  ([a-z0-9-]+):\s*$", line)
        if m:
            svc = m.group(1)
        if re.search(r"^\s+(LAKE_DRIVE_DSN|LAKE_CATALOG_DRIVE_DSN):\s*\$\{", line):
            out.append(f"{path}:{svc}")
print("|".join(sorted(set(out))))
PY
)"
want_holders='docker-compose.dev.yml:explorer-api|docker-compose.lake-skeleton.yml:duckdb|docker-compose.yml:explorer-api'
if [ "$holders" = "$want_holders" ]; then pass "only explorer-api and verify's duckdb are handed the drive DSN"; else fail "the drive DSN reaches other services" "$holders"; fi
if grep -q '^      LAKE_DRIVE_DSN: ""$' docker-compose.yml; then pass "the server's env_file copy of the drive DSN is masked"; else fail "the server would inherit the drive DSN from .env"; fi

echo
echo "suite 2: the records and the role against a real Postgres:"
if ! command -v docker >/dev/null 2>&1; then
  echo "[FAIL] docker not available; the drive's limits need a real Postgres" >&2
  exit 1
fi
CATALOG_IMAGE="$(sed -n 's/^    image: \(.*lake-catalog-postgres:.*\)$/\1/p' "$COMPOSE" | head -n 1)"
# The pinned image is a ghcr mirror CI's token cannot pull; its upstream is a
# stock postgres:16-alpine.
if ! docker image inspect "$CATALOG_IMAGE" >/dev/null 2>&1 && ! docker pull -q "$CATALOG_IMAGE" >/dev/null 2>&1; then
  echo "  (cannot pull ${CATALOG_IMAGE%%@*}; using postgres:16-alpine)"
  CATALOG_IMAGE=postgres:16-alpine
fi
LAKE_IMAGE="${LAKE_TEST_IMAGE:-aspirant-lake-duckdb:local}"
EXT_DIR="${LAKE_DUCKDB_EXT_DIR:-$HOME/.duckdb/extensions}"
run="drv-$(openssl rand -hex 4)"
work="$(mktemp -d)"
chmod 700 "$work"
cleanup() {
  docker rm -f "$run-pg" >/dev/null 2>&1 || true
  docker network rm "$run" >/dev/null 2>&1 || true
  # DuckLake's files were written by the container's root; a container clears them.
  [ ! -d "$work/dl" ] || docker run --rm -v "$work:/w" --entrypoint sh "$LAKE_IMAGE" -c 'rm -rf /w/dl' >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

docker network create "$run" >/dev/null
owner_pw="$(openssl rand -hex 16)"
printf 'POSTGRES_USER=ducklake\nPOSTGRES_DB=lake_catalog_skeleton\nPOSTGRES_PASSWORD=%s\n' "$owner_pw" >"$work/pg.env"
chmod 600 "$work/pg.env"
docker run -d --name "$run-pg" --network "$run" --network-alias lake-skeleton-catalog \
  --env-file "$work/pg.env" "$CATALOG_IMAGE" >/dev/null
ready=0
for _ in $(seq 1 60); do
  if docker exec "$run-pg" pg_isready -h 127.0.0.1 -U ducklake -d lake_catalog_skeleton >/dev/null 2>&1; then ready=1; break; fi
  sleep 1
done
[ "$ready" = 1 ] || { echo "[FAIL] the throwaway postgres did not become ready"; exit 1; }

# lake-skeleton.sh's own functions and names, with their seams pointed at
# this run.
ENV_FILE="$work/lake.env"
: >"$ENV_FILE"
chmod 600 "$ENV_FILE"
SRC_DIR="$REPO"
eval "$(grep -E '^(CATALOG_RO_ROLE|CATALOG_DRIVE_ROLE)=' "$SKEL")"
catalog_psql() { docker exec -i "$run-pg" psql -v ON_ERROR_STOP=1 -U ducklake -d lake_catalog_skeleton "$@"; }
env_set() { sed -i "/^$1=/d" "$ENV_FILE"; printf '%s=%s\n' "$1" "$2" >>"$ENV_FILE"; }
envval() { sed -n "s/^$1=//p" "$ENV_FILE"; }
eval "$(sed -n '/^bootstrap_catalog_role() {/,/^}/p' "$SKEL")"
eval "$fn"

# What a second run would change: the drive schema with its grants, the
# seeded rows, the role's attributes, and the env file's password.
drive_state() {
  docker exec "$run-pg" pg_dump -s -n drive -U ducklake lake_catalog_skeleton | grep -vE '^[\\](un)?restrict '
  catalog_psql -At -c "SELECT id, kind, name, version FROM drive.buckets ORDER BY id"
  catalog_psql -At -c "SELECT rolname, rolsuper, rolinherit, rolcreaterole, rolcreatedb, rolcanlogin, rolbypassrls FROM pg_roles WHERE rolname = '$CATALOG_DRIVE_ROLE'"
  envval LAKE_CATALOG_DRIVE_PASSWORD
}
if bootstrap_catalog_role && bootstrap_drive; then
  pass "bootstrap_drive runs"
else
  fail "bootstrap_drive failed"
  exit 1
fi
drive_state >"$work/state1" 2>&1
if bootstrap_drive; then pass "bootstrap_drive runs again, without an error"; else fail "bootstrap_drive's second run failed"; exit 1; fi
drive_state >"$work/state2" 2>&1
if grep -q 'CREATE TABLE drive.items' "$work/state1" && cmp -s "$work/state1" "$work/state2"; then
  pass "the second run changes nothing: schema, grants, seeded rows, role and password are byte-identical"
else
  fail "the second run changed the drive" "$(diff "$work/state1" "$work/state2" | head -n 8 | tr '\n' ' ')"
fi
pw1="$(envval LAKE_CATALOG_DRIVE_PASSWORD)"
if [ -n "$pw1" ] && [ "$pw1" != pending ] && envval LAKE_CATALOG_DRIVE_DSN | grep -q "^postgresql://explorer_drive:$pw1@lake-skeleton-catalog:5432/lake_catalog_skeleton$"; then
  pass "the password and the DSN are written to the env file, and kept on a re-run"
else
  fail "the env file lacks the drive role's password or DSN"
fi
nb="$(catalog_psql -At -c "SELECT string_agg(kind || ':' || name, ',' ORDER BY id) FROM drive.buckets")"
if [ "$nb" = "landing:Landing,raw:Raw" ]; then pass "the two layer rows are seeded once"; else fail "unexpected seeded buckets" "$nb"; fi

# owner_sql <sql>: as ducklake, committed; prints psql's -At output.
owner_sql() { catalog_psql -At -q -c "$1"; }
# as_drive <sql>: as explorer_drive, committed (fixtures the pages would make).
as_drive() { catalog_psql -At -q -c "SET ROLE explorer_drive; $1"; }

# The fixtures, made as each write's real author: pages as explorer_drive,
# promotion as the owner. Ids are read back, never assumed.
L="$(owner_sql "SELECT id FROM drive.buckets WHERE kind = 'landing'")"
R="$(owner_sql "SELECT id FROM drive.buckets WHERE kind = 'raw'")"
A="$(as_drive "INSERT INTO drive.buckets (kind, name) VALUES ('operator', 'Taxes') RETURNING id")"
B="$(as_drive "INSERT INTO drive.buckets (kind, name) VALUES ('operator', 'Photos') RETURNING id")"
E="$(as_drive "INSERT INTO drive.buckets (kind, name) VALUES ('operator', 'Empty') RETURNING id")"
mk() {  # mk <role-fn> <kind> <bucket> <bucket kind> <parent|NULL> <name> [sha256|NULL] [upload_id|NULL] [dest bucket|NULL] [dest kind|NULL] [dest parent|NULL]
  "$1" "INSERT INTO drive.items (kind, bucket_id, bucket_kind, parent_id, name, sha256, upload_id, dest_bucket_id, dest_bucket_kind, dest_parent_id)
        VALUES ('$2', $3, '$4', $5, '$6', ${7:-NULL}, ${8:-NULL}, ${9:-NULL}, ${10:-NULL}, ${11:-NULL}) RETURNING id"
}
SHA_A="'$(printf 'a%.0s' $(seq 64))'"; SHA_B="'$(printf 'b%.0s' $(seq 64))'"
SHA_C="'$(printf 'c%.0s' $(seq 64))'"; SHA_D="'$(printf 'd%.0s' $(seq 64))'"
SHA_E="'$(printf 'e%.0s' $(seq 64))'"
A_2026="$(mk as_drive folder "$A" operator NULL 2026)"
A_Q1="$(mk as_drive folder "$A" operator "$A_2026" Q1)"
A_OLD="$(mk as_drive folder "$A" operator NULL Old)"
B_ALB="$(mk as_drive folder "$B" operator NULL Albums)"
R_SCANS="$(mk as_drive folder "$R" raw NULL Scans)"
R_FILE="$(mk owner_sql file "$R" raw NULL scan-001.pdf "$SHA_A")"
UP1="$(mk as_drive file "$L" landing NULL invoice.pdf NULL "'upl-1'" "$A" "'operator'" "$A_2026")"
UP2="$(mk as_drive file "$L" landing NULL invoice.pdf NULL "'upl-2'" "$R" "'raw'" NULL)"
A_FILE="$(mk owner_sql file "$A" operator "$A_2026" receipt.pdf "$SHA_B")"
A_OLD_FILE="$(mk owner_sql file "$A" operator "$A_OLD" inner.txt "$SHA_C")"
B_FILE="$(mk owner_sql file "$B" operator NULL beach.jpg "$SHA_D")"
as_drive "UPDATE drive.items SET trashed_at = now() WHERE id = $A_OLD" >/dev/null
for v in L R A B E A_2026 A_Q1 A_OLD B_ALB R_SCANS R_FILE UP1 UP2 A_FILE A_OLD_FILE B_FILE; do
  if ! [[ "${!v}" =~ ^[0-9]+$ ]]; then fail "fixture $v was not made" "${!v}"; exit 1; fi
done
pass "fixtures made as their real authors: 3 operator buckets, 5 folders, 4 filed files, 2 waiting uploads"

# attempt <switch-off sql or empty> <sql>: as explorer_drive, in a transaction
# that is always rolled back, with deferred checks forced at the end. Prints
# psql's output; returns psql's exit code.
attempt() {
  local out rc=0
  out="$(catalog_psql -At -q 2>&1 <<SQL
BEGIN;
${1:+$1;}
SET ROLE explorer_drive;
$2;
SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;
SQL
)" || rc=$?
  printf '%s\n' "$out"
  return "$rc"
}
# Switch-offs, one guard each, undone by the rollback.
off_limit() {  # off_limit <name>...: those named limits in drive.refuse
  local names
  names="$(printf "'%s'," "$@")"
  echo "CREATE OR REPLACE FUNCTION drive.refuse(limit_name text) RETURNS void LANGUAGE plpgsql AS \$f\$ BEGIN IF limit_name IN (${names%,}) THEN RETURN; END IF; RAISE EXCEPTION 'drive: refused by %', limit_name USING ERRCODE = 'check_violation', DETAIL = 'drive_limit:' || limit_name; END \$f\$"
}
off_check() { echo "ALTER TABLE drive.$1 DROP CONSTRAINT $2"; }
off_index() { echo "DROP INDEX drive.$1"; }

# refused <label> <marker> <sql> <switch-off>: the attempt fails, saying
# <marker>; with <switch-off> it goes through.
refused() {
  local out rc=0
  out="$(attempt "" "$3")" || rc=$?
  if [ "$rc" -ne 0 ] && grep -qF -- "$2" <<<"$out"; then
    pass "refused: $1"
  else
    fail "NOT refused: $1" "rc=$rc, wanted '$2', got: $(tr '\n' ' ' <<<"$out" | cut -c1-200)"
    return 0
  fi
  rc=0
  out="$(attempt "$4" "$3")" || rc=$?
  if [ "$rc" -eq 0 ]; then
    pass "  control: with $2 switched off, it goes through"
  else
    fail "  control: with its guard switched off it is still refused, so another guard refuses it" "$(tr '\n' ' ' <<<"$out" | cut -c1-200)"
  fi
}
allowed() {  # allowed <label> <sql>
  local out rc=0
  out="$(attempt "" "$2")" || rc=$?
  if [ "$rc" -eq 0 ]; then pass "allowed: $1"; else fail "NOT allowed: $1" "$(tr '\n' ' ' <<<"$out" | cut -c1-200)"; fi
}

echo
echo " Raw: nothing deleted, nothing crosses its boundary (Decision 2):"
refused "a Trash mark on a file in Raw" 'raw_item_never_trashed' \
  "UPDATE drive.items SET trashed_at = now() WHERE id = $R_FILE" "$(off_check items raw_item_never_trashed)"
refused "a Trash mark on a folder in Raw" 'raw_item_never_trashed' \
  "UPDATE drive.items SET trashed_at = now() WHERE id = $R_SCANS" "$(off_check items raw_item_never_trashed)"
refused "moving a file out of Raw into an operator bucket" 'drive_limit:raw_boundary' \
  "UPDATE drive.items SET bucket_id = $A, bucket_kind = 'operator', parent_id = NULL WHERE id = $R_FILE" "$(off_limit raw_boundary)"
refused "moving a file from an operator bucket into Raw" 'drive_limit:raw_boundary' \
  "UPDATE drive.items SET bucket_id = $R, bucket_kind = 'raw', parent_id = NULL WHERE id = $B_FILE" "$(off_limit raw_boundary)"
refused "filing a file in an operator bucket by hand (promotion's alone)" 'drive_limit:file_into_operator_bucket' \
  "INSERT INTO drive.items (kind, bucket_id, bucket_kind, name, sha256) VALUES ('file', $A, 'operator', 'copy.pdf', $SHA_A)" "$(off_limit file_into_operator_bucket)"
refused "filing an upload in Raw by hand" 'drive_limit:filed_by_promotion_only' \
  "INSERT INTO drive.items (kind, bucket_id, bucket_kind, name, sha256, upload_id) VALUES ('file', $R, 'raw', 'x.pdf', $SHA_E, 'upl-9')" "$(off_limit filed_by_promotion_only)"
refused "a waiting upload leaving Landing other than by promotion" 'drive_limit:landing_leaves_by_promotion_only' \
  "UPDATE drive.items SET bucket_id = $A, bucket_kind = 'operator', dest_bucket_id = NULL, dest_bucket_kind = NULL, dest_parent_id = NULL WHERE id = $UP1" \
  "$(off_limit landing_leaves_by_promotion_only); $(off_check items file_is_filed_or_waiting)"
# Promotion, as the owner, is the one writer that places files in Raw; the
# index holds it to one place per stored file.
dup="INSERT INTO drive.items (kind, bucket_id, bucket_kind, parent_id, name, sha256) VALUES ('file', $R, 'raw', $R_SCANS, 'again.pdf', $SHA_A)"
out="$(catalog_psql -At -q 2>&1 <<<"BEGIN; $dup; ROLLBACK;")" || true
out2="$(catalog_psql -At -q 2>&1 <<<"BEGIN; DROP INDEX drive.items_one_raw_place_per_file; $dup; ROLLBACK;")" && rc2=0 || rc2=$?
if grep -qF 'items_one_raw_place_per_file' <<<"$out" && [ "$rc2" = 0 ]; then
  pass "refused even to the owner: a second place in Raw for the same stored file (and, without the index, it goes through)"
else
  fail "a second place in Raw for one stored file" "$out / $out2"
fi
allowed "renaming a file in Raw" "UPDATE drive.items SET name = 'scan-001-renamed.pdf' WHERE id = $R_FILE"
allowed "moving a file within Raw" "UPDATE drive.items SET parent_id = $R_SCANS WHERE id = $R_FILE"
allowed "a new folder in Raw" "INSERT INTO drive.items (kind, bucket_id, bucket_kind, parent_id, name) VALUES ('folder', $R, 'raw', $R_SCANS, '2025')"
refused "a place in Raw for a stored file, by hand (promotion's alone)" 'drive_limit:filed_by_promotion_only' \
  "INSERT INTO drive.items (kind, bucket_id, bucket_kind, name, sha256) VALUES ('file', $R, 'raw', 'mail.pdf', $SHA_E)" "$(off_limit filed_by_promotion_only)"
refused "crossing Raw's boundary by INSERT into Raw, then Trash where the file was" 'drive_limit:filed_by_promotion_only' \
  "INSERT INTO drive.items (kind, bucket_id, bucket_kind, name, sha256) VALUES ('file', $R, 'raw', 'b.pdf', $SHA_D); UPDATE drive.items SET trashed_at = now() WHERE id = $B_FILE" \
  "$(off_limit filed_by_promotion_only)"

echo
echo " the layer buckets, and the modelled layers:"
refused "renaming Raw" 'drive_limit:layer_bucket_fixed' \
  "UPDATE drive.buckets SET name = 'Originals' WHERE id = $R" "$(off_limit layer_bucket_fixed)"
refused "a Trash mark on Landing" 'drive_limit:layer_bucket_fixed' \
  "UPDATE drive.buckets SET trashed_at = now() WHERE id = $L" "$(off_limit layer_bucket_fixed bucket_not_empty); $(off_check buckets layer_bucket_never_trashed)"
refused "making a layer bucket" 'drive_limit:layer_bucket_fixed' \
  "INSERT INTO drive.buckets (kind, name) VALUES ('raw', 'Raw two')" "$(off_limit layer_bucket_fixed); $(off_index buckets_one_layer_row_each)"
refused "a bucket in a modelled layer" 'drive_limit:layer_bucket_fixed' \
  "INSERT INTO drive.buckets (kind, name) VALUES ('curated', 'Gold')" "$(off_limit layer_bucket_fixed); $(off_check buckets bucket_kind_known)"
out="$(catalog_psql -At -q 2>&1 <<<"BEGIN; INSERT INTO drive.buckets (kind, name) VALUES ('curated', 'Gold'); ROLLBACK;")" || true
if grep -qF 'bucket_kind_known' <<<"$out"; then pass "refused even to the owner: a bucket in a modelled layer"; else fail "the owner could make a modelled layer's bucket" "$out"; fi
refused "changing an operator bucket's kind to raw" 'drive_limit:identity_fixed' \
  "UPDATE drive.buckets SET kind = 'raw' WHERE id = $E" "$(off_limit identity_fixed layer_bucket_fixed); $(off_index buckets_one_layer_row_each)"
refused "changing Raw's kind to operator, which would make its files trashable" 'drive_limit:identity_fixed' \
  "UPDATE drive.buckets SET kind = 'operator' WHERE id = $R" "$(off_limit identity_fixed layer_bucket_fixed); $(off_check items item_in_its_bucket); $(off_check items item_destination_bucket); $(off_check buckets operator_bucket_name_not_reserved)"
out="$(catalog_psql -At -q 2>&1 <<<"BEGIN; ALTER TABLE drive.buckets DISABLE TRIGGER buckets_guard; UPDATE drive.buckets SET kind = 'operator', name = 'Former' WHERE id = $R; ROLLBACK;")" || true
if grep -qF 'item_in_its_bucket' <<<"$out"; then pass "no cascade: with the guard off, the owner still cannot change Raw's kind under its items"; else fail "a kind change reached Raw's items" "$out"; fi
refused "a second Raw bucket" 'drive_limit:layer_bucket_fixed' \
  "INSERT INTO drive.buckets (kind, name) VALUES ('raw', 'Raw two')" "$(off_limit layer_bucket_fixed); $(off_index buckets_one_layer_row_each)"
refused "renaming Landing" 'drive_limit:layer_bucket_fixed' \
  "UPDATE drive.buckets SET name = 'Inbox' WHERE id = $L" "$(off_limit layer_bucket_fixed)"
refused "an operator bucket named RAW" 'operator_bucket_name_not_reserved' \
  "INSERT INTO drive.buckets (kind, name) VALUES ('operator', 'RAW')" "$(off_check buckets operator_bucket_name_not_reserved); $(off_index buckets_one_name)"
refused "an operator bucket named Trash" 'operator_bucket_name_not_reserved' \
  "INSERT INTO drive.buckets (kind, name) VALUES ('operator', 'Trash')" "$(off_check buckets operator_bucket_name_not_reserved)"
refused "renaming an operator bucket to staging" 'operator_bucket_name_not_reserved' \
  "UPDATE drive.buckets SET name = 'staging' WHERE id = $E" "$(off_check buckets operator_bucket_name_not_reserved)"
refused "a second bucket named TAXES" 'buckets_one_name' \
  "INSERT INTO drive.buckets (kind, name) VALUES ('operator', 'TAXES')" "$(off_index buckets_one_name)"
allowed "renaming an operator bucket" "UPDATE drive.buckets SET name = 'Receipts' WHERE id = $E"

echo
echo " folders: one place, never inside themselves:"
refused "a folder moved into itself" 'drive_limit:folder_into_itself' \
  "UPDATE drive.items SET parent_id = $A_2026 WHERE id = $A_2026" "$(off_limit folder_into_itself)"
refused "a folder moved below itself" 'drive_limit:folder_into_itself' \
  "UPDATE drive.items SET parent_id = $A_Q1 WHERE id = $A_2026" "$(off_limit folder_into_itself)"
refused "a parent in another bucket" 'drive_limit:parent_in_another_bucket' \
  "UPDATE drive.items SET parent_id = $B_ALB WHERE id = $A_FILE" "$(off_limit parent_in_another_bucket)"
refused "a file as a parent" 'drive_limit:place_in_trash_or_missing' \
  "INSERT INTO drive.items (kind, bucket_id, bucket_kind, parent_id, name) VALUES ('folder', $A, 'operator', $A_FILE, 'under-a-file')" "$(off_limit place_in_trash_or_missing parent_in_another_bucket)"
refused "a folder in Landing" 'landing_holds_waiting_uploads_only' \
  "INSERT INTO drive.items (kind, bucket_id, bucket_kind, name) VALUES ('folder', $L, 'landing', 'Inbox')" "$(off_check items landing_holds_waiting_uploads_only)"
allowed "a folder and what it holds moving between operator buckets, in one transaction" \
  "UPDATE drive.items SET bucket_id = $B, parent_id = $B_ALB WHERE id = $A_2026; UPDATE drive.items SET bucket_id = $B WHERE id IN ($A_Q1, $A_FILE)"
refused "a folder moved to another bucket without what it holds" 'drive_limit:parent_in_another_bucket' \
  "UPDATE drive.items SET bucket_id = $B, parent_id = $B_ALB WHERE id = $A_2026" "$(off_limit parent_in_another_bucket)"

echo
echo " Trash: a mark, dated by the database, and nothing written under it but Restore:"
refused "renaming an item in Trash" 'drive_limit:write_in_trash' \
  "UPDATE drive.items SET name = 'Older' WHERE id = $A_OLD" "$(off_limit write_in_trash)"
refused "renaming a file inside a folder in Trash" 'drive_limit:write_in_trash' \
  "UPDATE drive.items SET name = 'inner-2.txt' WHERE id = $A_OLD_FILE" "$(off_limit write_in_trash)"
refused "a new folder inside a folder in Trash" 'drive_limit:place_in_trash_or_missing' \
  "INSERT INTO drive.items (kind, bucket_id, bucket_kind, parent_id, name) VALUES ('folder', $A, 'operator', $A_OLD, 'new')" "$(off_limit place_in_trash_or_missing)"
refused "re-dating a Trash mark" 'drive_limit:trash_date_fixed' \
  "UPDATE drive.items SET trashed_at = now() - interval '40 days' WHERE id = $A_OLD" "$(off_limit trash_date_fixed write_in_trash)"
refused "a Trash mark that renames as well" 'drive_limit:trash_changes_only_the_mark' \
  "UPDATE drive.items SET trashed_at = now(), name = 'gone.pdf' WHERE id = $A_FILE" "$(off_limit trash_changes_only_the_mark)"
refused "an item made already in Trash" 'drive_limit:insert_in_trash' \
  "INSERT INTO drive.items (kind, bucket_id, bucket_kind, name, trashed_at) VALUES ('folder', $A, 'operator', 'pre-trashed', now())" "$(off_limit insert_in_trash)"
out="$(attempt "" "UPDATE drive.items SET trashed_at = now() - interval '40 days' WHERE id = $A_FILE RETURNING (now() - trashed_at) < interval '1 minute'")" || true
if grep -qx 't' <<<"$out"; then pass "a mark written 40 days back is dated now"; else fail "a writer chose its own Trash date" "$out"; fi
out="$(attempt "ALTER TABLE drive.items DISABLE TRIGGER items_guard" "UPDATE drive.items SET trashed_at = now() - interval '40 days' WHERE id = $A_FILE RETURNING (now() - trashed_at) < interval '1 minute'")" || true
if grep -qx 'f' <<<"$out"; then pass "  control: with the guard off, the writer's date stands"; else fail "  control: the date is not the guard's doing" "$out"; fi
allowed "a Trash mark on a file in an operator bucket" "UPDATE drive.items SET trashed_at = now() WHERE id = $A_FILE"
allowed "Restore" "UPDATE drive.items SET trashed_at = NULL WHERE id = $A_OLD"
allowed "Restore to another folder, under Move's rules" "UPDATE drive.items SET trashed_at = NULL, parent_id = $A_2026 WHERE id = $A_OLD"
refused "Restore into a folder in Trash" 'drive_limit:place_in_trash_or_missing' \
  "UPDATE drive.items SET trashed_at = now() WHERE id = $A_2026; UPDATE drive.items SET trashed_at = NULL, parent_id = $A_Q1 WHERE id = $A_OLD" "$(off_limit place_in_trash_or_missing)"
allowed "a Trash mark on a waiting upload" "UPDATE drive.items SET trashed_at = now() WHERE id = $UP2"

echo
echo " buckets: deleted only when empty:"
refused "a Trash mark on a bucket that holds files" 'drive_limit:bucket_not_empty' \
  "UPDATE drive.buckets SET trashed_at = now() WHERE id = $B" "$(off_limit bucket_not_empty)"
allowed "a Trash mark on a bucket whose items are all in Trash" \
  "UPDATE drive.items SET trashed_at = now() WHERE id IN ($B_FILE, $B_ALB); UPDATE drive.buckets SET trashed_at = now() WHERE id = $B"
refused "a folder made in a bucket in Trash" 'drive_limit:place_in_trash_or_missing' \
  "UPDATE drive.buckets SET trashed_at = now() WHERE id = $E; INSERT INTO drive.items (kind, bucket_id, bucket_kind, name) VALUES ('folder', $E, 'operator', 'late')" "$(off_limit place_in_trash_or_missing)"
refused "renaming a bucket in Trash" 'drive_limit:write_in_trash' \
  "UPDATE drive.buckets SET trashed_at = now() WHERE id = $E; UPDATE drive.buckets SET name = 'Later' WHERE id = $E" "$(off_limit write_in_trash)"

echo
echo " a waiting upload's destination:"
refused "Landing as a destination" 'destination_is_raw_or_operator' \
  "UPDATE drive.items SET dest_bucket_id = $L, dest_bucket_kind = 'landing', dest_parent_id = NULL WHERE id = $UP1" "$(off_check items destination_is_raw_or_operator)"
refused "a destination folder in another bucket" 'drive_limit:destination_in_trash_or_missing' \
  "UPDATE drive.items SET dest_bucket_id = $A, dest_bucket_kind = 'operator', dest_parent_id = $B_ALB WHERE id = $UP1" "$(off_limit destination_in_trash_or_missing)"
refused "a destination folder in Trash" 'drive_limit:destination_in_trash_or_missing' \
  "UPDATE drive.items SET dest_bucket_id = $A, dest_bucket_kind = 'operator', dest_parent_id = $A_OLD WHERE id = $UP1" "$(off_limit destination_in_trash_or_missing)"
refused "a destination bucket in Trash" 'drive_limit:destination_in_trash_or_missing' \
  "UPDATE drive.buckets SET trashed_at = now() WHERE id = $E; UPDATE drive.items SET dest_bucket_id = $E, dest_bucket_kind = 'operator', dest_parent_id = NULL WHERE id = $UP1" "$(off_limit destination_in_trash_or_missing)"
refused "a waiting upload with no destination" 'landing_holds_waiting_uploads_only' \
  "UPDATE drive.items SET dest_bucket_id = NULL, dest_bucket_kind = NULL, dest_parent_id = NULL WHERE id = $UP1" "$(off_check items landing_holds_waiting_uploads_only)"
refused "a destination on a filed file" 'destination_only_while_waiting' \
  "UPDATE drive.items SET dest_bucket_id = $A, dest_bucket_kind = 'operator' WHERE id = $A_FILE" "$(off_check items destination_only_while_waiting)"
refused "changing which stored file an item names" 'drive_limit:identity_fixed' \
  "UPDATE drive.items SET sha256 = $SHA_E WHERE id = $A_FILE" "$(off_limit identity_fixed)"
allowed "a new destination in Raw" "UPDATE drive.items SET dest_bucket_id = $R, dest_bucket_kind = 'raw', dest_parent_id = $R_SCANS WHERE id = $UP1"
allowed "renaming a waiting upload to a name another waiting upload has" "UPDATE drive.items SET name = 'invoice.pdf' WHERE id = $UP1"

echo
echo " names (the database's backstop to C3.4):"
name_refused() {  # name_refused <label> <sql literal>
  refused "a name that is $1" 'item_name_ok' \
    "INSERT INTO drive.items (kind, bucket_id, bucket_kind, parent_id, name) VALUES ('folder', $A, 'operator', $A_2026, $2)" "$(off_check items item_name_ok)"
}
name_refused "empty" "''"
name_refused "." "'.'"
name_refused ".." "'..'"
name_refused "with a /" "'a/b'"
name_refused "with a \\" "E'a\\\\b'"
name_refused "with a control character" "E'a\\x01b'"
name_refused "with a C1 control character" "U&'a\\0085b'"
name_refused "with a bidi override (U+202E)" "U&'invoice\\202Efdp.exe'"
name_refused "with a bidi isolate (U+2066)" "U&'a\\2066b'"
name_refused "with a leading space" "' lead'"
name_refused "with a trailing space" "'trail '"
name_refused "with a trailing tab" "E'tab\\t'"
name_refused "256 bytes long" "repeat('é', 128)"
allowed "a name of 255 bytes" "INSERT INTO drive.items (kind, bucket_id, bucket_kind, parent_id, name) VALUES ('folder', $A, 'operator', $A_2026, repeat('é', 127) || 'x')"
allowed "a name with inner spaces and non-Latin letters" "INSERT INTO drive.items (kind, bucket_id, bucket_kind, parent_id, name) VALUES ('folder', $A, 'operator', $A_2026, 'Steuer Ä 2026 σ')"
refused "a second item named RECEIPT.PDF where receipt.pdf is" 'items_one_name_per_place' \
  "INSERT INTO drive.items (kind, bucket_id, bucket_kind, parent_id, name) VALUES ('folder', $A, 'operator', $A_2026, 'RECEIPT.PDF')" "$(off_index items_one_name_per_place)"
refused "the same name in NFD where NFC is" 'items_one_name_per_place' \
  "INSERT INTO drive.items (kind, bucket_id, bucket_kind, parent_id, name) VALUES ('folder', $A, 'operator', NULL, 'Sta' || U&'\\0308' || 'uer'); INSERT INTO drive.items (kind, bucket_id, bucket_kind, parent_id, name) VALUES ('folder', $A, 'operator', NULL, U&'St\\00e4uer')" "$(off_index items_one_name_per_place)"
refused "Straße where STRASSE is (a full fold, not lower())" 'items_one_name_per_place' \
  "INSERT INTO drive.items (kind, bucket_id, bucket_kind, parent_id, name) VALUES ('folder', $A, 'operator', NULL, 'STRASSE'), ('folder', $A, 'operator', NULL, 'Straße')" "$(off_index items_one_name_per_place)"
out="$(owner_sql "SELECT lower('traſh') = 'trash', drive.name_key('traſh') = 'trash'")"
if [ "$out" = "f|t" ]; then pass "traſh is a name lower() misses and the fold catches"; else fail "traſh does not separate lower() from the fold" "$out"; fi
refused "an operator bucket named traſh, which folds to trash" 'operator_bucket_name_not_reserved' \
  "INSERT INTO drive.buckets (kind, name) VALUES ('operator', 'traſh')" "$(off_check buckets operator_bucket_name_not_reserved)"
# drive.fold against the explorer's own fold, Python's str.casefold(), for
# every code point that folds and every 97th that does not.
command -v python3 >/dev/null 2>&1 || { fail "python3 is needed to check drive.fold"; exit 1; }
python3 - >"$work/fold.tsv" <<'PY'
import sys, unicodedata
for cp in range(1, 0x110000):
    if 0xD800 <= cp <= 0xDFFF:
        continue
    c = chr(cp)
    if (c.casefold() != c or cp % 97 == 0) and c not in "\t\n\r\\":
        sys.stdout.write(f"{cp}\t{c}\t{c.casefold()}\n")
PY
docker cp "$work/fold.tsv" "$run-pg:/tmp/fold.tsv" >/dev/null
out="$(catalog_psql -At -q 2>&1 <<SQL
CREATE TEMP TABLE f (cp int, c text, want text);
\\copy f FROM '/tmp/fold.tsv'
SELECT count(*) || '|' || count(*) FILTER (WHERE drive.fold(c) IS DISTINCT FROM want) || '|' || coalesce(string_agg(to_hex(cp), ',') FILTER (WHERE drive.fold(c) IS DISTINCT FROM want), '') FROM f;
SQL
)" || true
echo "$out" >"$work/fold.out"
total="$(wc -l <"$work/fold.tsv")"
if [ "$out" = "$total|0|" ] && [ "$total" -gt 12000 ]; then
  pass "drive.fold equals str.casefold() on all $total code points checked"
else
  fail "drive.fold differs from str.casefold()" "$(head -c 300 <<<"$out")"
fi
allowed "the name of an item in Trash, reused" "INSERT INTO drive.items (kind, bucket_id, bucket_kind, parent_id, name) VALUES ('folder', $A, 'operator', NULL, 'Old')"

echo
echo " versions, identity, and what the role cannot do at all:"
out="$(attempt "" "UPDATE drive.items SET name = 'r2.pdf', version = 99 WHERE id = $A_FILE RETURNING version")" || true
if grep -qx '2' <<<"$out"; then pass "each update moves version on by one, whatever the writer sends"; else fail "the writer set its own version" "$out"; fi
refused "changing a folder into a file" 'drive_limit:identity_fixed' \
  "UPDATE drive.items SET kind = 'file', sha256 = $SHA_E WHERE id = $A_Q1" "$(off_limit identity_fixed)"
refused "deleting a drive row" 'permission denied' \
  "DELETE FROM drive.items WHERE id = $A_FILE" "GRANT DELETE ON drive.items TO explorer_drive"
refused "reading the event record" 'permission denied' \
  "SELECT count(*) FROM drive.events" "GRANT SELECT ON drive.events TO explorer_drive"
refused "switching off the drive's limits" 'must be owner' \
  "ALTER TABLE drive.items DISABLE TRIGGER items_guard" "ALTER TABLE drive.items OWNER TO explorer_drive"
refused "dropping a guard's trigger" 'must be owner' \
  "DROP TRIGGER items_guard ON drive.items" "ALTER TABLE drive.items OWNER TO explorer_drive"
refused "dropping a limit" 'must be owner' \
  "ALTER TABLE drive.items DROP CONSTRAINT raw_item_never_trashed" "ALTER TABLE drive.items OWNER TO explorer_drive"
refused "replacing a guard's function" 'permission denied for schema drive' \
  "CREATE OR REPLACE FUNCTION drive.refuse(limit_name text) RETURNS void LANGUAGE sql AS 'SELECT NULL'" \
  "GRANT CREATE ON SCHEMA drive TO explorer_drive; ALTER FUNCTION drive.refuse(text) OWNER TO explorer_drive"
refused "an event whose subject is an address" 'event_subject_opaque' \
  "INSERT INTO drive.events (subject, action, outcome) VALUES ('someone@example.invalid', 'rename', 'ok')" "$(off_check events event_subject_opaque)"
refused "an event that counts under a name" 'event_counts_shape' \
  "INSERT INTO drive.events (subject, action, outcome, counts) VALUES ('sub-1', 'remove', 'ok', '{\"Taxes 2026.pdf\": 1}')" "$(off_check events event_counts_shape)"
refused "an event whose count is text" 'event_counts_shape' \
  "INSERT INTO drive.events (subject, action, outcome, counts) VALUES ('sub-1', 'remove', 'ok', '{\"removed\": \"receipt.pdf\"}')" "$(off_check events event_counts_shape)"
allowed "an event of ids, kinds and counts" \
  "INSERT INTO drive.events (subject, action, outcome, reason, place_kind, item_ids, counts) VALUES ('sub-1', 'trash', 'refused', 'raw_item_never_trashed', 'raw', ARRAY[$R_FILE], '{\"items\": 1}')"

echo
echo " verify's probes, logged in as each role (C1.5):"
# DuckLake's own metadata, as `up`'s ATTACH leaves it, made by the owner.
{
  printf 'LAKE_CATALOG_DSN=postgresql://ducklake:%s@lake-skeleton-catalog:5432/lake_catalog_skeleton\n' "$owner_pw"
  printf 'LAKE_CATALOG_DRIVE_DSN=%s\n' "$(envval LAKE_CATALOG_DRIVE_DSN)"
  printf 'LAKE_CATALOG_RO_DSN=%s\n' "$(envval LAKE_CATALOG_RO_DSN)"
} >"$work/probe.env"
chmod 600 "$work/probe.env"
mkdir -p "$work/dl"
lake() {
  docker run --rm --network "$run" --env-file "$work/probe.env" \
    -v "$REPO/scripts:/work:ro" -v "$work/dl:/dl" -v "$work/py:/py:ro" \
    -v "$EXT_DIR:/root/.duckdb/extensions:ro" -w /work -e PYTHONPATH=/work \
    --entrypoint python "$LAKE_IMAGE" "$@"
}
mkdir -p "$work/py"
cat >"$work/py/owner_attach.py" <<'PY'
import os, duckdb
con = duckdb.connect()
con.execute("LOAD ducklake")
con.execute("LOAD postgres")
dsn = os.environ["LAKE_CATALOG_DSN"]
con.execute(f"ATTACH 'ducklake:postgres:{dsn}' AS lake (DATA_PATH '/dl/')")
con.execute("CREATE TABLE lake.main.probe_table AS SELECT 1 AS x")
PY
cat >"$work/py/probe.py" <<'PY'
import os, duckdb, lake_drive_grants as g
con = duckdb.connect()
con.execute("LOAD postgres")
con.execute(f"ATTACH '{os.environ['LAKE_CATALOG_DRIVE_DSN']}' AS dr (TYPE postgres)")
for label, ok, detail in g.prove_drive_role(con, "dr"):
    print(("PASS" if ok else "FAIL") + "|" + label + "|" + detail)
ro = duckdb.connect()
ro.execute("LOAD postgres")
ro.execute(f"ATTACH '{os.environ['LAKE_CATALOG_RO_DSN']}' AS ro (TYPE postgres)")
for label, ok, detail in g.prove_ro_cannot_write_drive(ro, "ro"):
    print(("PASS" if ok else "FAIL") + "|" + label + "|" + detail)
PY
if lake /py/owner_attach.py >"$work/owner.out" 2>&1; then
  pass "the owner's DuckLake ATTACH made the catalog's metadata"
else
  fail "the owner's DuckLake ATTACH failed" "$(tail -n 3 "$work/owner.out" | tr '\n' ' ')"
fi
# The probes, as verify runs them; prints one line per check.
probe() {  # probe <switch-off sql, run as the owner and undone after>
  [ -z "${1:-}" ] || owner_sql "$1" >/dev/null
  lake /py/probe.py 2>&1
}
out="$(probe "")" || true
n_pass="$(grep -c '^PASS|' <<<"$out" || true)"
n_fail="$(grep -c '^FAIL|' <<<"$out" || true)"
if [ "$n_pass" = 34 ] && [ "$n_fail" = 0 ]; then
  pass "all $n_pass of verify's drive probes pass"
else
  fail "verify's drive probes" "$n_pass passed, $n_fail failed: $(grep -v '^PASS|' <<<"$out" | head -n 5 | tr '\n' ' ')"
fi
# Each widening turns exactly the probe that names it red.
control() {  # control <label> <widen sql> <undo sql> <probe label>
  local o
  o="$(probe "$2")" || true
  owner_sql "$3" >/dev/null
  if grep -qF "FAIL|$4|" <<<"$o"; then
    pass "control: $1 turns '$4' red"
  else
    fail "control: $1 leaves '$4' green"
  fi
}
control "DELETE granted" "GRANT DELETE ON drive.items TO explorer_drive" \
  "REVOKE DELETE ON drive.items FROM explorer_drive" "explorer_drive CANNOT delete from drive.items"
control "SELECT on the event record" "GRANT SELECT ON drive.events TO explorer_drive" \
  "REVOKE SELECT ON drive.events FROM explorer_drive" "explorer_drive CANNOT read drive.events"
control "SELECT on ducklake_schema" "GRANT USAGE ON SCHEMA public TO explorer_drive; GRANT SELECT ON public.ducklake_schema TO explorer_drive" \
  "REVOKE ALL ON public.ducklake_schema FROM explorer_drive; REVOKE ALL ON SCHEMA public FROM explorer_drive" "explorer_drive CANNOT read ducklake_schema"
control "CREATE on drive" "GRANT CREATE ON SCHEMA drive TO explorer_drive" \
  "REVOKE CREATE ON SCHEMA drive FROM explorer_drive" "explorer_drive CANNOT create a table in drive"
control "explorer_ro given INSERT on drive.items" "GRANT USAGE ON SCHEMA drive TO explorer_ro; GRANT INSERT, SELECT ON drive.items TO explorer_ro" \
  "REVOKE ALL ON drive.items FROM explorer_ro; REVOKE ALL ON SCHEMA drive FROM explorer_ro" "explorer_ro CANNOT insert into drive.items"
control "UPDATE taken away" "REVOKE UPDATE ON drive.items FROM explorer_drive" \
  "GRANT UPDATE ON drive.items TO explorer_drive" "explorer_drive can update drive.items"

echo
if [ "$fails" -eq 0 ]; then
  echo "All checks passed."
  exit 0
fi
echo "$fails check(s) failed."
exit 1
