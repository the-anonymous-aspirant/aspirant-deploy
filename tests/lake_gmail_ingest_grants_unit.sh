#!/usr/bin/env bash
#
# Test surface for the Gmail key holder's grants (system_3 #14169, #14104-B1;
# security c83518 condition 3 on #12990): its Garage key and its catalog role,
# as lake-skeleton.sh's `up` makes them and as verify proves them
# (scripts/lake_gmail_ingest_grants.py).
#
#   1. static checks, on the host, no docker: the grant lists in the bootstrap
#      and in the probes agree; `up` runs the role's bootstrap after
#      ensure-schemas; the key's grants are write on raw, read-write on staging
#      and denied elsewhere; only verify's service is handed the credentials.
#
#   2. against a REAL Garage and a REAL Postgres, both throwaway, on a network
#      of this script's own. lake-skeleton.sh's own bootstrap_garage and
#      bootstrap_gmail_ingest_role run against them (each twice: they are
#      idempotent). The owner makes the lake's two contract tables, as the live
#      lake has them. Then, as the holder's key and role only:
#        - the real ingest runner loads a manifest of invented records, and a
#          re-run skips them all, which proves the read of staging;
#        - every probe verify runs passes;
#        - the runner refuses a manifest whose contract would need a new
#          table, because creating one is the owner's.
#      Then the negative controls, one grant widened at a time: each must turn
#      exactly the probe that names it red.
#
# Every record and name is invented. Keys and passwords are per-run, handed to
# containers by --env-file only, and removed with the run. Nothing here reaches
# the real lake.
#
# Usage: ./tests/lake_gmail_ingest_grants_unit.sh
#   Requires docker for suite 2, and the images docker-compose.lake-skeleton.yml
#   pins for garage and catalog, plus aspirant-lake-duckdb:local.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
REPO="$PWD"
SKEL=scripts/lake-skeleton.sh
COMPOSE=docker-compose.lake-skeleton.yml
PROBES=scripts/lake_gmail_ingest_grants.py
fails=0
pass() { echo "  [PASS] $1"; }
fail() { echo "  [FAIL] $1${2:+ — $2}"; fails=$((fails + 1)); }

echo "static: the bootstrap and the probes name the same append grants:"
skel_ins="$(sed -n 's/^GMAIL_INGEST_INSERT_TABLES="\(.*\)"$/\1/p' "$SKEL")"
skel_upd="$(sed -n 's/^GMAIL_INGEST_UPDATE_TABLES="\(.*\)"$/\1/p' "$SKEL")"
py_ins="$(python3 -c "import sys; sys.path.insert(0, 'scripts'); import lake_gmail_ingest_grants as g; print(' '.join(g.APPEND_INSERT_TABLES))")"
py_upd="$(python3 -c "import sys; sys.path.insert(0, 'scripts'); import lake_gmail_ingest_grants as g; print(' '.join(g.APPEND_UPDATE_TABLES))")"
if [ -n "$skel_ins" ] && [ "$skel_ins" = "$py_ins" ]; then pass "INSERT tables agree ($skel_ins)"; else fail "INSERT tables differ" "$skel_ins | $py_ins"; fi
if [ -n "$skel_upd" ] && [ "$skel_upd" = "$py_upd" ]; then pass "UPDATE tables agree ($skel_upd)"; else fail "UPDATE tables differ" "$skel_upd | $py_upd"; fi

fn="$(sed -n '/^bootstrap_gmail_ingest_role() {/,/^}/p' "$SKEL")"
grants="$(printf '%s\n' "$fn" | grep -E '^GRANT ' | sort | tr '\n' '|')"
want='GRANT CONNECT ON DATABASE lake_catalog_skeleton TO $CATALOG_GMAIL_INGEST_ROLE;|GRANT INSERT ON $inserts TO $CATALOG_GMAIL_INGEST_ROLE;|GRANT UPDATE ON $updates TO $CATALOG_GMAIL_INGEST_ROLE;|GRANT USAGE ON SCHEMA public TO $CATALOG_GMAIL_INGEST_ROLE;|'
if [ "$grants" = "$want" ]; then pass "grants: CONNECT, USAGE, INSERT and UPDATE on the named tables"; else fail "unexpected grants" "$grants"; fi
if printf '%s\n' "$fn" | grep -q "EXECUTE format('GRANT SELECT ON public.%I TO \$CATALOG_GMAIL_INGEST_ROLE', t);" &&
   printf '%s\n' "$fn" | grep -q "tablename LIKE 'ducklake\\\\_%'"; then
  pass "SELECT is granted on the ducklake_ tables only"
