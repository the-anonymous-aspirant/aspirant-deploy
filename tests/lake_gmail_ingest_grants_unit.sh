#!/usr/bin/env bash
#
# Test surface for the Gmail key holder's grants (system_3 #14169, #14104-B1;
# security c83518 condition 3 on #12990): its Garage key and its catalog role,
# as lake-skeleton.sh's `up` makes them and as verify proves them
# (scripts/lake_gmail_ingest_grants.py).
#
#   1. static checks, on the host, no docker: the grant lists, and the
#      row-security tables and Gmail tables, in the bootstrap and in the probes
#      agree; the row-level security is in the bootstrap, not FORCEd, and its
#      function pins its search_path; `up` runs the role's bootstrap after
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
#      Then the #14186 graft, attempted end to end (#14215): the holder's own
#      staging file, added by its role to the owner's curated table, must be
#      refused by row-level security, and the role must still read every row.
#      Then the negative controls, one grant or policy widened at a time: each
#      must turn exactly the probe that names it red. Last, with row-level
#      security off, the same graft must land.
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
skel_rls="$(sed -n 's/^GMAIL_INGEST_RLS_TABLES="\(.*\)"$/\1/p' "$SKEL")"
skel_lake="$(sed -n 's/^GMAIL_INGEST_LAKE_TABLES="\(.*\)"$/\1/p' "$SKEL")"
py_rls="$(python3 -c "import sys; sys.path.insert(0, 'scripts'); import lake_gmail_ingest_grants as g; print(' '.join(g.RLS_TABLES))")"
py_lake="$(python3 -c "import sys; sys.path.insert(0, 'scripts'); import lake_gmail_ingest_grants as g; print(' '.join(g.GMAIL_LAKE_TABLES))")"
if [ -n "$skel_rls" ] && [ "$skel_rls" = "$py_rls" ]; then pass "row-security tables agree ($skel_rls)"; else fail "row-security tables differ" "$skel_rls | $py_rls"; fi
if [ -n "$skel_lake" ] && [ "$skel_lake" = "$py_lake" ]; then pass "the Gmail lake tables agree ($skel_lake)"; else fail "the Gmail lake tables differ" "$skel_lake | $py_lake"; fi
skel_step="$(sed -n 's/^GMAIL_INGEST_FILE_ID_STEP=\([0-9]*\)$/\1/p' "$SKEL")"
py_step="$(python3 -c "import sys; sys.path.insert(0, 'scripts'); import lake_gmail_ingest_grants as g; print(g.FILE_ID_STEP)")"
if [ -n "$skel_step" ] && [ "$skel_step" = "$py_step" ]; then pass "the snapshot file-id bound agrees ($skel_step)"; else fail "the snapshot file-id bound differs" "$skel_step | $py_step"; fi
# Since #14736 the role's SQL and bootstrap are the shared append-only ones
# (append_role_rls_sql, bootstrap_append_role), called with the Gmail role and
# the prefix gmail_ingest; tests/lake_promoter_grants_unit.sh pins that the
# Gmail render is byte-identical to the one before.
rls_fn="$(sed -n '/^append_role_rls_sql() {/,/^}/p; /^gmail_ingest_rls_sql() {/,/^}/p' "$SKEL")"
if [ -n "$rls_fn" ] && sed -n '/^bootstrap_append_role() {/,/^}/p' "$SKEL" | grep -qx '\$(append_role_rls_sql "\$role" "\$prefix")' &&
   sed -n '/^bootstrap_gmail_ingest_role() {/,/^}/p' "$SKEL" | grep -q 'bootstrap_append_role "\$CATALOG_GMAIL_INGEST_ROLE" gmail_ingest \\$' &&
   printf '%s\n' "$rls_fn" | grep -q 'append_role_rls_sql "\$CATALOG_GMAIL_INGEST_ROLE" gmail_ingest$'; then
  pass "the role's bootstrap carries the row-level security"
else
  fail "the role's bootstrap does not carry the row-level security"
fi
if printf '%s\n' "$rls_fn" | grep -q 'FORCE ROW LEVEL'; then
  fail "row-level security is FORCEd, so it would bind the tables' owner too"
else
  pass "row-level security is not FORCEd: the owner's writes are untouched"
