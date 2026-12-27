#!/usr/bin/env bash
#
# Test surface for the Gmail attachment linker, scripts/lake_gmail_link.py
# (system_3 #11557; security c75385 A6 as amended in c75393, A6a-A6c).
#
# Two suites, in the shape of tests/lake_list_staged_unit.sh:
#
#   1. static checks, on the host, no docker: the job and its compose service
#      hold only the linker's own DSN; lake-skeleton.sh creates the table as
#      the catalog owner and grants the role INSERT on it and nothing else.
#
#   2. tests/lake_gmail_link_roundtrip.py against a REAL Postgres: a throwaway
#      postgres:16-alpine on a network of its own, with lake-skeleton.sh's own
#      bootstrap_gmail_linker_role run against it (twice: it is idempotent).
#      The job and the A6c probes then run as the role, from the unit image
#      (tests/unit-python) with the lake image's duckdb pin and the host's cached postgres
#      extension. A grant question is settled by the attempt, not the docs.
#      Then the real gmail-linker service, run with `ls`, must see exactly
#      links.json at /source, with a negative control on the old directory mount.
#
# Every id and hash is invented. Passwords are per-run, from openssl, handed to
# containers by --env-file only, and removed with the run. Nothing here reaches
# the real lake: the catalog is a container of this script's own.
#
# Usage: ./tests/lake_gmail_link_unit.sh
#   Requires docker for suite 2. The Python is tests/unit-python's image (tests/unit_python.sh).

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

. tests/unit_python.sh
JOB=scripts/lake_gmail_link.py
SKEL=scripts/lake-skeleton.sh
COMPOSE=docker-compose.lake-skeleton.yml
fails=0

pass() { echo "  [PASS] $1"; }
fail() { echo "  [FAIL] $1${2:+ — $2}"; fails=$((fails + 1)); }

echo "static: the job holds only its own credentials:"
if grep -qE 'LAKE_S3_|AWS_|LAKE_CATALOG_DSN|LAKE_CATALOG_PASSWORD|STAGING_LISTER|LAKE_KEK' "$JOB"; then
  fail "the job names a key, the owner's catalog credentials or the KEK"
else
  pass "the job names no S3 key, no owner credential and no KEK"
fi
svc="$(awk '/^  gmail-linker:/ { on = 1; print; next } on && /^  [a-z-]+:$/ { exit } on && /^[a-z]/ { exit } on { print }' "$COMPOSE")"
if [ -z "$svc" ]; then
  fail "no gmail-linker service in $COMPOSE"
else
  envs="$(printf '%s\n' "$svc" | sed -n 's/^      \([A-Z_][A-Z0-9_]*\):.*/\1/p' | sort -u | tr '\n' ' ')"
  if [ "$envs" = "LAKE_CATALOG_GMAIL_LINKER_DSN " ]; then
    pass "the gmail-linker service's environment is the linker's DSN alone"
  else
    fail "the gmail-linker service's environment is not the linker's DSN alone" "$envs"
  fi
  if printf '%s\n' "$svc" | grep -q 'GMAIL_LINK_FILE.*:/source/links.json:ro$'; then
    pass "only links.json is mounted, read-only"
  else
    fail "links.json is not mounted alone and read-only"
  fi
  if printf '%s\n' "$svc" | grep -qE ':/source:ro$|:/source$'; then
    fail "a directory is mounted at /source (the run's export and blobs)"
  else
    pass "no directory is mounted at /source"
  fi
fi

echo "static: the bootstrap grants the role INSERT on its table and nothing else:"
fn="$(sed -n '/^bootstrap_gmail_linker_role() {/,/^}/p' "$SKEL")"
grants="$(printf '%s\n' "$fn" | grep -E '^GRANT .* TO \$CATALOG_GMAIL_LINKER_ROLE;' | sort | tr '\n' '|')"
want='GRANT CONNECT ON DATABASE lake_catalog_skeleton TO $CATALOG_GMAIL_LINKER_ROLE;|GRANT INSERT ON public.gmail_attachment_links TO $CATALOG_GMAIL_LINKER_ROLE;|GRANT USAGE ON SCHEMA public TO $CATALOG_GMAIL_LINKER_ROLE;|'
if [ "$grants" = "$want" ]; then pass "grants: CONNECT, USAGE on public, INSERT on gmail_attachment_links"; else fail "unexpected grants" "$grants"; fi
if printf '%s\n' "$fn" | grep -q 'REVOKE ALL ON ALL TABLES IN SCHEMA public FROM \$CATALOG_GMAIL_LINKER_ROLE;'; then
  pass "every other table privilege is revoked on each run"
else
  fail "the bootstrap does not revoke the role's other table privileges"
fi
if grep -q '^    bootstrap_gmail_linker_role$' "$SKEL"; then pass "'up' runs the bootstrap"; else fail "'up' does not run the bootstrap"; fi