else
  fail "the SELECT grant is not limited to the ducklake_ tables"
fi
if printf '%s\n' "$fn" | grep -q 'REVOKE ALL ON ALL TABLES IN SCHEMA public FROM \$CATALOG_GMAIL_INGEST_ROLE;'; then
  pass "every other table privilege is revoked on each run"
else
  fail "the bootstrap does not revoke the role's other table privileges"
fi
up_body="$(sed -n '/^  up)$/,/^    ;;$/p' "$SKEL")"
if printf '%s\n' "$up_body" | grep -A3 'layout.py ensure-schemas$' | grep -q '^    bootstrap_gmail_ingest_role$'; then
  pass "'up' runs the role's bootstrap right after ensure-schemas"
else
  fail "'up' does not run the role's bootstrap after ensure-schemas"
fi

gfn="$(sed -n '/^bootstrap_garage() {/,/^}/p' "$SKEL")"
holder="$(printf '%s\n' "$gfn" | grep -E 'bucket (allow|deny) .*GMAIL_HOLDER_KEY_NAME' | sed 's/ *>.*//; s/^ *//' | tr '\n' '|')"
want='garage_cli bucket allow --write "$RAW_BUCKET" --key "$GMAIL_HOLDER_KEY_NAME"|garage_cli bucket deny --read "$RAW_BUCKET" --key "$GMAIL_HOLDER_KEY_NAME"|garage_cli bucket allow --read --write "$STAGING_LAYER_BUCKET" --key "$GMAIL_HOLDER_KEY_NAME"|garage_cli bucket deny --read --write "$b" --key "$GMAIL_HOLDER_KEY_NAME"|'
if [ "$holder" = "$want" ]; then pass "the key: write on raw, read-write on staging, deny on the rest"; else fail "unexpected key grants" "$holder"; fi
if printf '%s\n' "$gfn" | grep -q 'for b in "$LANDING_BUCKET" "$INTERMEDIATE_BUCKET" "$CURATED_BUCKET"; do'; then
  pass "the deny loop covers landing, intermediate and curated"
else
  fail "the deny loop does not cover landing, intermediate and curated"
fi

holder_svcs="$(awk '/^  [a-z-]+:$/ { svc = $1 } /LAKE_S3_GMAIL_HOLDER_|LAKE_CATALOG_GMAIL_INGEST_/ { print svc }' "$COMPOSE" | sort -u | tr '\n' ' ')"
if [ "$holder_svcs" = "duckdb: " ]; then
  pass "only the duckdb service (verify's) is handed the holder's credentials"
else
  fail "the holder's credentials reach other services" "$holder_svcs"
fi

echo
echo "suite 2: the grants against a real Garage and a real Postgres:"
if ! command -v docker >/dev/null 2>&1; then
  echo "[FAIL] docker not available; the grant proofs need a real Garage and Postgres" >&2
  exit 1