fi
if printf '%s\n' "$rls_fn" | grep -q 'SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp$' &&
   printf '%s\n' "$rls_fn" | grep -qF 'REVOKE ALL ON FUNCTION public.${prefix}_tables() FROM PUBLIC;'; then
  pass "the table function pins its search_path and is not executable by PUBLIC"
else
  fail "the table function's search_path or EXECUTE grant is not as reviewed"
fi

fn="$(sed -n '/^bootstrap_append_role() {/,/^}/p; /^bootstrap_gmail_ingest_role() {/,/^}/p' "$SKEL")"
grants="$(printf '%s\n' "$fn" | grep -E '^GRANT ' | sort | tr '\n' '|')"
want='GRANT CONNECT ON DATABASE lake_catalog_skeleton TO $role;|GRANT INSERT ON $inserts TO $role;|GRANT UPDATE ON $updates TO $role;|GRANT USAGE ON SCHEMA public TO $role;|'
if [ "$grants" = "$want" ]; then pass "grants: CONNECT, USAGE, INSERT and UPDATE on the named tables"; else fail "unexpected grants" "$grants"; fi
if printf '%s\n' "$fn" | grep -q "EXECUTE format('GRANT SELECT ON public.%I TO \$role', t);" &&
   printf '%s\n' "$fn" | grep -q "tablename LIKE 'ducklake\\\\_%'"; then
  pass "SELECT is granted on the ducklake_ tables only"
else
  fail "the SELECT grant is not limited to the ducklake_ tables"
fi
if printf '%s\n' "$fn" | grep -q 'REVOKE ALL ON ALL TABLES IN SCHEMA public FROM \$role;'; then
  pass "every other table privilege is revoked on each run"
else
  fail "the bootstrap does not revoke the role's other table privileges"
fi
up_body="$(sed -n '/^  up)$/,/^    ;;$/p' "$SKEL")"
# Since #14736 `up` makes the contract tables as the owner (ensure-tables)
# right after ensure-schemas, and the role's bootstrap follows that.
if printf '%s\n' "$up_body" | grep -A3 'layout.py ensure-schemas$' | grep -q 'layout.py ensure-tables$' &&
   printf '%s\n' "$up_body" | grep -A3 'layout.py ensure-tables$' | grep -q '^    bootstrap_gmail_ingest_role$'; then
  pass "'up' runs the role's bootstrap right after ensure-schemas and the owner's ensure-tables"
else
  fail "'up' does not run the role's bootstrap after ensure-schemas and ensure-tables"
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
# The holder's own service since #14171, and verify's duckdb, which probes
# the grants as the key and the role. No other service.
if [ "$holder_svcs" = "duckdb: gmail-holder: " ]; then
  pass "only the gmail-holder service and the duckdb service (verify's) are handed the holder's credentials"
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
. tests/unit_python.sh
EXT_DIR="$(lake_duckdb_ext_dir)" || exit 1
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
eval "$(grep -E '^(KEY_NAME|RO_KEY_NAME|STAGING_KEY_NAME|LISTER_KEY_NAME|GMAIL_HOLDER_KEY_NAME|PROMOTER_KEY_NAME|CATALOG_GMAIL_INGEST_ROLE|GMAIL_INGEST_INSERT_TABLES|GMAIL_INGEST_UPDATE_TABLES|GMAIL_INGEST_LAKE_TABLES|GMAIL_INGEST_RLS_TABLES|GMAIL_INGEST_FILE_ID_STEP)=' "$SKEL")"
# The script names the catalog container from LAKE_SKELETON_NAME (#14078); its
# lifted functions read CATALOG_CONTAINER, the live default here.
CATALOG_CONTAINER=lake-skeleton-catalog
garage_cli() { docker exec -e GARAGE_CONFIG_FILE=/etc/garage/garage.toml "$run-garage" /garage "$@"; }
catalog_psql() { docker exec -i "$run-pg" psql -v ON_ERROR_STOP=1 -U ducklake -d lake_catalog_skeleton "$@"; }
env_set() { sed -i "/^$1=/d" "$ENV_FILE"; printf '%s=%s\n' "$1" "$2" >>"$ENV_FILE"; }
eval "$gfn"
eval "$rls_fn"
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

# A lake table outside the Gmail list, as the live lake has them: the
# owner's, in curated. The row probes need it, and the graft (#14215) aims at
# it. ensure-schemas runs in a process of its own, as `up` runs it: a table
# made on the same ATTACH would take the schema path the attach cached before
# it.
lake "$work/owner.env" /work/lake/layout.py ensure-schemas >"$work/schemas.out" 2>&1 ||
  fail "ensure-schemas failed" "$(tail -n 1 "$work/schemas.out")"