# An env file made before a role existed has no line for its password, and
# under pipefail a grep that matches nothing fails the assignment; `up` then
# stops with no message (system_3 #12113, and again #14194 at the linker's
# read). Every such read must carry `|| true`.
pw_reads() { grep -E '^ *pw="\$\(.*grep .\^LAKE_[A-Z_]+_PASSWORD=. "\$ENV_FILE"' "$1"; }
unguarded() { pw_reads "$1" | grep -vF '|| true' || true; }
n_reads="$(pw_reads "$SKEL" | wc -l)"
if [ "$n_reads" -ge 3 ] && [ -z "$(unguarded "$SKEL")" ]; then
  pass "all $n_reads password reads of the env file are guarded with || true"
else
  fail "a password read of the env file would stop 'up' silently when its line is missing" "$n_reads read(s); unguarded: $(unguarded "$SKEL")"
fi
# Control: fe75179's linker line, put back in a copy, is caught.
ctl="$(mktemp)"
sed 's#^  pw="$({ grep \(.^LAKE_CATALOG_GMAIL_LINKER_PASSWORD=. "$ENV_FILE" 2>/dev/null\) || true; } | cut -d= -f2-)"#  pw="$(grep \1 | cut -d= -f2-)"#' "$SKEL" >"$ctl"
if [ -n "$(unguarded "$ctl")" ]; then
  pass "  control: the unguarded linker read of fe75179 is caught"
else
  fail "  control: the check does not see an unguarded read"
fi
rm -f "$ctl"

echo
echo "suite 2: the job and the role against a real Postgres:"
if ! command -v docker >/dev/null 2>&1; then
  echo "[FAIL] docker not available; the grant proofs need a real Postgres" >&2
  exit 1