fi
GARAGE_IMAGE="$(sed -n 's/^    image: \(.*garage:.*\)$/\1/p' "$COMPOSE" | head -n 1)"
CATALOG_IMAGE="$(sed -n 's/^    image: \(.*lake-catalog-postgres:.*\)$/\1/p' "$COMPOSE" | head -n 1)"
# The pinned images are ghcr mirrors that CI's token cannot pull. Where the
# mirror is neither present nor pullable, use its public upstream instead:
# the garage mirror has dxflrs/garage:v2.3.0's layers exactly, and the
# catalog mirror is a stock postgres:16-alpine. Grants behave the same
# across 16.x. Each upstream is named by digest as well as tag, read from the
# registry on 2026-12-13, so a moved tag cannot change what a run tests
# (system_3 #14198).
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
EXT_DIR="${LAKE_DUCKDB_EXT_DIR:-$HOME/.duckdb/extensions}"
run="ggt-$(openssl rand -hex 4)"
work="$(mktemp -d)"
chmod 700 "$work"
cleanup() {
  docker rm -f "$run-garage" "$run-pg" >/dev/null 2>&1 || true
  docker network rm "$run" >/dev/null 2>&1 || true
  # Garage writes its blocks as its own uid; a container clears them.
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
eval "$(grep -E '^(KEY_NAME|RO_KEY_NAME|STAGING_KEY_NAME|LISTER_KEY_NAME|GMAIL_HOLDER_KEY_NAME|CATALOG_GMAIL_INGEST_ROLE|GMAIL_INGEST_INSERT_TABLES|GMAIL_INGEST_UPDATE_TABLES)=' "$SKEL")"
garage_cli() { docker exec -e GARAGE_CONFIG_FILE=/etc/garage/garage.toml "$run-garage" /garage "$@"; }
catalog_psql() { docker exec -i "$run-pg" psql -v ON_ERROR_STOP=1 -U ducklake -d lake_catalog_skeleton "$@"; }
env_set() { sed -i "/^$1=/d" "$ENV_FILE"; printf '%s=%s\n' "$1" "$2" >>"$ENV_FILE"; }
eval "$gfn"
eval "$fn"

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

# What `up` has done before the role's bootstrap: the owner's ATTACH (here,
# the ingest's own contract tables, which the live lake holds).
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
    -e PYTHONPATH=/work:/work/kek:/work/lake \
    -v "$REPO/scripts:/work:ro" -v "$work/src:/source:ro" \
    -v "$EXT_DIR:/root/.duckdb/extensions:ro" \
    --entrypoint python "$LAKE_IMAGE" "$@"
}
mkdir -p "$work/src"
if lake "$work/owner.env" -c '
import os, lake_ingest, layout
b = layout.buckets_from_env(os.environ)
con = lake_ingest._connect_lake(b["staging"], os.environ["LAKE_S3_ENDPOINT"], os.environ["LAKE_S3_REGION"], os.environ["LAKE_CATALOG_DSN"])
lake_ingest.DuckDBCatalogStore(con).ensure_tables()
' >"$work/owner.out" 2>&1; then
  pass "the owner makes the lake's contract tables"
else
  fail "the owner could not make the contract tables" "$(tail -n 1 "$work/owner.out")"
fi

# Run as `up` runs it: plain statements under set -e, from an env file with
# no line for the role yet, as on the cell. Inside an `if`, bash would ignore
# set -e, and an unguarded `grep | cut` read would pass here but stop `up`
# with no message (system_3 #14194).
set +e
( set -e; bootstrap_gmail_ingest_role; bootstrap_gmail_ingest_role; echo "the up-like run reached its end" ) >"$work/up_like.out" 2>&1
up_rc=$?
set -e
if [ "$up_rc" = 0 ] && [ "$(tail -n 1 "$work/up_like.out")" = "the up-like run reached its end" ]; then
  pass "bootstrap_gmail_ingest_role runs, and runs again, as 'up' runs it, from an env file with no line for it"
else
  fail "bootstrap_gmail_ingest_role stopped a set -e run" "rc=$up_rc: $(tail -n 3 "$work/up_like.out" | tr '\n' ' ')"
fi
for k in LAKE_S3_GMAIL_HOLDER_ACCESS_KEY LAKE_S3_GMAIL_HOLDER_SECRET_KEY LAKE_CATALOG_GMAIL_INGEST_PASSWORD LAKE_CATALOG_GMAIL_INGEST_DSN; do
  v="$(envval "$k")"
  if [ -n "$v" ] && [ "$v" != pending ]; then pass "$k is written"; else fail "$k is not written"; fi
done

{
  cat "$work/layout.env"
  printf 'AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\n' "$(envval LAKE_S3_GMAIL_HOLDER_ACCESS_KEY)" "$(envval LAKE_S3_GMAIL_HOLDER_SECRET_KEY)"
  printf 'LAKE_CATALOG_DSN=%s\n' "$(envval LAKE_CATALOG_GMAIL_INGEST_DSN)"
  printf 'LAKE_S3_GMAIL_HOLDER_ACCESS_KEY=%s\nLAKE_S3_GMAIL_HOLDER_SECRET_KEY=%s\nLAKE_CATALOG_GMAIL_INGEST_DSN=%s\n' \
    "$(envval LAKE_S3_GMAIL_HOLDER_ACCESS_KEY)" "$(envval LAKE_S3_GMAIL_HOLDER_SECRET_KEY)" "$(envval LAKE_CATALOG_GMAIL_INGEST_DSN)"
} >"$work/holder.env"
chmod 600 "$work/holder.env"