cat >"$work/src/graft_owner.py" <<'EOF'
import os, sys, lake_ingest, layout
b = layout.buckets_from_env(os.environ)
con = lake_ingest._connect_lake(b["staging"], os.environ["LAKE_S3_ENDPOINT"], os.environ["LAKE_S3_REGION"], os.environ["LAKE_CATALOG_DSN"])
if sys.argv[1] == "make":
    con.execute("CREATE TABLE lake.curated.graft_target (x INTEGER, note VARCHAR)")
    con.execute("INSERT INTO lake.curated.graft_target VALUES (1, 'SYNTHETIC owner row')")
if sys.argv[1] == "add":
    try:
        con.execute("INSERT INTO lake.curated.graft_target VALUES (3, 'SYNTHETIC owner write')")
    except Exception as exc:  # noqa: BLE001
        print("OWNER failed", type(exc).__name__, str(exc).splitlines()[0][:160])
        sys.exit(0)
print("ROWS", con.execute("SELECT count(*) FROM lake.curated.graft_target").fetchone()[0])
EOF
owner_rows() { lake "$work/owner.env" /source/graft_owner.py "$1" 2>&1 | sed -n 's/^ROWS //p'; }
if [ "$(owner_rows make)" = 1 ]; then pass "the owner makes curated.graft_target, with one row"; else fail "the owner could not make the graft target"; fi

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
  fail "verify's probes: $n_pass pass, $n_fail fail" "$(grep '^FAIL' "$work/probes.out" | cut -f2,3 | tr '\t' ':' | head -n 3 | tr '\n' ';')"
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
# Two guards refuse it. A create moves schema_version, so the next-snapshot
# policy refuses it first (#14215):
if lake "$work/holder.env" /work/lake_ingest.py /source/manifest3.json >"$work/ingest3.out" 2>&1; then
  fail "the holder CREATED a lake table"
elif grep -qE 'row-level security policy( "[a-z_]+")? for table "ducklake_snapshot"' "$work/ingest3.out"; then
  pass "the holder cannot create a lake table: its snapshot is refused by row-level security"
else
  fail "the holder's create was not refused by the snapshot policy" "$(grep -vE '^\s*$|▕' "$work/ingest3.out" | tail -n 1)"
fi
# and with that policy off, the table grants refuse it on their own.
catalog_psql -q -c "DROP POLICY gmail_ingest_forward ON public.ducklake_snapshot" >/dev/null
if lake "$work/holder.env" /work/lake_ingest.py /source/manifest3.json >"$work/ingest3.out" 2>&1; then
  fail "the holder CREATED a lake table"
elif grep -qE 'permission denied for table ducklake_(table|column|schema)([^_a-z]|$)' "$work/ingest3.out"; then
  pass "the holder cannot create a lake table (refused on $(grep -oE 'permission denied for table ducklake_(table|column|schema)([^_a-z]|$)' "$work/ingest3.out" | head -n 1 | sed 's/.*table //; s/[^a-z_]*$//'))"
else
  fail "the holder's create failed for another reason" "$(grep -vE '^\s*$|▕' "$work/ingest3.out" | tail -n 1)"
fi
{ echo "SET client_min_messages TO warning;"; gmail_ingest_rls_sql; } | catalog_psql -q >/dev/null
lake "$work/owner.env" -c '
import os, lake_ingest, layout
b = layout.buckets_from_env(os.environ)
con = lake_ingest._connect_lake(b["staging"], os.environ["LAKE_S3_ENDPOINT"], os.environ["LAKE_S3_REGION"], os.environ["LAKE_CATALOG_DSN"])
con.execute("ALTER TABLE ingest_runs_aside RENAME TO ingest_runs")
' >/dev/null 2>&1

echo
echo "the graft #14186 showed, as the holder's key and role only (#14215):"
# The holder's file, in staging, which its key may write.
cat >"$work/src/graft_file.py" <<'EOF'
import os, struct, boto3, duckdb
con = duckdb.connect(); con.execute("LOAD httpfs")
con.execute(f"""CREATE SECRET g (TYPE s3, KEY_ID '{os.environ["LAKE_S3_GMAIL_HOLDER_ACCESS_KEY"]}',
  SECRET '{os.environ["LAKE_S3_GMAIL_HOLDER_SECRET_KEY"]}', ENDPOINT '{os.environ["LAKE_S3_ENDPOINT"]}',
  REGION 'garage', URL_STYLE 'path', USE_SSL false)""")
