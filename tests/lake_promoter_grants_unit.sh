#!/usr/bin/env bash
#
# Test surface for the keyed promoter's grants (system_3 #14736, #12389-C3-1;
# the narrowed shape in c95642 on #12389): its Garage key, its catalog role
# and its state table, as lake-skeleton.sh's `up` makes them and as verify
# proves them (scripts/lake_gmail_ingest_grants.py, spec PROMOTER).
#
#   1. static checks, on the host, no docker: the key's grants are read-write
#      on landing, write on raw with read denied, read-write on staging, and
#      denied on intermediate and curated; the role is the shared append-only
#      bootstrap under its own prefix, run by `up` after the Gmail role's; the
#      state table is the owner's, one row, with no DELETE for the role; the
#      Gmail role's row-level security SQL renders exactly as it did before
#      the bootstrap was shared; only verify's service gets the credentials.
#
#   2. against a REAL Garage and a REAL Postgres, both throwaway, on a network
#      of this script's own. lake-skeleton.sh's own bootstrap_garage and
#      bootstrap_promoter_role run against them (each twice: they are
#      idempotent). The owner makes the lake's contract tables, as the live
#      lake has them. Then, as the promoter's key and role only:
#        - the real promote runner promotes an invented `medical` upload, so
#          `high`, with a synthetic KEK, and a re-run finds nothing staged;
#        - every probe verify runs passes;
#        - the #14186 graft onto the owner's curated table is refused by
#          row-level security.
#      Then the negative controls, one grant or policy widened at a time: each
#      must turn exactly the probe that names it red. Last, with row-level
#      security off, the same graft must land.
#
# Every record, key and name is invented. Keys and passwords are per-run,
# handed to containers by --env-file only, and removed with the run. Nothing
# here reaches the real lake.
#
# Usage: ./tests/lake_promoter_grants_unit.sh
#   Requires docker for suite 2, and the images docker-compose.lake-skeleton.yml
#   pins for garage and catalog, plus aspirant-lake-duckdb:local.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
REPO="$PWD"
SKEL=scripts/lake-skeleton.sh
COMPOSE=docker-compose.lake-skeleton.yml
fails=0
pass() { echo "  [PASS] $1"; }
fail() { echo "  [FAIL] $1${2:+ — $2}"; fails=$((fails + 1)); }

echo "static: the key, the role and the state table, as the bootstrap makes them:"
gfn="$(sed -n '/^bootstrap_garage() {/,/^}/p' "$SKEL")"
key="$(printf '%s\n' "$gfn" | grep -E 'bucket (allow|deny) .*PROMOTER_KEY_NAME' | sed 's/ *>.*//; s/^ *//' | tr '\n' '|')"
want='garage_cli bucket allow --read --write "$LANDING_BUCKET" --key "$PROMOTER_KEY_NAME"|garage_cli bucket allow --write "$RAW_BUCKET" --key "$PROMOTER_KEY_NAME"|garage_cli bucket deny --read "$RAW_BUCKET" --key "$PROMOTER_KEY_NAME"|garage_cli bucket allow --read --write "$STAGING_LAYER_BUCKET" --key "$PROMOTER_KEY_NAME"|garage_cli bucket deny --read --write "$b" --key "$PROMOTER_KEY_NAME"|'
if [ "$key" = "$want" ]; then pass "the key: read-write on landing, write on raw, read-write on staging, deny on the rest"; else fail "unexpected key grants" "$key"; fi
if printf '%s\n' "$gfn" | grep -B12 'deny --read --write "$b" --key "$PROMOTER_KEY_NAME"' | grep -q 'for b in "$INTERMEDIATE_BUCKET" "$CURATED_BUCKET"; do'; then
  pass "the deny loop covers intermediate and curated"
else
  fail "the promoter's deny loop does not cover intermediate and curated"
fi

# Security's condition 2 (c95641 on #12389): the grant block names its
# residual, write on the staging layer being delete of every `main` table's
# data files.
if printf '%s\n' "$gfn" | grep -q 'RESIDUAL, accepted by security in c95641 on #12389' &&
   printf '%s\n' "$gfn" | grep -q 'delete of EVERY `main` table'"'"'s data files'; then
  pass "the key's grant block names its residual (c95641)"
else
  fail "the key's grant block does not name its residual"
fi

