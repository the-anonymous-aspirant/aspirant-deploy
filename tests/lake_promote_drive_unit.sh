#!/usr/bin/env bash
#
# Test surface for promotion's use of the drive's records (system_3 #14179, D2
# of #14089; report 1380 C5.1 to C5.3; security c97265 on #14179):
# scripts/lake/drive_records.py, scripts/lake/drive_place.py, drive.sql's
# drive.take_upload, drive.file_upload and drive.placed_files, and the wiring
# in scripts/lake_promote_staging.py and scripts/lake_promoter.py.
#
#   1. static checks, on the host: `up` makes the drive before the keyed
#      promoter's role; that role gets USAGE on the drive's schema and EXECUTE
#      on the two functions, and nothing else there; both functions are
#      SECURITY DEFINER, and EXECUTE is revoked from PUBLIC on each; the
#      ledger is revoked from PUBLIC.
#
#   2. against a REAL Garage and a REAL Postgres, both throwaway, on a network
#      of this script's own, made by lake-skeleton.sh's own bootstrap
#      functions in `up`'s order. tests/lake_promote_drive_check.py then runs
#      the real promote() in-process, with its DuckLake attach, and the
#      explorer's writes as explorer_drive over its own DSN. Each case has a
#      negative control (see that file's docstring).
#
# Every record, key, name and byte is invented. Keys and passwords are
# per-run, handed to containers by --env-file only, and removed with the run.
# Nothing here reaches the served explorer or the live lake (C7.1).
#
# Usage: ./tests/lake_promote_drive_unit.sh
#   Requires docker, the images docker-compose.lake-skeleton.yml pins for
#   garage and catalog, and a lake image with psycopg (PR 197's
#   Dockerfile-LakeDuckDB): aspirant-lake-duckdb:local, or LAKE_TEST_IMAGE.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
REPO="$PWD"
SKEL=scripts/lake-skeleton.sh
COMPOSE=docker-compose.lake-skeleton.yml
SQLFILE=scripts/lake/drive.sql
fails=0
pass() { echo "  [PASS] $1"; }
fail() { echo "  [FAIL] $1${2:+ — $2}"; fails=$((fails + 1)); }

echo "static: the keyed promoter's reach into the drive, and the ledger:"
up_body="$(sed -n '/^  up)$/,/^    ;;$/p' "$SKEL")"
drive_at="$(printf '%s\n' "$up_body" | grep -n '^    bootstrap_drive$' | head -n 1 | cut -d: -f1)"
promoter_at="$(printf '%s\n' "$up_body" | grep -n '^    bootstrap_promoter_role$' | head -n 1 | cut -d: -f1)"
if [ -n "$drive_at" ] && [ -n "$promoter_at" ] && [ "$drive_at" -lt "$promoter_at" ]; then
  pass "'up' makes the drive (line $drive_at of its body) before the keyed promoter's role (line $promoter_at)"
else
  fail "'up' does not make the drive before the keyed promoter's role" "drive=$drive_at promoter=$promoter_at"
fi
pd_fn="$(sed -n '/^promoter_drive_sql() {/,/^}/p' "$SKEL")"
pd_grants="$(printf '%s\n' "$pd_fn" | grep -E '^\s*GRANT ' | sed 's/^ *//' | tr '\n' '|')"
want='GRANT USAGE ON SCHEMA drive TO $CATALOG_PROMOTER_ROLE;|GRANT EXECUTE ON FUNCTION drive.take_upload(text, text), drive.file_upload(text, text)|'
if [ "$pd_grants" = "$want" ]; then
  pass "lake_promoter gets USAGE on drive and EXECUTE on take_upload and file_upload, and no table"
else
  fail "unexpected drive grants for lake_promoter" "$pd_grants"
fi
if sed -n '/^bootstrap_promoter_role() {/,/^}/p' "$SKEL" | grep -q 'promoter_state_sql; promoter_drive_sql'; then
  pass "bootstrap_promoter_role runs promoter_drive_sql"
else
  fail "bootstrap_promoter_role does not run promoter_drive_sql"