con.execute("COPY (SELECT 2::INTEGER AS x, 'SYNTHETIC grafted by the holder' AS note) "
            "TO 's3://lake-staging/graft/inject.parquet' (FORMAT parquet)")
s3 = boto3.client("s3", endpoint_url="http://" + os.environ["LAKE_S3_ENDPOINT"],
    aws_access_key_id=os.environ["LAKE_S3_GMAIL_HOLDER_ACCESS_KEY"],
    aws_secret_access_key=os.environ["LAKE_S3_GMAIL_HOLDER_SECRET_KEY"], region_name="garage")
body = s3.get_object(Bucket="lake-staging", Key="graft/inject.parquet")["Body"].read()
print("FILE", len(body), struct.unpack("<I", body[-8:-4])[0])
EOF
# The holder's catalog rows: a snapshot, its change, the absolute data file
# on the curated table, and its stats, in one transaction.
cat >"$work/src/graft_rows.py" <<'EOF'
import os, sys, duckdb
size, footer = int(sys.argv[1]), int(sys.argv[2])
con = duckdb.connect(); con.execute("LOAD postgres")
con.execute("ATTACH '" + os.environ["LAKE_CATALOG_GMAIL_INGEST_DSN"] + "' AS gh (TYPE postgres)")
q = lambda sql: con.execute("SELECT * FROM postgres_query('gh', '" + sql.replace("'", "''") + "')").fetchall()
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
    con.execute("CALL postgres_execute('gh', '" + sql.replace("'", "''") + "')")
    print("GRAFT committed")
except Exception as exc:  # noqa: BLE001
    try:
        con.execute("CALL postgres_execute('gh', 'ROLLBACK')")
    except Exception:  # noqa: BLE001
        pass
    print("GRAFT refused by row-level security" if "row-level security" in str(exc).lower()
          else "GRAFT failed: " + type(exc).__name__)
EOF
graft() { lake "$work/holder.env" /source/graft_rows.py "$graft_size" "$graft_footer" 2>&1 | grep '^GRAFT' || echo "GRAFT did not run"; }
read -r graft_size graft_footer < <(lake "$work/holder.env" /source/graft_file.py 2>&1 | sed -n 's/^FILE //p')
if [ -n "${graft_size:-}" ]; then pass "the holder's key writes a parquet file to staging ($graft_size bytes)"; else fail "the holder's key could not write the graft file"; fi
g1="$(graft)"
if [ "$g1" = "GRAFT refused by row-level security" ]; then pass "the graft is refused by row-level security"; else fail "the graft was not refused by row-level security" "$g1"; fi
if [ "$(owner_rows read)" = 1 ]; then pass "the owner still reads one row in curated.graft_target"; else fail "the curated table changed under the refused graft"; fi

# Reads are unchanged: the role, which RLS binds, sees every data file the
# owner does.
owner_files="$(catalog_psql -At -c 'SELECT count(*) FROM public.ducklake_data_file')"
holder_files="$(lake "$work/holder.env" -c '
import os, duckdb
con = duckdb.connect(); con.execute("LOAD postgres")
con.execute("ATTACH \x27" + os.environ["LAKE_CATALOG_GMAIL_INGEST_DSN"] + "\x27 AS gh (TYPE postgres)")
print("FILES", con.execute("SELECT * FROM postgres_query(\x27gh\x27, \x27SELECT count(*) FROM public.ducklake_data_file\x27)").fetchone()[0])
' 2>&1 | sed -n 's/^FILES //p')"
if [ -n "$owner_files" ] && [ "$holder_files" = "$owner_files" ]; then
  pass "the role still reads every data file row ($holder_files of $owner_files)"
else
  fail "row-level security hides data files from the role" "${holder_files:-none} of $owner_files"
fi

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