# The probe object sits outside the upload layout (<source>/<yyyy>/<mm>/<dd>/,
# and landing's uploads/ prefix), as the Gmail holder's does (c95659).
probe_key="$(python3 -c "import sys; sys.path.insert(0, 'scripts'); import lake_gmail_ingest_grants as g; print(g.PROMOTER.probe_key)")"
case "$probe_key" in
  .*/*|uploads/*|'') fail "the promoter's probe key is inside the layout" "$probe_key" ;;
  .*) pass "the promoter's probe key ($probe_key) is outside the upload layout" ;;
  *) fail "the promoter's probe key is not a top-level dot name" "$probe_key" ;;
esac

rls_fn="$(sed -n '/^append_role_rls_sql() {/,/^}/p' "$SKEL")"
app_fn="$(sed -n '/^bootstrap_append_role() {/,/^}/p' "$SKEL")"
gml_fn="$(sed -n '/^gmail_ingest_rls_sql() {/,/^}/p; /^bootstrap_gmail_ingest_role() {/,/^}/p' "$SKEL")"
pro_fn="$(sed -n '/^promoter_state_sql() {/,/^}/p; /^bootstrap_promoter_role() {/,/^}/p' "$SKEL")"
if printf '%s\n' "$pro_fn" | grep -q 'bootstrap_append_role "\$CATALOG_PROMOTER_ROLE" lake_promoter \\$'; then
  pass "the promoter's role is the shared append-only bootstrap, under the prefix lake_promoter"
else
  fail "bootstrap_promoter_role is not the shared append-only bootstrap"
fi
if printf '%s\n' "$app_fn" | grep -qx '\$(append_role_rls_sql "\$role" "\$prefix")'; then
  pass "the shared bootstrap carries the row-level security"
else
  fail "the shared bootstrap does not carry the row-level security"
fi
if printf '%s\n' "$rls_fn" | grep -q 'FORCE ROW LEVEL'; then
  fail "row-level security is FORCEd, so it would bind the tables' owner too"
else
  pass "row-level security is not FORCEd: the owner's writes are untouched"
fi
# LC_ALL=C: `sort` follows the locale, and CI's orders ' ' and ',' unlike a
# desktop locale's (c95668 on #14736). In C order ' ' sorts before ','.
state="$(printf '%s\n' "$pro_fn" | grep -E '^GRANT ' | LC_ALL=C sort | tr '\n' '|')"
want='GRANT SELECT ON public.lake_promoter_state TO $CATALOG_RO_ROLE;|GRANT SELECT, INSERT, UPDATE ON public.lake_promoter_state TO $CATALOG_PROMOTER_ROLE;|'
if [ "$state" = "$want" ]; then pass "the state table: SELECT, INSERT and UPDATE for the role, SELECT for explorer_ro, no DELETE"; else fail "unexpected state-table grants" "$state"; fi
if printf '%s\n' "$pro_fn" | grep -qF "last_outcome text CHECK (last_outcome ~ '^[A-Za-z_]{1,64}\\\$'),"; then
  pass "last_outcome admits one word, in the CREATE itself (c95665)"
else
  fail "last_outcome is not bounded to one word in the CREATE"
fi
if printf '%s\n' "$pro_fn" | grep -q 'id boolean PRIMARY KEY DEFAULT true CHECK (id),'; then
  pass "the state table holds one row"
else
  fail "the state table is not one row"
fi
up_body="$(sed -n '/^  up)$/,/^    ;;$/p' "$SKEL")"
if printf '%s\n' "$up_body" | grep -A3 'layout.py ensure-schemas$' | grep -q 'layout.py ensure-tables$'; then
  pass "'up' makes the contract tables as the owner (ensure-tables) right after ensure-schemas"
else
  fail "'up' does not make the contract tables as the owner after ensure-schemas"
fi
if printf '%s\n' "$up_body" | grep -A4 '^    bootstrap_gmail_ingest_role$' | grep -q '^    bootstrap_promoter_role$'; then
  pass "'up' runs the promoter's bootstrap after the Gmail role's, so after ensure-schemas"
else
  fail "'up' does not run the promoter's bootstrap after the Gmail role's"
fi

# The shared function must render the Gmail role's SQL as the Gmail-only one
# did on origin/main at 3042a39 (the bootstrap was shared by #14736). Its
# digest was taken from that render: sha256 over the 49 lines.
GMAIL_RLS_SHA256=1961a606ccf5ac0d7cb57ed1008557f81c939bce3abdc725d83feccbcf045ae6
got="$(bash -c "$(sed -n '/^GMAIL_INGEST_INSERT_TABLES=/,/^GMAIL_INGEST_RLS_TABLES=/p' "$SKEL")
CATALOG_GMAIL_INGEST_ROLE=gmail_ingest
$rls_fn
$gml_fn
gmail_ingest_rls_sql" | sha256sum | cut -d' ' -f1)"
if [ "$got" = "$GMAIL_RLS_SHA256" ]; then
  pass "the Gmail role's row-level security SQL renders exactly as before the bootstrap was shared"
else
  fail "the Gmail role's row-level security SQL changed" "$got"
fi

pro_svcs="$(awk '/^  [a-z-]+:$/ { svc = $1 } /LAKE_S3_PROMOTER_|LAKE_CATALOG_PROMOTER_/ { print svc }' "$COMPOSE" | sort -u | tr '\n' ' ')"
if [ "$pro_svcs" = "duckdb: " ]; then
  pass "only the duckdb service (verify's) is handed the promoter's credentials"
else
  fail "the promoter's credentials reach other services" "$pro_svcs"
fi

echo
echo "suite 2: the grants against a real Garage and a real Postgres:"
if ! command -v docker >/dev/null 2>&1; then
  echo "[FAIL] docker not available; the grant proofs need a real Garage and Postgres" >&2
  exit 1
fi
GARAGE_IMAGE="$(sed -n 's/^    image: \(.*garage:.*\)$/\1/p' "$COMPOSE" | head -n 1)"
CATALOG_IMAGE="$(sed -n 's/^    image: \(.*lake-catalog-postgres:.*\)$/\1/p' "$COMPOSE" | head -n 1)"
# As in tests/lake_gmail_ingest_grants_unit.sh (system_3 #14198): the pinned
# ghcr mirrors, or their public upstreams by digest where the mirror cannot be
# pulled.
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
run="pgt-$(openssl rand -hex 4)"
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
LANDING_BUCKET=lake-landing RAW_BUCKET=lake-raw STAGING_LAYER_BUCKET=lake-staging
INTERMEDIATE_BUCKET=lake-intermediate CURATED_BUCKET=lake-curated
LAYER_BUCKETS=("$RAW_BUCKET" "$STAGING_LAYER_BUCKET" "$INTERMEDIATE_BUCKET" "$CURATED_BUCKET")
eval "$(grep -E '^(KEY_NAME|RO_KEY_NAME|STAGING_KEY_NAME|LISTER_KEY_NAME|GMAIL_HOLDER_KEY_NAME|PROMOTER_KEY_NAME|CATALOG_RO_ROLE|CATALOG_PROMOTER_ROLE|GMAIL_INGEST_INSERT_TABLES|GMAIL_INGEST_UPDATE_TABLES|GMAIL_INGEST_LAKE_TABLES|GMAIL_INGEST_RLS_TABLES|GMAIL_INGEST_FILE_ID_STEP)=' "$SKEL")"
# The script names the catalog container from LAKE_SKELETON_NAME (#14078); its
# lifted functions read CATALOG_CONTAINER, the live default here.
CATALOG_CONTAINER=lake-skeleton-catalog
garage_cli() { docker exec -e GARAGE_CONFIG_FILE=/etc/garage/garage.toml "$run-garage" /garage "$@"; }
catalog_psql() { docker exec -i "$run-pg" psql -v ON_ERROR_STOP=1 -U ducklake -d lake_catalog_skeleton "$@"; }
env_set() { sed -i "/^$1=/d" "$ENV_FILE"; printf '%s=%s\n' "$1" "$2" >>"$ENV_FILE"; }
eval "$gfn"
eval "$rls_fn"
eval "$app_fn"
eval "$pro_fn"
# The drive's grants for the role, apart from pro_fn so the static pins above
# stay on promoter_state_sql's lines alone (system_3 #14179).
eval "$(sed -n '/^promoter_drive_sql() {/,/^}/p' "$SKEL")"

ready=0
for _ in $(seq 1 30); do
  if garage_cli status >/dev/null 2>&1; then ready=1; break; fi
  sleep 1
done
[ "$ready" = 1 ] || { echo "[FAIL] the throwaway garage did not answer"; exit 1; }
if bootstrap_garage && bootstrap_garage; then
  pass "bootstrap_garage runs, and runs again"
else
  fail "bootstrap_garage failed"
fi

# What `up` has done before the role's bootstrap: explorer_ro exists
# (bootstrap_catalog_role), and the owner's ATTACH has made the contract tables.
catalog_psql -q -c "CREATE ROLE $CATALOG_RO_ROLE LOGIN" >/dev/null
envval() { sed -n "s/^$1=//p" "$ENV_FILE"; }
{
  printf 'LAKE_S3_ENDPOINT=garage:3900\nLAKE_S3_REGION=garage\n'
  printf 'LAKE_S3_LANDING_BUCKET=%s\nLAKE_S3_RAW_BUCKET=%s\nLAKE_S3_STAGING_LAYER_BUCKET=%s\n' "$LANDING_BUCKET" "$RAW_BUCKET" "$STAGING_LAYER_BUCKET"
  printf 'LAKE_S3_INTERMEDIATE_BUCKET=%s\nLAKE_S3_CURATED_BUCKET=%s\n' "$INTERMEDIATE_BUCKET" "$CURATED_BUCKET"
} >"$work/layout.env"
{
  cat "$work/layout.env"
  printf 'AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\n' "$(envval LAKE_S3_ACCESS_KEY)" "$(envval LAKE_S3_SECRET_KEY)"
  printf 'LAKE_CATALOG_DSN=postgresql://ducklake:%s@lake-skeleton-catalog:5432/lake_catalog_skeleton\n' "$owner_pw"
} >"$work/owner.env"
chmod 600 "$work/owner.env"

lake() {  # lake <env file> <python args...>: the lake image, this repo's scripts
  local envf="$1"; shift
  docker run --rm --network "$run" --env-file "$envf" \
    -e PYTHONPATH=/work:/work/kek:/work/lake -e LAKE_SPOOL_DIR=/tmp \
    -v "$REPO/scripts:/work:ro" -v "$work/src:/source:ro" \
    -v "$EXT_DIR:/root/.duckdb/extensions:ro" \
    --entrypoint python "$LAKE_IMAGE" "$@"
}
mkdir -p "$work/src"
# ensure-schemas only, for now: the contract tables come later, from
# ensure-tables, so the test can first show the promoter cannot make them.
if lake "$work/owner.env" /work/lake/layout.py ensure-schemas >"$work/schemas.out" 2>&1; then
  pass "the owner's ensure-schemas runs"
else
  fail "ensure-schemas failed" "$(tail -n 1 "$work/schemas.out")"
fi
cat >"$work/src/graft_owner.py" <<'EOF'
import os, sys, lake_ingest, layout
b = layout.buckets_from_env(os.environ)
con = lake_ingest._connect_lake(b["staging"], os.environ["LAKE_S3_ENDPOINT"], os.environ["LAKE_S3_REGION"], os.environ["LAKE_CATALOG_DSN"])
if sys.argv[1] == "make":
    con.execute("CREATE TABLE lake.curated.graft_target (x INTEGER, note VARCHAR)")
    con.execute("INSERT INTO lake.curated.graft_target VALUES (1, 'SYNTHETIC owner row')")
print("ROWS", con.execute("SELECT count(*) FROM lake.curated.graft_target").fetchone()[0])
EOF
owner_rows() { lake "$work/owner.env" /source/graft_owner.py "$1" 2>&1 | sed -n 's/^ROWS //p'; }
if [ "$(owner_rows make)" = 1 ]; then pass "the owner makes curated.graft_target, with one row"; else fail "the owner could not make the graft target"; fi

# Run as `up` runs it: plain statements under set -e, from an env file with
# no line for the role yet (system_3 #14194).
# What the bootstrap leaves behind, for the idempotence read: the role's
# policies, its table and function privileges, and the key's bucket grants
# (no secret: `key info` without --show-secret).
grants_dump() {
  catalog_psql -At -c "SELECT tablename, policyname, cmd, permissive, roles::text, coalesce(qual, ''), coalesce(with_check, '')
                         FROM pg_policies WHERE '$CATALOG_PROMOTER_ROLE' = ANY(roles) ORDER BY 1, 2"
  catalog_psql -At -c "SELECT table_name, privilege_type FROM information_schema.role_table_grants
                         WHERE grantee = '$CATALOG_PROMOTER_ROLE' ORDER BY 1, 2"
  catalog_psql -At -c "SELECT p.proname, has_function_privilege('$CATALOG_PROMOTER_ROLE', p.oid, 'EXECUTE')
                         FROM pg_proc p WHERE p.proname = 'lake_promoter_tables'"
  # Garage's own connection log goes to stderr, with a timestamp: kept out.
  # It lists a key's buckets in no fixed order (run to run, for every key),
  # so the lines are sorted.
  garage_cli key info "$PROMOTER_KEY_NAME" 2>/dev/null | grep -vE 'Secret|Created|Key ID' | sort
}
# `up` makes the drive before this role (system_3 #14179): the keyed run files
# each upload through the drive's two functions, and with no drive it fails
# every upload closed. So the drive is made first here too, as `up` makes it.
SRC_DIR="$REPO"
eval "$(grep -E '^CATALOG_DRIVE_ROLE=' "$SKEL")"
eval "$(sed -n '/^bootstrap_drive() {/,/^}/p' "$SKEL")"
if bootstrap_drive >"$work/drive.out" 2>&1; then
  pass "bootstrap_drive makes the drive, as 'up' does before this role"
else
  fail "bootstrap_drive failed" "$(tail -n 2 "$work/drive.out" | tr '\n' ' ')"
fi
# Run as `up` runs it: plain statements under set -e, from an env file with
# no line for the role yet (system_3 #14194). Then again, and the second run
# must leave exactly what the first did.
set +e
( set -e; bootstrap_garage >/dev/null; bootstrap_promoter_role; echo "the up-like run reached its end" ) >"$work/up_like.out" 2>&1
up_rc=$?
set -e
if [ "$up_rc" = 0 ] && [ "$(tail -n 1 "$work/up_like.out")" = "the up-like run reached its end" ]; then
  pass "bootstrap_promoter_role runs as 'up' runs it, from an env file with no line for it"
else
  fail "bootstrap_promoter_role stopped a set -e run" "rc=$up_rc: $(tail -n 3 "$work/up_like.out" | tr '\n' ' ')"
fi
grants_dump >"$work/grants1.txt"
set +e
( set -e; bootstrap_garage >/dev/null; bootstrap_promoter_role; echo "the up-like run reached its end" ) >"$work/up_like2.out" 2>&1
up_rc=$?
set -e
grants_dump >"$work/grants2.txt"
if [ "$up_rc" = 0 ] && [ -s "$work/grants1.txt" ] && cmp -s "$work/grants1.txt" "$work/grants2.txt"; then
  pass "a second run exits 0 and leaves the role's policies, grants and the key's buckets byte-identical ($(wc -l <"$work/grants1.txt") lines)"
else
  fail "the second bootstrap run changed the grants or failed" "rc=$up_rc; $(diff "$work/grants1.txt" "$work/grants2.txt" | head -n 3 | tr '\n' ' ')"
fi
for k in LAKE_S3_PROMOTER_ACCESS_KEY LAKE_S3_PROMOTER_SECRET_KEY LAKE_CATALOG_PROMOTER_PASSWORD LAKE_CATALOG_PROMOTER_DSN; do
  v="$(envval "$k")"
  if [ -n "$v" ] && [ "$v" != pending ]; then pass "$k is written"; else fail "$k is not written"; fi
done
if [ "$(catalog_psql -At -c "SELECT has_function_privilege('$CATALOG_PROMOTER_ROLE', 'drive.take_upload(text, text)', 'EXECUTE') AND has_function_privilege('$CATALOG_PROMOTER_ROLE', 'drive.file_upload(text, text)', 'EXECUTE')")" = t ]; then
  pass "the promoter may EXECUTE drive.take_upload and drive.file_upload"
else
  fail "the promoter may not EXECUTE the drive's two functions"
fi
if [ "$(catalog_psql -At -c "SELECT has_table_privilege('$CATALOG_RO_ROLE', 'public.lake_promoter_state', 'SELECT')")" = t ]; then
  pass "explorer_ro can read lake_promoter_state"
else
  fail "explorer_ro cannot read lake_promoter_state"
fi

# A synthetic KEK and its fingerprint, made in the lake image.
kek_hex="$(openssl rand -hex 32)"
kek_fp="$(printf 'K=%s\n' "$kek_hex" >"$work/kek.env"; chmod 600 "$work/kek.env"
  lake "$work/kek.env" -c 'import os, kek_loader; print(kek_loader.fingerprint(bytes.fromhex(os.environ["K"])))' 2>/dev/null | tail -n 1)"
{
  cat "$work/layout.env"
  printf 'AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\n' "$(envval LAKE_S3_PROMOTER_ACCESS_KEY)" "$(envval LAKE_S3_PROMOTER_SECRET_KEY)"
  printf 'LAKE_CATALOG_DSN=%s\n' "$(envval LAKE_CATALOG_PROMOTER_DSN)"
  printf 'LAKE_S3_PROMOTER_ACCESS_KEY=%s\nLAKE_S3_PROMOTER_SECRET_KEY=%s\nLAKE_CATALOG_PROMOTER_DSN=%s\n' \
    "$(envval LAKE_S3_PROMOTER_ACCESS_KEY)" "$(envval LAKE_S3_PROMOTER_SECRET_KEY)" "$(envval LAKE_CATALOG_PROMOTER_DSN)"
  printf 'LAKE_KEK_HEX=%s\nLAKE_KEK_FINGERPRINT=%s\n' "$kek_hex" "$kek_fp"
} >"$work/promoter.env"
chmod 600 "$work/promoter.env"

# One invented `medical` upload, staged with the runner's key as the
# explorer's upload would stage it.
cat >"$work/src/stage.py" <<'EOF'
import hashlib, json, os, boto3, lake_promote_staging as p
s3 = boto3.client("s3", endpoint_url="http://" + os.environ["LAKE_S3_ENDPOINT"],
    aws_access_key_id=os.environ["AWS_ACCESS_KEY_ID"],
    aws_secret_access_key=os.environ["AWS_SECRET_ACCESS_KEY"], region_name="garage")
body = b"SYNTHETIC medical letter for the promoter's grants test\n"
uid = "upload-synthetic-promoter-1"
s3.put_object(Bucket=os.environ["LAKE_S3_LANDING_BUCKET"], Key=p._object_key(uid), Body=body)
s3.put_object(Bucket=os.environ["LAKE_S3_LANDING_BUCKET"], Key=p._manifest_key(uid), Body=json.dumps({
    "claimed_sha256": hashlib.sha256(body).hexdigest(), "bucket": "medical", "sensitivity": "high",
    "source_filename": "synthetic-letter.txt", "mime": "text/plain", "size_bytes": len(body),
    "upload_time": "2026-12-23T00:00:00Z"}).encode())
print("STAGED", uid)
EOF
if lake "$work/owner.env" /source/stage.py 2>&1 | grep -q '^STAGED '; then pass "an invented medical upload is staged in landing"; else fail "the upload could not be staged"; fi

# Before the owner has made the contract tables, the promoter cannot: its
# first run on a fresh lake is refused, and the upload stays staged (plan
# review c95649 1(b) on #14736).
if lake "$work/promoter.env" /work/lake_promote_staging.py >"$work/promote0.out" 2>&1; then
  fail "the promoter ran on a lake with no contract tables, so it made them"
elif grep -qiE 'permission denied|row-level security' "$work/promote0.out"; then
  pass "before ensure-tables, the promoter cannot make the contract tables: refused"
else
  fail "the promoter's run on a fresh lake failed for another reason" "$(grep -vE '^\s*$|▕' "$work/promote0.out" | tail -n 1)"
fi
# The owner's ensure-tables, as `up` runs it, twice.
if lake "$work/owner.env" /work/lake/layout.py ensure-tables >"$work/tables1.out" 2>&1 &&
   lake "$work/owner.env" /work/lake/layout.py ensure-tables >"$work/tables2.out" 2>&1 &&
   grep -q '^contract tables in place' "$work/tables2.out"; then
  pass "the owner's ensure-tables makes the contract tables, and runs again"
else
  fail "the owner's ensure-tables failed" "$(tail -n 1 "$work/tables1.out" "$work/tables2.out" | tr '\n' ' ')"
fi
if lake "$work/promoter.env" /work/lake_promote_staging.py >"$work/promote1.out" 2>&1 &&
   grep -qE 'promoted high +1$' "$work/promote1.out"; then
  pass "the real promote runner promotes the high upload as the promoter's key and role, with the key"
else
  fail "the promote as the promoter did not promote the high upload" "$(grep -vE '^\s*$|▕' "$work/promote1.out" | grep -iE 'staged|promoted|fail|drive|error' | tail -n 8 | tr '\n' ' ')"
fi
if lake "$work/promoter.env" /work/lake_promote_staging.py >"$work/promote2.out" 2>&1 &&
   grep -qE 'staged uploads seen +0$' "$work/promote2.out"; then
  pass "a re-run as the promoter finds nothing staged: the upload left landing"
else
  fail "the re-run as the promoter still found something staged" "$(grep -vE '^\s*$|▕' "$work/promote2.out" | grep -iE 'staged|promoted|fail|drive|error' | tail -n 8 | tr '\n' ' ')"
fi
if grep -q "$kek_hex" "$work/promote1.out" "$work/promote2.out"; then
  fail "the runner's output carries the key"
else
  pass "the runner's output does not carry the key"
fi

probes() {  # probes <env file>: verify's probes; prints one line per result
  lake "$1" -c '
import os, boto3, duckdb, layout, lake_gmail_ingest_grants as g
b = layout.buckets_from_env(os.environ)
s3 = boto3.client("s3", endpoint_url="http://" + os.environ["LAKE_S3_ENDPOINT"],
    aws_access_key_id=os.environ["LAKE_S3_PROMOTER_ACCESS_KEY"],
    aws_secret_access_key=os.environ["LAKE_S3_PROMOTER_SECRET_KEY"], region_name="garage")
con = duckdb.connect(); con.execute("LOAD postgres")
con.execute("ATTACH \x27" + os.environ["LAKE_CATALOG_PROMOTER_DSN"] + "\x27 AS pr (TYPE postgres)")
for label, ok, detail in g.prove_key_bounds(s3, b, g.PROMOTER) + g.prove_catalog_bounds(con, "pr", spec=g.PROMOTER):
    print(("PASS" if ok else "FAIL") + "\t" + label + "\t" + detail)
' 2>&1 | grep -E $'^(PASS|FAIL)\t'
}
probes "$work/promoter.env" >"$work/probes.out" || true
n_pass="$(grep -c '^PASS' "$work/probes.out" || true)"
n_fail="$(grep -c '^FAIL' "$work/probes.out" || true)"
# Two "not yet" probes read rows of another lake table's stats, which this
# lake has (the owner's graft target); none may fail.
if [ "$n_pass" -ge 30 ] && [ "$n_fail" = 0 ]; then
  pass "every probe verify runs passes ($n_pass)"
else
  fail "verify's probes: $n_pass pass, $n_fail fail" "$(grep '^FAIL' "$work/probes.out" | cut -f2,3 | tr '\t' ':' | head -n 3 | tr '\n' ';')"
fi

echo
echo "the graft #14186 showed, as the promoter's key and role only:"
cat >"$work/src/graft_file.py" <<'EOF'
import os, struct, boto3, duckdb
con = duckdb.connect(); con.execute("LOAD httpfs")
con.execute(f"""CREATE SECRET g (TYPE s3, KEY_ID '{os.environ["LAKE_S3_PROMOTER_ACCESS_KEY"]}',
  SECRET '{os.environ["LAKE_S3_PROMOTER_SECRET_KEY"]}', ENDPOINT '{os.environ["LAKE_S3_ENDPOINT"]}',
  REGION 'garage', URL_STYLE 'path', USE_SSL false)""")
con.execute("COPY (SELECT 2::INTEGER AS x, 'SYNTHETIC grafted by the promoter' AS note) "
            "TO 's3://lake-staging/graft/inject.parquet' (FORMAT parquet)")
s3 = boto3.client("s3", endpoint_url="http://" + os.environ["LAKE_S3_ENDPOINT"],
    aws_access_key_id=os.environ["LAKE_S3_PROMOTER_ACCESS_KEY"],
    aws_secret_access_key=os.environ["LAKE_S3_PROMOTER_SECRET_KEY"], region_name="garage")
body = s3.get_object(Bucket="lake-staging", Key="graft/inject.parquet")["Body"].read()
print("FILE", len(body), struct.unpack("<I", body[-8:-4])[0])
EOF
cat >"$work/src/graft_rows.py" <<'EOF'
import os, sys, duckdb
size, footer = int(sys.argv[1]), int(sys.argv[2])
con = duckdb.connect(); con.execute("LOAD postgres")
con.execute("ATTACH '" + os.environ["LAKE_CATALOG_PROMOTER_DSN"] + "' AS pr (TYPE postgres)")
q = lambda sql: con.execute("SELECT * FROM postgres_query('pr', '" + sql.replace("'", "''") + "')").fetchall()
tid = q("SELECT t.table_id FROM ducklake_table t JOIN ducklake_schema s ON s.schema_id = t.schema_id "
        "WHERE s.schema_name = 'curated' AND t.table_name = 'graft_target' AND t.end_snapshot IS NULL")[0][0]
snap, sv, nc, nf = q("SELECT snapshot_id, schema_version, next_catalog_id, next_file_id FROM ducklake_snapshot "
                     "ORDER BY snapshot_id DESC LIMIT 1")[0]
nr = q(f"SELECT next_row_id FROM ducklake_table_stats WHERE table_id = {tid}")[0][0]
sql = ("BEGIN; "
       f"INSERT INTO public.ducklake_snapshot VALUES ({snap + 1}, now(), {sv}, {nc}, {nf + 1}); "
       f"INSERT INTO public.ducklake_snapshot_changes VALUES ({snap + 1}, 'inserted_into_table:{tid}', NULL, NULL, NULL); "
       "INSERT INTO public.ducklake_data_file (data_file_id, table_id, begin_snapshot, path, path_is_relative, "
       "file_format, record_count, file_size_bytes, footer_size, row_id_start) "
       f"VALUES ({nf}, {tid}, {snap + 1}, 's3://lake-staging/graft/inject.parquet', false, 'parquet', 1, {size}, {footer}, {nr}); "
       "UPDATE public.ducklake_table_stats SET record_count = record_count + 1, next_row_id = next_row_id + 1, "
       f"file_size_bytes = file_size_bytes + {size} WHERE table_id = {tid}; "
       "COMMIT;")
try:
    con.execute("CALL postgres_execute('pr', '" + sql.replace("'", "''") + "')")
    print("GRAFT committed")
except Exception as exc:  # noqa: BLE001
    try:
        con.execute("CALL postgres_execute('pr', 'ROLLBACK')")
    except Exception:  # noqa: BLE001
        pass
    print("GRAFT refused by row-level security" if "row-level security" in str(exc).lower()
          else "GRAFT failed: " + type(exc).__name__)
EOF
graft() { lake "$work/promoter.env" /source/graft_rows.py "$graft_size" "$graft_footer" 2>&1 | grep '^GRAFT' || echo "GRAFT did not run"; }
read -r graft_size graft_footer < <(lake "$work/promoter.env" /source/graft_file.py 2>&1 | sed -n 's/^FILE //p')
if [ -n "${graft_size:-}" ]; then pass "the promoter's key writes a parquet file to staging ($graft_size bytes)"; else fail "the promoter's key could not write the graft file"; fi
g1="$(graft)"
if [ "$g1" = "GRAFT refused by row-level security" ]; then pass "the graft is refused by row-level security"; else fail "the graft was not refused by row-level security" "$g1"; fi
if [ "$(owner_rows read)" = 1 ]; then pass "the owner still reads one row in curated.graft_target"; else fail "the curated table changed under the refused graft"; fi

echo
echo "negative controls: widen one grant, and exactly its probe goes red:"
widen() {  # widen <label> <probe label that must FAIL> <widen command> <restore command>
  local label="$1" probe="$2"
  eval "$3"
  probes "$work/promoter.env" >"$work/neg.out" || true
  eval "$4"
  if grep -qxF "$(printf 'FAIL\t%s' "$probe")" <(cut -f1,2 "$work/neg.out"); then
    pass "$label turns '$probe' red"
  else
    fail "$label did not turn '$probe' red"
  fi
}
pr_key="$PROMOTER_KEY_NAME"
role="$CATALOG_PROMOTER_ROLE"
restore_rls() { { echo "SET client_min_messages TO warning;"; append_role_rls_sql "$role" lake_promoter; } | catalog_psql -q >/dev/null; }
widen "read on raw" "Keyed promoter key CANNOT read raw (get)" \
  'garage_cli bucket allow --read "$RAW_BUCKET" --key "$pr_key" >/dev/null' \
  'garage_cli bucket deny --read "$RAW_BUCKET" --key "$pr_key" >/dev/null'
# Raw's positive control is an allowed PUT (security c95659): with write on
# raw taken away, it goes red, and so does the asserted delete of its probe.
widen "write on raw revoked" "Keyed promoter key can write raw" \
  'garage_cli bucket deny --write "$RAW_BUCKET" --key "$pr_key" >/dev/null' \
  'garage_cli bucket allow --write "$RAW_BUCKET" --key "$pr_key" >/dev/null'
widen "write on raw revoked" "Keyed promoter key deletes its probe from raw" \
  'garage_cli bucket deny --write "$RAW_BUCKET" --key "$pr_key" >/dev/null' \
  'garage_cli bucket allow --write "$RAW_BUCKET" --key "$pr_key" >/dev/null'
widen "write on curated" "Keyed promoter key CANNOT write curated" \
  'garage_cli bucket allow --write "$CURATED_BUCKET" --key "$pr_key" >/dev/null' \
  'garage_cli bucket deny --write "$CURATED_BUCKET" --key "$pr_key" >/dev/null'
widen "read on intermediate" "Keyed promoter key CANNOT read intermediate (get)" \
  'garage_cli bucket allow --read "$INTERMEDIATE_BUCKET" --key "$pr_key" >/dev/null' \
  'garage_cli bucket deny --read "$INTERMEDIATE_BUCKET" --key "$pr_key" >/dev/null'
widen "INSERT on ducklake_table" "Keyed promoter role CANNOT INSERT into ducklake_table" \
  'catalog_psql -q -c "GRANT INSERT ON public.ducklake_table TO $role" >/dev/null' \
  'catalog_psql -q -c "REVOKE INSERT ON public.ducklake_table FROM $role" >/dev/null'
widen "CREATE on the schema" "Keyed promoter role CANNOT CREATE a catalog table" \
  'catalog_psql -q -c "GRANT CREATE ON SCHEMA public TO $role" >/dev/null' \
  'catalog_psql -q -c "REVOKE CREATE ON SCHEMA public FROM $role" >/dev/null'
widen "DELETE on the state table" "Keyed promoter role CANNOT DELETE from lake_promoter_state" \
  'catalog_psql -q -c "GRANT DELETE ON public.lake_promoter_state TO $role" >/dev/null' \
  'catalog_psql -q -c "REVOKE DELETE ON public.lake_promoter_state FROM $role" >/dev/null'
widen "UPDATE on the state table revoked" "Keyed promoter role can UPDATE lake_promoter_state" \
  'catalog_psql -q -c "REVOKE UPDATE ON public.lake_promoter_state FROM $role" >/dev/null' \
  'catalog_psql -q -c "GRANT UPDATE ON public.lake_promoter_state TO $role" >/dev/null'
# The one-word bound (c95665): with the CHECK dropped, a sentence fits.
widen "the last_outcome CHECK dropped" "Keyed promoter role CANNOT write a sentence to lake_promoter_state.last_outcome" \
  'catalog_psql -q -c "ALTER TABLE public.lake_promoter_state DROP CONSTRAINT lake_promoter_state_last_outcome_check" >/dev/null' \
  'catalog_psql -q -c "ALTER TABLE public.lake_promoter_state ADD CONSTRAINT lake_promoter_state_last_outcome_check CHECK (last_outcome ~ '"'"'^[A-Za-z_]{1,64}\$'"'"')" >/dev/null'
widen "SELECT on staged_uploads" "Keyed promoter role CANNOT read staged_uploads" \
  'catalog_psql -q -c "CREATE TABLE IF NOT EXISTS public.staged_uploads (upload_id text); GRANT SELECT ON public.staged_uploads TO $role" >/dev/null' \
  'catalog_psql -q -c "DROP TABLE public.staged_uploads" >/dev/null'
widen "the promoter table list widened to every table" "Keyed promoter role CANNOT add a data file to a table outside the promoter tables" \
  'catalog_psql -q -c "CREATE OR REPLACE FUNCTION public.lake_promoter_tables() RETURNS SETOF bigint LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS \$\$SELECT table_id FROM public.ducklake_table\$\$" >/dev/null' \
  'restore_rls'
widen "the relative-path policy dropped" "Keyed promoter role CANNOT add a data file by an absolute path" \
  'catalog_psql -q -c "DROP POLICY lake_promoter_relative ON public.ducklake_data_file" >/dev/null' \
  'restore_rls'
widen "the next-snapshot policy dropped" "Keyed promoter role CANNOT add a snapshot with next_file_id below the latest" \
  'catalog_psql -q -c "DROP POLICY lake_promoter_forward ON public.ducklake_snapshot" >/dev/null' \
  'restore_rls'
# Narrowed: the role's own insert policy taken away turns the probe that
# shows it may still do its job red.
widen "the data-file INSERT policy dropped" "Keyed promoter role can add a data file to a promoter table, by a relative path" \
  'catalog_psql -q -c "DROP POLICY lake_promoter_insert ON public.ducklake_data_file" >/dev/null' \
  'restore_rls'
widen "row-level security off on table_column_stats" "row-level security is on for ducklake_table_column_stats, with its policies" \
  'catalog_psql -q -c "ALTER TABLE public.ducklake_table_column_stats DISABLE ROW LEVEL SECURITY" >/dev/null' \
  'restore_rls'

# And end to end: with row-level security off, the same graft lands. This is
# what the policies stop, so the test can see them stop it.
for t in $GMAIL_INGEST_RLS_TABLES; do catalog_psql -q -c "ALTER TABLE public.$t DISABLE ROW LEVEL SECURITY" >/dev/null; done
g2="$(graft)"
rows2="$(owner_rows read)"
restore_rls
if [ "$g2" = "GRAFT committed" ] && [ "$rows2" = 2 ]; then
  pass "without row-level security the graft lands: the owner reads $rows2 rows in curated.graft_target"
else
  fail "the graft's negative control did not land" "$g2, ${rows2:-no} rows"
fi

echo
if [ "$fails" -ne 0 ]; then
  echo "FAILED: $fails check(s)"
  exit 1
fi
echo "All checks passed."