# Invented records, `normal`, so the runner needs no key.
printf 'SYNTHETIC holder probe one\n' >"$work/src/one.txt"
printf 'SYNTHETIC holder probe two\n' >"$work/src/two.txt"
cat >"$work/src/manifest.json" <<'EOF'
{"dataset_id": "synthetic-holder-probe", "source": "synthetic",
 "records": [{"path": "one.txt", "sensitivity": "normal"}, {"path": "two.txt", "sensitivity": "normal"}]}
EOF

if lake "$work/holder.env" /work/lake_ingest.py /source/manifest.json >"$work/ingest1.out" 2>&1; then
  if grep -qE 'written normal +2$' "$work/ingest1.out"; then
    pass "the real ingest runner loads two records as the holder's key and role, into an empty table"
  else
    fail "the ingest as the holder did not write two records" "$(grep -E 'written|skipped' "$work/ingest1.out" | tr '\n' ' ')"
  fi
else
  fail "the ingest as the holder failed" "$(grep -vE '^\s*$|▕' "$work/ingest1.out" | tail -n 2 | tr '\n' ' ')"
fi
if lake "$work/holder.env" /work/lake_ingest.py /source/manifest.json >"$work/ingest2.out" 2>&1 &&
   grep -qiE 'skipped[^0-9]*2|"skipped": 2' "$work/ingest2.out"; then
  pass "a re-run as the holder skips both, so it reads staging"
else
  fail "the re-run as the holder did not skip both" "$(grep -vE '^\s*$|▕' "$work/ingest2.out" | tail -n 2 | tr '\n' ' ')"
fi

probes() {  # probes <env file>: verify's probes; prints one line per result
  lake "$1" -c '
import os, boto3, duckdb, layout, lake_gmail_ingest_grants as g
b = layout.buckets_from_env(os.environ)
s3 = boto3.client("s3", endpoint_url="http://" + os.environ["LAKE_S3_ENDPOINT"],
    aws_access_key_id=os.environ["LAKE_S3_GMAIL_HOLDER_ACCESS_KEY"],
    aws_secret_access_key=os.environ["LAKE_S3_GMAIL_HOLDER_SECRET_KEY"], region_name="garage")
con = duckdb.connect(); con.execute("LOAD postgres")
con.execute("ATTACH \x27" + os.environ["LAKE_CATALOG_GMAIL_INGEST_DSN"] + "\x27 AS gh (TYPE postgres)")
for label, ok, detail in g.prove_key_bounds(s3, b) + g.prove_catalog_bounds(con, "gh"):
    print(("PASS" if ok else "FAIL") + "\t" + label + "\t" + detail)
' 2>&1 | grep -E $'^(PASS|FAIL)\t'
}
probes "$work/holder.env" >"$work/probes.out" || true
n_pass="$(grep -c '^PASS' "$work/probes.out" || true)"
n_fail="$(grep -c '^FAIL' "$work/probes.out" || true)"
if [ "$n_pass" -ge 30 ] && [ "$n_fail" = 0 ]; then
  pass "every probe verify runs passes ($n_pass)"
else
  fail "verify's probes: $n_pass pass, $n_fail fail" "$(grep '^FAIL' "$work/probes.out" | cut -f2 | head -n 3 | tr '\n' ';')"
fi

# Creating a table is the owner's: an ingest whose contract would need a new
# one is refused. ingest_runs is dropped (as the owner) for this, then made again.
lake "$work/owner.env" -c '
import os, lake_ingest, layout
b = layout.buckets_from_env(os.environ)
con = lake_ingest._connect_lake(b["staging"], os.environ["LAKE_S3_ENDPOINT"], os.environ["LAKE_S3_REGION"], os.environ["LAKE_CATALOG_DSN"])
con.execute("ALTER TABLE ingest_runs RENAME TO ingest_runs_aside")
' >/dev/null 2>&1
printf 'SYNTHETIC holder probe three\n' >"$work/src/three.txt"
cat >"$work/src/manifest3.json" <<'EOF'
{"dataset_id": "synthetic-holder-probe", "source": "synthetic",
 "records": [{"path": "three.txt", "sensitivity": "normal"}]}