# Row-level security (#14215): each policy loosened, or the table list
# widened, turns exactly its probe red. `restore_rls` re-runs the bootstrap's
# own SQL.
restore_rls() { { echo "SET client_min_messages TO warning;"; gmail_ingest_rls_sql; } | catalog_psql -q >/dev/null; }
widen "the Gmail table list widened to every table" "Gmail holder role CANNOT add a data file to a table outside the Gmail tables" \
  'catalog_psql -q -c "CREATE OR REPLACE FUNCTION public.gmail_ingest_tables() RETURNS SETOF bigint LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS \$\$SELECT table_id FROM public.ducklake_table\$\$" >/dev/null' \
  'restore_rls'
widen "the Gmail table list widened to every table" "the Gmail tables resolve for the role, and only they (asset_inventory, ingest_runs)" \
  'catalog_psql -q -c "CREATE OR REPLACE FUNCTION public.gmail_ingest_tables() RETURNS SETOF bigint LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS \$\$SELECT table_id FROM public.ducklake_table\$\$" >/dev/null' \
  'restore_rls'
widen "the relative-path policy dropped" "Gmail holder role CANNOT add a data file by an absolute path" \
  'catalog_psql -q -c "DROP POLICY gmail_ingest_relative ON public.ducklake_data_file" >/dev/null' \
  'restore_rls'
widen "a permissive INSERT policy on file stats" "Gmail holder role CANNOT add file stats for a table outside the Gmail tables" \
  'catalog_psql -q -c "CREATE POLICY probe_wide ON public.ducklake_file_column_stats FOR INSERT TO $CATALOG_GMAIL_INGEST_ROLE WITH CHECK (true)" >/dev/null' \
  'catalog_psql -q -c "DROP POLICY probe_wide ON public.ducklake_file_column_stats" >/dev/null'
widen "the stats UPDATE policy opened to every row" "Gmail holder role CANNOT UPDATE ducklake_table_stats of a table outside the Gmail tables" \
  'catalog_psql -q -c "DROP POLICY gmail_ingest_update ON public.ducklake_table_stats; CREATE POLICY gmail_ingest_update ON public.ducklake_table_stats FOR UPDATE TO $CATALOG_GMAIL_INGEST_ROLE USING (true) WITH CHECK (true)" >/dev/null' \
  'restore_rls'
widen "a permissive INSERT policy on column stats" "Gmail holder role CANNOT add ducklake_table_column_stats for a table outside the Gmail tables" \
  'catalog_psql -q -c "CREATE POLICY probe_wide ON public.ducklake_table_column_stats FOR INSERT TO $CATALOG_GMAIL_INGEST_ROLE WITH CHECK (true)" >/dev/null' \
  'catalog_psql -q -c "DROP POLICY probe_wide ON public.ducklake_table_column_stats" >/dev/null'
widen "row-level security off on table_column_stats" "row-level security is on for ducklake_table_column_stats, with its policies" \
  'catalog_psql -q -c "ALTER TABLE public.ducklake_table_column_stats DISABLE ROW LEVEL SECURITY" >/dev/null' \
  'restore_rls'
# Replacing a function takes both its ownership and CREATE on its schema, so
# the control hands the role both.
widen "the next-snapshot policy dropped" "Gmail holder role CANNOT add a snapshot with next_file_id below the latest" \
  'catalog_psql -q -c "DROP POLICY gmail_ingest_forward ON public.ducklake_snapshot" >/dev/null' \
  'restore_rls'
# The policy as it was before its upper bound (c90702): forward only.
cat >"$work/forward_only.sql" <<'EOF'
DROP POLICY gmail_ingest_forward ON public.ducklake_snapshot;
CREATE POLICY gmail_ingest_forward ON public.ducklake_snapshot AS RESTRICTIVE FOR INSERT TO gmail_ingest
  WITH CHECK (snapshot_id > (SELECT max(snapshot_id) FROM public.ducklake_snapshot)
    AND schema_version >= (SELECT max(schema_version) FROM public.ducklake_snapshot)
    AND next_catalog_id >= (SELECT max(next_catalog_id) FROM public.ducklake_snapshot)
    AND next_file_id >= (SELECT max(next_file_id) FROM public.ducklake_snapshot));
EOF
widen "the next-snapshot policy with no upper bound" "Gmail holder role CANNOT add a snapshot with next_file_id above its bound" \
  'catalog_psql -q <"$work/forward_only.sql" >/dev/null' \
  'restore_rls'
widen "the next-snapshot policy with no upper bound" "Gmail holder role CANNOT add a snapshot with snapshot_id past the next" \
  'catalog_psql -q <"$work/forward_only.sql" >/dev/null' \
  'restore_rls'