fi
for f in take_upload file_upload; do
  block="$(awk -v f="drive.$f(" 'index($0, "CREATE OR REPLACE FUNCTION " f) == 1 {on=1} on {print} on && /^\$fn\$;$/ {exit}' "$SQLFILE")"
  if printf '%s\n' "$block" | grep -q '^LANGUAGE plpgsql SECURITY DEFINER$'; then
    pass "drive.$f is SECURITY DEFINER"
  else
    fail "drive.$f is not SECURITY DEFINER"
  fi
  if grep -qx "REVOKE EXECUTE ON FUNCTION drive.$f(text, text) FROM PUBLIC;" "$SQLFILE"; then
    pass "EXECUTE on drive.$f is revoked from PUBLIC"
  else
    fail "EXECUTE on drive.$f is not revoked from PUBLIC"
  fi
done
if grep -qx 'REVOKE ALL ON drive.placed_files FROM PUBLIC;' "$SQLFILE"; then
  pass "the ledger is revoked from PUBLIC"
else
  fail "the ledger is not revoked from PUBLIC"
fi
n_definer="$(grep -c 'SECURITY DEFINER$' "$SQLFILE" || true)"
if [ "$n_definer" = 2 ]; then
  pass "drive.sql has exactly two SECURITY DEFINER functions"
else
  fail "drive.sql has $n_definer SECURITY DEFINER functions, not two"
fi

echo
echo "suite 2: promotion against a real Garage and a real catalog:"
if ! command -v docker >/dev/null 2>&1; then
  echo "[FAIL] docker not available; the drive's cases need a real Garage and Postgres" >&2
  exit 1
fi
GARAGE_IMAGE="$(sed -n 's/^    image: \(.*garage:.*\)$/\1/p' "$COMPOSE" | head -n 1)"
CATALOG_IMAGE="$(sed -n 's/^    image: \(.*lake-catalog-postgres:.*\)$/\1/p' "$COMPOSE" | head -n 1)"
UPSTREAM_GARAGE=dxflrs/garage:v2.3.0@sha256:866bd13ed2038ba7e7190e840482bc27234c4afaf77be8cfa439ae088c1e4690
UPSTREAM_CATALOG=postgres:16-alpine@sha256:38fc304aa5b136f221507ef048367b45c83eb46f171b72bb944de128966a79d6
pinned_or_upstream() {  # pinned_or_upstream <pinned> <upstream>
  if docker image inspect "$1" >/dev/null 2>&1 || docker pull -q "$1" >/dev/null 2>&1; then
    echo "$1"
  else
    echo "  (cannot pull ${1%%@*}; using $2)" >&2
    echo "$2"
  fi
}
GARAGE_IMAGE="$(pinned_or_upstream "$GARAGE_IMAGE" "$UPSTREAM_GARAGE")"
CATALOG_IMAGE="$(pinned_or_upstream "$CATALOG_IMAGE" "$UPSTREAM_CATALOG")"
LAKE_IMAGE="${LAKE_TEST_IMAGE:-aspirant-lake-duckdb:local}"
. tests/unit_python.sh
EXT_DIR="$(lake_duckdb_ext_dir)" || exit 1
if ! docker run --rm --network none --entrypoint python "$LAKE_IMAGE" -c 'import psycopg' >/dev/null 2>&1; then
  echo "[FAIL] $LAKE_IMAGE has no psycopg: build PR 197's Dockerfile-LakeDuckDB under a throwaway tag and set LAKE_TEST_IMAGE" >&2
  exit 1
fi
run="pdt-$(openssl rand -hex 4)"
work="$(mktemp -d)"
chmod 700 "$work"
cleanup() {
  docker rm -f "$run-garage" "$run-pg" >/dev/null 2>&1 || true
  docker network rm "$run" >/dev/null 2>&1 || true
  docker run --rm -v "$work:/w" --entrypoint sh "$LAKE_IMAGE" -c 'rm -rf /w/garage' >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

docker network create "$run" >/dev/null
mkdir -p "$work/garage/meta" "$work/garage/data"
cat >"$work/garage.toml" <<EOF
replication_factor = 1
metadata_dir = "/var/lib/garage/meta"
data_dir = "/var/lib/garage/data"
db_engine = "lmdb"
rpc_bind_addr = "[::]:3901"
rpc_public_addr = "127.0.0.1:3901"
rpc_secret = "$(openssl rand -hex 32)"
[s3_api]
api_bind_addr = "[::]:3900"
s3_region = "garage"
EOF
docker run -d --name "$run-garage" --network "$run" --network-alias garage \
  -e GARAGE_CONFIG_FILE=/etc/garage/garage.toml \
  -v "$work/garage.toml:/etc/garage/garage.toml:ro" \
  -v "$work/garage/meta:/var/lib/garage/meta" -v "$work/garage/data:/var/lib/garage/data" \
  "$GARAGE_IMAGE" >/dev/null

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
# The DSN host the lifted functions write (aspirant-deploy PR 199): this run's
# throwaway postgres answers to that name, as a network alias on this run's
# own network only.
CATALOG_CONTAINER=lake-skeleton-catalog
LANDING_BUCKET=lake-landing RAW_BUCKET=lake-raw STAGING_LAYER_BUCKET=lake-staging
INTERMEDIATE_BUCKET=lake-intermediate CURATED_BUCKET=lake-curated
LAYER_BUCKETS=("$RAW_BUCKET" "$STAGING_LAYER_BUCKET" "$INTERMEDIATE_BUCKET" "$CURATED_BUCKET")
eval "$(grep -E '^(KEY_NAME|RO_KEY_NAME|STAGING_KEY_NAME|LISTER_KEY_NAME|GMAIL_HOLDER_KEY_NAME|PROMOTER_KEY_NAME|CATALOG_RO_ROLE|CATALOG_DRIVE_ROLE|CATALOG_PROMOTER_ROLE|CATALOG_GMAIL_INGEST_ROLE|GMAIL_INGEST_INSERT_TABLES|GMAIL_INGEST_UPDATE_TABLES|GMAIL_INGEST_LAKE_TABLES|GMAIL_INGEST_RLS_TABLES|GMAIL_INGEST_FILE_ID_STEP)=' "$SKEL")"
garage_cli() { docker exec -e GARAGE_CONFIG_FILE=/etc/garage/garage.toml "$run-garage" /garage "$@"; }
catalog_psql() { docker exec -i "$run-pg" psql -v ON_ERROR_STOP=1 -U ducklake -d lake_catalog_skeleton "$@"; }
env_set() { sed -i "/^$1=/d" "$ENV_FILE"; printf '%s=%s\n' "$1" "$2" >>"$ENV_FILE"; }
envval() { sed -n "s/^$1=//p" "$ENV_FILE"; }
eval "$(sed -n '/^bootstrap_garage() {/,/^}/p' "$SKEL")"
eval "$(sed -n '/^bootstrap_catalog_role() {/,/^}/p' "$SKEL")"
eval "$(sed -n '/^bootstrap_drive() {/,/^}/p' "$SKEL")"
eval "$(sed -n '/^append_role_rls_sql() {/,/^}/p; /^bootstrap_append_role() {/,/^}/p' "$SKEL")"
eval "$(sed -n '/^promoter_state_sql() {/,/^}/p; /^promoter_drive_sql() {/,/^}/p; /^bootstrap_promoter_role() {/,/^}/p' "$SKEL")"

ready=0
for _ in $(seq 1 30); do
  if garage_cli status >/dev/null 2>&1; then ready=1; break; fi
  sleep 1
done
[ "$ready" = 1 ] || { echo "[FAIL] the throwaway garage did not answer"; exit 1; }
bootstrap_garage >"$work/garage.out" 2>&1 || { echo "[FAIL] bootstrap_garage: $(tail -n 2 "$work/garage.out")"; exit 1; }

{
  printf 'LAKE_S3_ENDPOINT=garage:3900\nLAKE_S3_REGION=garage\n'
  printf 'LAKE_S3_LANDING_BUCKET=%s\nLAKE_S3_RAW_BUCKET=%s\nLAKE_S3_STAGING_LAYER_BUCKET=%s\n' "$LANDING_BUCKET" "$RAW_BUCKET" "$STAGING_LAYER_BUCKET"
  printf 'LAKE_S3_INTERMEDIATE_BUCKET=%s\nLAKE_S3_CURATED_BUCKET=%s\n' "$INTERMEDIATE_BUCKET" "$CURATED_BUCKET"
} >"$work/layout.env"
lake() {  # lake <env file> <python args...>: the lake image, this repo's scripts and tests
  local envf="$1"; shift
  docker run --rm --network "$run" --env-file "$envf" \
    -e PYTHONPATH=/work:/work/kek:/work/lake -e LAKE_SPOOL_DIR=/tmp -e PYTHONDONTWRITEBYTECODE=1 \
    -v "$REPO/scripts:/work:ro" -v "$REPO/tests:/tests:ro" \
    -v "$EXT_DIR:/root/.duckdb/extensions:ro" \
    --entrypoint python "$LAKE_IMAGE" "$@"
}
owner_env() {
  cat "$work/layout.env"
  printf 'AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\n' "$(envval LAKE_S3_ACCESS_KEY)" "$(envval LAKE_S3_SECRET_KEY)"
  printf 'LAKE_CATALOG_DSN=postgresql://ducklake:%s@lake-skeleton-catalog:5432/lake_catalog_skeleton\n' "$owner_pw"
}
owner_env >"$work/owner.env"
chmod 600 "$work/owner.env"

# `up`'s order: explorer_ro, the lake's schemas and contract tables as the
# owner, the drive, then the keyed promoter's role. gmail_ingest stands in as
# a bare role: the ledger's revoke and its test need it to exist, no more.
set +e
(
  set -e
  bootstrap_catalog_role
  lake "$work/owner.env" /work/lake/layout.py ensure-schemas
  lake "$work/owner.env" /work/lake/layout.py ensure-tables
  bootstrap_drive
  catalog_psql -q -c "CREATE ROLE $CATALOG_GMAIL_INGEST_ROLE LOGIN"
  bootstrap_promoter_role
  # bootstrap_drive again, as `up` re-runs it: the revokes hold, and the
  # promoter's EXECUTE survives CREATE OR REPLACE.
  bootstrap_drive
  echo "the up-like run reached its end"
) >"$work/up.out" 2>&1
up_rc=$?
set -e
if [ "$up_rc" = 0 ] && [ "$(tail -n 1 "$work/up.out")" = "the up-like run reached its end" ]; then
  pass "the catalog is made in 'up''s order, the drive re-run after the promoter's role"
else
  fail "the up-like run failed" "rc=$up_rc: $(tail -n 3 "$work/up.out" | tr '\n' ' ')"
  exit 1
fi

{
  owner_env
  printf 'LAKE_CATALOG_DRIVE_DSN=%s\n' "$(envval LAKE_CATALOG_DRIVE_DSN)"
  printf 'LAKE_CATALOG_PROMOTER_DSN=%s\n' "$(envval LAKE_CATALOG_PROMOTER_DSN)"
  printf 'LAKE_S3_PROMOTER_ACCESS_KEY=%s\nLAKE_S3_PROMOTER_SECRET_KEY=%s\n' "$(envval LAKE_S3_PROMOTER_ACCESS_KEY)" "$(envval LAKE_S3_PROMOTER_SECRET_KEY)"
} >"$work/check.env"
chmod 600 "$work/check.env"
set +e
lake "$work/check.env" /tests/lake_promote_drive_check.py >"$work/check.out" 2>&1
check_rc=$?
set -e
grep -E '^\s*\[(PASS|FAIL)\]|^[a-zA-Z(].*:$' "$work/check.out" || true
n_fail="$(grep -c '^\s*\[FAIL\]' "$work/check.out" || true)"
n_pass="$(grep -c '^\s*\[PASS\]' "$work/check.out" || true)"
if [ "$check_rc" = 0 ] && [ "$n_fail" = 0 ] && [ "$n_pass" -gt 0 ]; then
  pass "the drive's cases: $n_pass checks passed"
else
  fail "the drive's cases" "rc=$check_rc, $n_fail failed; last lines: $(grep -vE '^\s*\[PASS\]' "$work/check.out" | tail -n 8 | tr '\n' ' ')"
fi

echo
if [ "$fails" = 0 ]; then
  echo "[PASS] promotion and the drive: all checks passed"
else
  echo "[FAIL] promotion and the drive: $fails check(s) failed"
  exit 1
fi