fi
EXT_DIR="${LAKE_DUCKDB_EXT_DIR:-$HOME/.duckdb/extensions}"
run="glt-$(openssl rand -hex 4)"
work="$(mktemp -d)"
chmod 700 "$work"
cleanup() {
  docker rm -f "$run-pg" >/dev/null 2>&1 || true
  docker network rm "$run" >/dev/null 2>&1 || true
  docker network rm "${run}_lake" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

owner_pw="$(openssl rand -hex 16)"
ro_pw="$(openssl rand -hex 16)"
printf 'POSTGRES_USER=ducklake\nPOSTGRES_DB=lake_catalog_skeleton\nPOSTGRES_PASSWORD=%s\n' "$owner_pw" >"$work/pg.env"
chmod 600 "$work/pg.env"
docker network create "$run" >/dev/null
# A stock postgres:16-alpine, named by digest so a moved tag cannot change
# what a run tests (system_3 #14198; the same image as
# lake_gmail_ingest_grants_unit.sh's catalog fallback).
docker run -d --name "$run-pg" --network "$run" --network-alias lake-skeleton-catalog \
  --env-file "$work/pg.env" postgres:16-alpine@sha256:38fc304aa5b136f221507ef048367b45c83eb46f171b72bb944de128966a79d6 >/dev/null
ready=0
for _ in $(seq 1 60); do
  if docker exec "$run-pg" pg_isready -h 127.0.0.1 -U ducklake -d lake_catalog_skeleton >/dev/null 2>&1; then ready=1; break; fi
  sleep 1
done
[ "$ready" = 1 ] || { echo "[FAIL] the throwaway postgres did not become ready"; exit 1; }

# What 'up' has made before the linker's bootstrap runs: explorer_ro, and a
# catalog table of the owner's (here a stand-in) for the cross-table probe.
docker exec -i "$run-pg" psql -q -v ON_ERROR_STOP=1 -U ducklake -d lake_catalog_skeleton >/dev/null <<SQL
CREATE ROLE explorer_ro LOGIN PASSWORD '$ro_pw';
GRANT CONNECT ON DATABASE lake_catalog_skeleton TO explorer_ro;
GRANT USAGE ON SCHEMA public TO explorer_ro;
CREATE TABLE public.asset_inventory_standin (id integer NOT NULL);
SQL

# lake-skeleton.sh's own function, with its two seams pointed at this run.
ENV_FILE="$work/lake.env"
: >"$ENV_FILE"
chmod 600 "$ENV_FILE"
CATALOG_RO_ROLE=explorer_ro
CATALOG_GMAIL_LINKER_ROLE=gmail_linker
# The script names the catalog container from LAKE_SKELETON_NAME (#14078); its
# lifted functions read CATALOG_CONTAINER, the live default here.
CATALOG_CONTAINER=lake-skeleton-catalog
catalog_psql() { docker exec -i "$run-pg" psql -v ON_ERROR_STOP=1 -U ducklake -d lake_catalog_skeleton "$@"; }
env_set() { sed -i "/^$1=/d" "$ENV_FILE"; printf '%s=%s\n' "$1" "$2" >>"$ENV_FILE"; }
eval "$fn"
# Run as `up` runs it: plain statements in a fresh bash under
# set -euo pipefail. Inside an `if` here, bash would ignore set -e, and that
# is how #14194's silent stop got past this test. The env file has no linker
# line yet, as on the cell.
{
  echo 'set -euo pipefail'
  declare -p ENV_FILE CATALOG_RO_ROLE CATALOG_GMAIL_LINKER_ROLE CATALOG_CONTAINER run
  declare -f catalog_psql env_set bootstrap_gmail_linker_role
  echo 'bootstrap_gmail_linker_role'
  echo 'bootstrap_gmail_linker_role'
  echo 'echo "the up-like run reached its end"'
} >"$work/up_like.sh"
up_out="$(bash "$work/up_like.sh" 2>&1)" && up_rc=0 || up_rc=$?
if [ "$up_rc" = 0 ] && [ "$(tail -n 1 <<<"$up_out")" = "the up-like run reached its end" ]; then
  pass "bootstrap_gmail_linker_role runs, and runs again, as 'up' runs it, from an env file with no linker line"
else
  fail "bootstrap_gmail_linker_role stopped a set -e run" "rc=$up_rc: $(tail -n 3 <<<"$up_out" | tr '\n' ' ')"
fi
{
  grep '^LAKE_CATALOG_GMAIL_LINKER_DSN=' "$ENV_FILE"
  printf 'TEST_OWNER_DSN=postgresql://ducklake:%s@lake-skeleton-catalog:5432/lake_catalog_skeleton\n' "$owner_pw"
  printf 'TEST_RO_DSN=postgresql://explorer_ro:%s@lake-skeleton-catalog:5432/lake_catalog_skeleton\n' "$ro_pw"
} >"$work/run.env"

IMAGE="$(unit_python_image)" || exit 1
# Pinned to the lake client image's duckdb (an unpinned one dies on this CPU,
# system_3 #9526), with the host's cached extensions, as compose mounts them.
docker run --rm --network "$run" --env-file "$work/run.env" \
  -v "$PWD:/repo:ro" -v "$EXT_DIR:/root/.duckdb/extensions:ro" -w /repo "$IMAGE" \
  sh -c "python tests/lake_gmail_link_roundtrip.py" || fails=$((fails + 1))

# The linker's mount (security c75631 on #12146): the real gmail-linker service,
# run with `ls` in place of the job, must see exactly links.json at /source,
# never the run directory's clear export or its attachment blobs. Its own
# compose project (this run's name) and --no-deps, so nothing real is touched.
echo "runtime: the gmail-linker service sees only links.json at /source:"
LINK_IMAGE=aspirant-lake-duckdb:local
only_links() { [ "$1" = "links.json" ]; }
if ! docker image inspect "$LINK_IMAGE" >/dev/null 2>&1; then
  fail "the lake client image $LINK_IMAGE is not built, so the linker's mount is untested"
else
  rundir="$work/run-mount"
  mkdir -p "$rundir/attachments"
  printf '{}\n' >"$rundir/links.json"
  printf '[]\n' >"$rundir/messages.json"
  : >"$rundir/attachments/0000000000000000000000000000000000000000000000000000000000000000"
  # Compose interpolates every service, and other services require values
  # (`${VAR?}` / `${VAR:?}`). --no-deps starts none of them; each gets a
  # placeholder, never a credential. The list is read from the file itself.
  grep -oE '\$\{[A-Z_0-9]+:?\?' "$COMPOSE" | sed -E 's/\$\{([A-Z_0-9]+).*/\1=unused-by-this-check/' \
    | sort -u >"$work/compose.env"
  listing="$(GMAIL_LINK_FILE="$rundir/links.json" docker compose -p "$run" -f "$COMPOSE" \
    --env-file "$work/compose.env" --profile client run --rm --no-deps --entrypoint ls \
    gmail-linker -A /source 2>"$work/compose.err" | tr -d '\r' | sort | tr '\n' ' ' | sed 's/ $//')" || true
  if only_links "$listing"; then
    pass "the gmail-linker service lists /source as exactly links.json"
  else
    fail "the gmail-linker service does not see exactly links.json at /source" "${listing:-$(tail -1 "$work/compose.err")}"
  fi
  # Negative control: the directory mount this replaced. The same check must refuse it.
  old="$(docker run --rm --entrypoint ls -v "$rundir:/source:ro" "$LINK_IMAGE" -A /source | sort | tr '\n' ' ' | sed 's/ $//')"
  if only_links "$old"; then
    fail "negative control: the check passed the old directory mount" "$old"
  else
    pass "negative control: the old directory mount is refused (it shows: $old)"
  fi
fi

echo
if [ "$fails" -eq 0 ]; then
  echo "[PASS] gmail linker: all checks passed"
  exit 0
fi
echo "[FAIL] gmail linker: $fails check(s) failed"
exit 1