# The function as it would be without its qualified names: the role's
# temp tables come first on its path.
cat >"$work/shadow_fn.sql" <<'EOF'
CREATE OR REPLACE FUNCTION public.gmail_ingest_tables() RETURNS SETOF bigint
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_temp, pg_catalog, public
  AS $$SELECT t.table_id FROM ducklake_table t JOIN ducklake_schema s ON s.schema_id = t.schema_id
       WHERE s.schema_name = 'main' AND s.end_snapshot IS NULL AND t.end_snapshot IS NULL
         AND t.table_name IN ('asset_inventory', 'ingest_runs')$$;
EOF
widen "the table function reading a shadowable path" "a temp table shadowing ducklake_table does not widen the Gmail tables" \
  'catalog_psql -q <"$work/shadow_fn.sql" >/dev/null' \
  'restore_rls'
# Narrowed: each permissive policy, or the table list, taken away turns the
# probe that shows the role may still do its job red, so the refusals above
# cannot pass by the role being able to do nothing.
widen "the data-file INSERT policy dropped" "Gmail holder role can add a data file to a Gmail table, by a relative path" \
  'catalog_psql -q -c "DROP POLICY gmail_ingest_insert ON public.ducklake_data_file" >/dev/null' \
  'restore_rls'
widen "the file-stats INSERT policy dropped" "Gmail holder role can add file stats for a Gmail table" \
  'catalog_psql -q -c "DROP POLICY gmail_ingest_insert ON public.ducklake_file_column_stats" >/dev/null' \
  'restore_rls'
widen "the table-stats INSERT policy dropped" "Gmail holder role can add ducklake_table_stats for a Gmail table" \
  'catalog_psql -q -c "DROP POLICY gmail_ingest_insert ON public.ducklake_table_stats" >/dev/null' \
  'restore_rls'
widen "the column-stats UPDATE policy dropped" "Gmail holder role can UPDATE ducklake_table_column_stats of the Gmail tables" \
  'catalog_psql -q -c "DROP POLICY gmail_ingest_update ON public.ducklake_table_column_stats" >/dev/null' \
  'restore_rls'
widen "the data-file read policy dropped" "Gmail holder role reads ducklake_data_file" \
  'catalog_psql -q -c "DROP POLICY read_all ON public.ducklake_data_file" >/dev/null' \
  'restore_rls'
widen "the snapshot INSERT policy dropped" "Gmail holder role can add the next snapshot" \
  'catalog_psql -q -c "DROP POLICY gmail_ingest_insert ON public.ducklake_snapshot" >/dev/null' \
  'restore_rls'
widen "the Gmail table list emptied" "Gmail holder role can add a data file to a Gmail table, by a relative path" \
  'catalog_psql -q -c "CREATE OR REPLACE FUNCTION public.gmail_ingest_tables() RETURNS SETOF bigint LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS \$\$SELECT NULL::bigint WHERE false\$\$" >/dev/null' \
  'restore_rls'
widen "the table function and its schema handed to the role" "Gmail holder role CANNOT change which tables are the Gmail tables" \
  'catalog_psql -q -c "ALTER FUNCTION public.gmail_ingest_tables() OWNER TO $CATALOG_GMAIL_INGEST_ROLE; GRANT CREATE ON SCHEMA public TO $CATALOG_GMAIL_INGEST_ROLE" >/dev/null' \
  'catalog_psql -q -c "REVOKE CREATE ON SCHEMA public FROM $CATALOG_GMAIL_INGEST_ROLE; ALTER FUNCTION public.gmail_ingest_tables() OWNER TO ducklake" >/dev/null'

# And end to end: with row-level security off, the same graft lands, and the
# owner reads the holder's row in the curated table. This is what the policies
# stop, so the test can see them stop it.
for t in $GMAIL_INGEST_RLS_TABLES; do catalog_psql -q -c "ALTER TABLE public.$t DISABLE ROW LEVEL SECURITY" >/dev/null; done
g2="$(graft)"
rows2="$(owner_rows read)"
restore_rls
if [ "$g2" = "GRAFT committed" ] && [ "$rows2" = 2 ]; then
  pass "without row-level security the graft lands: the owner reads $rows2 rows in curated.graft_target"