EOF
if lake "$work/holder.env" /work/lake_ingest.py /source/manifest3.json >"$work/ingest3.out" 2>&1; then
  fail "the holder CREATED a lake table"
elif grep -qE 'permission denied for table ducklake_(table|column|schema)([^_a-z]|$)' "$work/ingest3.out"; then
  pass "the holder cannot create a lake table (refused on $(grep -oE 'permission denied for table ducklake_(table|column|schema)([^_a-z]|$)' "$work/ingest3.out" | head -n 1 | sed 's/.*table //; s/[^a-z_]*$//'))"
else
  fail "the holder's create failed for another reason" "$(grep -vE '^\s*$|▕' "$work/ingest3.out" | tail -n 1)"
fi
lake "$work/owner.env" -c '
import os, lake_ingest, layout
b = layout.buckets_from_env(os.environ)
con = lake_ingest._connect_lake(b["staging"], os.environ["LAKE_S3_ENDPOINT"], os.environ["LAKE_S3_REGION"], os.environ["LAKE_CATALOG_DSN"])
con.execute("ALTER TABLE ingest_runs_aside RENAME TO ingest_runs")
' >/dev/null 2>&1

echo
echo "negative controls: widen one grant, and exactly its probe goes red:"
widen() {  # widen <label> <probe label that must FAIL> <widen command> <restore command>
  local label="$1" probe="$2"
  eval "$3"
  probes "$work/holder.env" >"$work/neg.out" || true
  eval "$4"
  if grep -qxF "$(printf 'FAIL\t%s' "$probe")" <(cut -f1,2 "$work/neg.out"); then
    pass "$label turns '$probe' red"
  else
    fail "$label did not turn '$probe' red"
  fi
}
gh_key="$GMAIL_HOLDER_KEY_NAME"
widen "read on raw" "Gmail holder key CANNOT read raw (get)" \
  'garage_cli bucket allow --read "$RAW_BUCKET" --key "$gh_key" >/dev/null' \
  'garage_cli bucket deny --read "$RAW_BUCKET" --key "$gh_key" >/dev/null'
widen "write on curated" "Gmail holder key CANNOT write curated" \
  'garage_cli bucket allow --write "$CURATED_BUCKET" --key "$gh_key" >/dev/null' \
  'garage_cli bucket deny --write "$CURATED_BUCKET" --key "$gh_key" >/dev/null'
widen "INSERT on ducklake_table" "Gmail holder role CANNOT INSERT into ducklake_table" \
  'catalog_psql -q -c "GRANT INSERT ON public.ducklake_table TO $CATALOG_GMAIL_INGEST_ROLE" >/dev/null' \
  'catalog_psql -q -c "REVOKE INSERT ON public.ducklake_table FROM $CATALOG_GMAIL_INGEST_ROLE" >/dev/null'
widen "CREATE on the schema" "Gmail holder role CANNOT CREATE a catalog table" \
  'catalog_psql -q -c "GRANT CREATE ON SCHEMA public TO $CATALOG_GMAIL_INGEST_ROLE" >/dev/null' \
  'catalog_psql -q -c "REVOKE CREATE ON SCHEMA public FROM $CATALOG_GMAIL_INGEST_ROLE" >/dev/null'
widen "DELETE on ducklake_snapshot" "Gmail holder role CANNOT DELETE from ducklake_snapshot" \
  'catalog_psql -q -c "GRANT DELETE ON public.ducklake_snapshot TO $CATALOG_GMAIL_INGEST_ROLE" >/dev/null' \
  'catalog_psql -q -c "REVOKE DELETE ON public.ducklake_snapshot FROM $CATALOG_GMAIL_INGEST_ROLE" >/dev/null'
# And narrowed: without UPDATE on the stats tables, the append probe goes red.
widen "UPDATE on ducklake_table_stats revoked" "Gmail holder role can UPDATE ducklake_table_stats" \
  'catalog_psql -q -c "REVOKE UPDATE ON public.ducklake_table_stats FROM $CATALOG_GMAIL_INGEST_ROLE" >/dev/null' \
  'catalog_psql -q -c "GRANT UPDATE ON public.ducklake_table_stats TO $CATALOG_GMAIL_INGEST_ROLE" >/dev/null'

echo
if [ "$fails" -ne 0 ]; then
  echo "FAILED: $fails check(s)"
  exit 1
fi
echo "All checks passed."
