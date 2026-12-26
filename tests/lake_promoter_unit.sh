#!/usr/bin/env bash
#
# The keyed upload promoter (system_3 #14737, #12389's C3-2).
#
#   1. static checks, on the host: psycopg is imported in one file only
#      (security c97160 condition 3); the program carries no key source but
#      the socket; no exception text reaches a log line.
#   2. tests/lake_promoter_test.py in the unit image, --network none: the
#      start-up refusals, accept, the required fingerprint, the no-key loop,
#      security's c95659 condition 1, logs with no exception message, and the
#      lock's wiring. Stubs only.
#   3. tests/lake_promoter_lock_pg.py: the lock against a real Postgres. The
#      Postgres container has no network (--network none) and the test joins
#      its namespace (--network container:), so no bridge interface is made
#      (system_3 #14289).
#
# Every key, name and password is invented for the run.
#
# Usage: ./tests/lake_promoter_unit.sh

set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. tests/unit_python.sh

fails=0
pass() { echo "  [PASS] $1"; }
fail() { echo "  [FAIL] $1${2:+ — $2}"; fails=$((fails + 1)); }

echo "suite 1: static checks"
# Condition 3: psycopg only in scripts/lake/catalog_lock.py (the lock and the
# promoter's state upsert, which goes through catalog_lock.connect).
importers="$(grep -rlE '^\s*(import psycopg|from psycopg)' scripts/ | sort | tr '\n' ' ')"
if [ "$importers" = "scripts/lake/catalog_lock.py " ]; then
  pass "psycopg is imported only by scripts/lake/catalog_lock.py"
else
  fail "psycopg is imported outside scripts/lake/catalog_lock.py" "$importers"
fi
if grep -q 'catalog_lock.connect\b' scripts/lake_promoter.py && grep -q 'connect(dsn, STATE_APPLICATION_NAME)' scripts/lake_promoter.py; then
  pass "the state upsert connects through catalog_lock.connect, named lake-promoter-state"
else
  fail "the state upsert does not go through catalog_lock.connect"
fi
# Condition 3: the existing DSN, no new credential.
if grep -oE 'environ\[?"[A-Z_]*DSN[A-Z_]*"|\["[A-Z_]*DSN[A-Z_]*"\]' scripts/lake_promoter.py | sort -u | grep -vq 'LAKE_CATALOG_DSN'; then
  fail "lake_promoter.py reads a DSN other than LAKE_CATALOG_DSN"
else
  pass "lake_promoter.py reads LAKE_CATALOG_DSN only"
fi
# The code past the module docstring, which names the refused sources.
promoter_code="$(awk 'n >= 2 {print; next} /"""/ {n += gsub(/"""/, "")}' scripts/lake_promoter.py)"
if [ -z "$promoter_code" ] || ! grep -q '^def main' <<<"$promoter_code"; then
  fail "cannot cut lake_promoter.py's code from its docstring" "the checks below would read nothing"
fi
# The key's one source is the socket: no LAKE_KEK_HEX, no key file, no loader.
if grep -nE 'LAKE_KEK_HEX|LAKE_KEK_FILE|load_kek_from_(env|file)|/run/secrets' <<<"$promoter_code"; then
  fail "lake_promoter.py names another key source"
else
  pass "lake_promoter.py names no key source but the socket"
fi
# No exception text in a log line: every log names type(exc).__name__ only.
# The one exception is HolderError, the holder's own refusal, whose text names
# a source and never a value (scripts/kek/key_holder.py; StartupRefusals in
# tests/lake_promoter_test.py asserts that): its {exc} must sit directly under
# `except key_holder.HolderError as exc:`.
leaks="$(awk '/log\(f?".*\{(exc|e|err)\}/ && prev !~ /except key_holder\.HolderError as exc:/ {print NR": "$0}
              /log\(.*str\((exc|e|err)\)|traceback|print_exc|exc_info/ {print NR": "$0}
              {prev = $0}' <<<"$promoter_code")"
if [ -n "$leaks" ]; then
  echo "$leaks"
  fail "lake_promoter.py logs an exception's text"
else
  pass "lake_promoter.py logs exception classes only"
fi
# promote_keyed never creates the tables (the binding condition in c95660 on #14737).
keyed_body="$(awk '/^def promote_keyed\(/{on=1} on && /^def [a-z_]+\(/ && !/^def promote_keyed\(/{exit} on' scripts/lake_promote_staging.py)"
if printf '%s\n' "$keyed_body" | grep -q 'check_tables()' && printf '%s\n' "$keyed_body" | grep -q 'ensure_tables=False' \
   && ! printf '%s\n' "$keyed_body" | grep -q 'ensure_tables()'; then
  pass "promote_keyed checks the tables and never creates them"
else
  fail "promote_keyed does not check-and-not-create the tables"
fi

echo
echo "suite 2: the promoter, with stubs (unit image, --network none)"
if ! command -v docker >/dev/null 2>&1; then
  fail "docker not available; cannot run the promoter's unit tests"
else
  IMAGE="$(unit_python_image)" || exit 1
  docker run --rm --network none -v "$PWD:/repo:ro" -w /repo -e PYTHONDONTWRITEBYTECODE=1 \
    "$IMAGE" python tests/lake_promoter_test.py || fails=$((fails + 1))

  echo
  echo "suite 3: the lock against a real Postgres (no network, a shared namespace)"
  COMPOSE=docker-compose.lake-skeleton.yml
  CATALOG_IMAGE="$(sed -n 's/^    image: \(.*lake-catalog-postgres:.*\)$/\1/p' "$COMPOSE" | head -n 1)"
  UPSTREAM_CATALOG=postgres:16-alpine@sha256:38fc304aa5b136f221507ef048367b45c83eb46f171b72bb944de128966a79d6
  if ! docker image inspect "$CATALOG_IMAGE" >/dev/null 2>&1 && ! docker pull -q "$CATALOG_IMAGE" >/dev/null 2>&1; then
    echo "  (cannot pull ${CATALOG_IMAGE%%@*}; using $UPSTREAM_CATALOG)"
    CATALOG_IMAGE="$UPSTREAM_CATALOG"
  fi
  pg="lockpg-$(openssl rand -hex 4)"
  pw="$(openssl rand -hex 16)"
  trap 'docker rm -f "$pg" >/dev/null 2>&1 || true' EXIT
  docker run -d --name "$pg" --network none -e POSTGRES_PASSWORD="$pw" -e POSTGRES_USER=locktest \
    -e POSTGRES_DB=locktest "$CATALOG_IMAGE" >/dev/null
  ready=""
  for _ in $(seq 1 60); do
    if docker exec "$pg" pg_isready -q -h 127.0.0.1 -U locktest -d locktest 2>/dev/null; then ready=1; break; fi
    sleep 1
  done
  if [ -z "$ready" ]; then
    fail "the throwaway Postgres did not start" "$(docker logs "$pg" 2>&1 | tail -n 3)"
  else
    docker run --rm --network "container:$pg" -v "$PWD:/repo:ro" -w /repo -e PYTHONDONTWRITEBYTECODE=1 \
      -e LOCK_TEST_DSN="postgresql://locktest:$pw@127.0.0.1:5432/locktest" \
      "$IMAGE" python tests/lake_promoter_lock_pg.py || fails=$((fails + 1))
  fi
fi

echo
if [ "$fails" -eq 0 ]; then
  echo "[PASS] keyed promoter: all checks passed"
  exit 0
fi
echo "[FAIL] keyed promoter: $fails check(s) failed"
exit 1