else
  fail "the graft's negative control did not land" "$g2, ${rows2:-no} rows"
fi
if [ "$(graft)" = "GRAFT refused by row-level security" ]; then
  pass "restored, the graft is refused again"
else
  fail "the restored policies do not refuse the graft"
fi

echo
echo "a forged snapshot, as the role, and the owner's next write (security c90672, c90692):"
cat >"$work/src/snap_forge.py" <<'EOF'
import os, sys, duckdb
con = duckdb.connect(); con.execute("LOAD postgres")
con.execute("ATTACH '" + os.environ["LAKE_CATALOG_GMAIL_INGEST_DSN"] + "' AS gh (TYPE postgres)")
sid, sv, nc, nf = con.execute("SELECT * FROM postgres_query('gh', 'SELECT snapshot_id, schema_version, next_catalog_id, "
                              "next_file_id FROM ducklake_snapshot ORDER BY snapshot_id DESC LIMIT 1')").fetchone()
TOP = 2 ** 63 - 1
if sys.argv[1] == "low":  # counters back to the start, as a forger would set them
    nc, nf = 1, 0
if sys.argv[1] == "high_file":  # next_file_id at the top of bigint
    nf = TOP
next_id = TOP if sys.argv[1] == "high_id" else sid + 1  # the snapshot id at the top of bigint
try:
    con.execute("CALL postgres_execute('gh', 'INSERT INTO public.ducklake_snapshot (snapshot_id, snapshot_time, "
                f"schema_version, next_catalog_id, next_file_id) VALUES ({next_id}, now(), {sv}, {nc}, {nf})')")
    print("SNAP committed", next_id)
except Exception as exc:  # noqa: BLE001
    print("SNAP refused by row-level security" if "row-level security" in str(exc).lower()
          else "SNAP failed: " + type(exc).__name__)
EOF
forge() { lake "$work/holder.env" /source/snap_forge.py "$1" 2>&1 | grep '^SNAP' || echo "SNAP did not run"; }
owner_add() { lake "$work/owner.env" /source/graft_owner.py add 2>&1 | grep -E '^(ROWS|OWNER) ' || echo "OWNER did not run"; }
s1="$(forge low)"
if [ "$s1" = "SNAP refused by row-level security" ]; then pass "a snapshot with low counters is refused"; else fail "a low-counter snapshot was not refused" "$s1"; fi
s2="$(forge even)"
w2="$(owner_add)"
case "$s2|$w2" in
  "SNAP committed "*"|ROWS "*) pass "a forward snapshot the role may add leaves the owner's next write working ($w2)" ;;
  *) fail "after a forward snapshot by the role, the owner's write" "$s2; $w2" ;;
esac
for mode in high_id high_file; do
  r="$(forge "$mode")"
  if [ "$r" = "SNAP refused by row-level security" ]; then pass "a far-forward snapshot ($mode) is refused"; else fail "a far-forward snapshot ($mode) was not refused" "$r"; fi
done
# The measurements behind the policy: with it off, each forged snapshot
# lands, and the owner's next write is what the residual would have been.
# The forged row is then deleted by hand, as the operator would have to.
for mode in low high_id high_file; do
  catalog_psql -q -c "DROP POLICY gmail_ingest_forward ON public.ducklake_snapshot" >/dev/null
  s3="$(forge "$mode")"
  w3="$(owner_add)"
  echo "  (measured, $mode: with the policy off, '$s3', then the owner's write: '$w3')"
  forged="${s3#SNAP committed }"
  case "$forged" in
    ''|*[!0-9]*) ;;
    *) catalog_psql -q -c "DELETE FROM public.ducklake_snapshot WHERE snapshot_id = $forged" >/dev/null ;;
  esac
  restore_rls
  case "$s3|$w3" in
    "SNAP committed "*"|OWNER failed"*) pass "without the policy, a forged $mode snapshot lands and the owner's next write fails" ;;
    *) fail "the $mode measurement did not show the failure the policy guards" "$s3; $w3" ;;
  esac
done
w4="$(owner_add)"
case "$w4" in
  "ROWS "*) pass "the forged row deleted by hand, the owner writes again ($w4)" ;;
  *) fail "the owner could not write after the forged row was deleted" "$w4" ;;
esac

echo
if [ "$fails" -ne 0 ]; then
  echo "FAILED: $fails check(s)"
  exit 1
fi
echo "All checks passed."
