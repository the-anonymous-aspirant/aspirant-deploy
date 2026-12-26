#!/usr/bin/env bash
set -uo pipefail

# Unit tests for `lake-skeleton.sh restore-rows` (system_3 #12526), which puts
# a dataset's catalog rows and raw files back from an older catalog snapshot
# after the layer move.
#
# Two suites:
#
#   1. the verb's fence, on the host with no docker: lake-skeleton.sh is
#      sourced, and compose, docker, garage and the Garage bootstrap are
#      stubbed to record what reaches them. These cases assert what the verb
#      refuses before it grants anything, that the lake key's read on the old
#      bucket is granted only after every refusal and taken back on every way
#      out, and that restore_rows.py is handed the old bucket and the
#      arguments.
#
#   2. tests/lake_restore_rows_roundtrip.py, in the unit image
#      (tests/unit-python): the restore itself against moto S3 and a real
#      DuckLake catalog built the way the live one got here.
#
# Every byte here is synthetic. Nothing reads or writes a served lake.
#
# Usage: ./tests/lake_restore_rows_unit.sh

cd "$(dirname "${BASH_SOURCE[0]}")/.."

TMPDIR_TEST="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_TEST"' EXIT

export ASPIRANT_LAKE_SKELETON_LIB=1
export LAKE_SKELETON_ROOT="$TMPDIR_TEST/root"
export XDG_RUNTIME_DIR="$TMPDIR_TEST/run"
mkdir -p "$XDG_RUNTIME_DIR"

# shellcheck disable=SC1091
source ./scripts/lake-skeleton.sh
set +e

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "[PASS] $1"; }
fail() { FAIL=$((FAIL + 1)); echo "[FAIL] $1"; [ -z "${2:-}" ] || echo "       $2"; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "want: $2 / got: $3"; fi; }

CALLS="$TMPDIR_TEST/calls"
OLD="lake-skeleton-bronze"
MOVED="$ROOT/$LAYERS_RUN_DIR/moved-from.env"

# --- stubs --------------------------------------------------------------------
# compose records each call; a `run` answers $FAKE_RUN_RC, or with
# FAKE_RUN_DIES ends the whole (sub)shell, as a killed run would.
compose() {
  echo "compose $*" >> "$CALLS"
  case " $* " in
    *" run "*)
      [ -z "${FAKE_RUN_DIES:-}" ] || exit 7
      return "${FAKE_RUN_RC:-0}"
      ;;
  esac
  return 0
}
wait_healthy() { return 0; }
bootstrap_garage() { echo "bootstrap" >> "$CALLS"; }
docker() {
  echo "docker $*" >> "$CALLS"
  if [ "$1" = "ps" ] && [ -n "${FAKE_RUNNING:-}" ]; then
    case "$*" in *"com.docker.compose.service=$FAKE_RUNNING"*) echo "abc123" ;; esac
  fi
  return "${FAKE_DOCKER_RC:-0}"
}
# garage_cli records each call. `bucket info` prints Garage v2.3.0's key
# section (as tests/lake_move_layers_unit.sh does), with $FAKE_KEYS_LEFT as a
# key still granted; FAKE_ALLOW_RC fails the grant.
garage_cli() {
  echo "garage $*" >> "$CALLS"
  case "$*" in
    "bucket allow "*) return "${FAKE_ALLOW_RC:-0}" ;;
    "bucket info "*)
      printf '==== BUCKET INFORMATION ====\nGlobal alias:    %s\n\n' "${*##* }"
      printf '==== KEYS FOR THIS BUCKET ====\nPermissions  Access key    Local aliases\n'
      [ -z "${FAKE_KEYS_LEFT:-}" ] || printf 'R            GKstub  %s\n' "$FAKE_KEYS_LEFT"
      ;;
  esac
  return 0
}

# The catalog lock (#14737): recorded, and refused when FAKE_LOCK_RC is set.
# The real psql coprocess is covered by tests/lake_skeleton_move_unit.sh.
catalog_lock_take() { echo "catalog-lock" >> "$CALLS"; return "${FAKE_LOCK_RC:-0}"; }

LAYER_ENV="LAKE_S3_RAW_BUCKET=lake-raw
LAKE_S3_ACCESS_KEY=GKstub"

reset() {
  rm -rf "$ROOT"
  mkdir -p "$ROOT/$LAYERS_RUN_DIR"
  printf '%s\n' "$LAYER_ENV" > "$ENV_FILE"
  printf 'MOVE_OLD_BUCKET=%s\nMOVE_OLD_LANDING_BUCKET=lake-skeleton-staging\n' "$OLD" > "$MOVED"
  : > "$CALLS"
  unset FAKE_RUN_RC FAKE_RUN_DIES FAKE_RUNNING FAKE_DOCKER_RC FAKE_KEYS_LEFT FAKE_ALLOW_RC FAKE_LOCK_RC
}
calls() { grep -c -- "$1" "$CALLS"; }
line_of() { grep -n -m1 -- "$1" "$CALLS" | cut -d: -f1; }
run_restore() { RC=0; OUT="$( restore_rows "$@" 2>&1 )" || RC=$?; }
nothing_reached() {
  check "$1: refuses" "1" "$RC"
  check "$1: starts nothing" "0" "$(calls '^compose')"
  check "$1: grants nothing" "0" "$(calls 'garage bucket allow')"
}

# --- the refusals before anything starts ---------------------------------------

for args in "" "DS-2026-0001" "DS-2026-0001 0" "DS-2026-0001 ten" "ds-2026-0001 10" "DS-2026-0001;x 10"; do
  reset
  # shellcheck disable=SC2086
  run_restore $args
  nothing_reached "arguments '$args'"
done
check "a bad argument prints the usage" "1" "$(grep -c 'usage: lake-skeleton.sh restore-rows' <<<"$OUT")"

reset; rm -f "$ENV_FILE"; run_restore DS-2026-0001 10
nothing_reached "no env file"

reset; printf 'LAKE_S3_BUCKET=%s\n' "$OLD" > "$ENV_FILE"; run_restore DS-2026-0001 10
nothing_reached "an env file in the single-bucket layout"

reset; rm -f "$MOVED"; run_restore DS-2026-0001 10
nothing_reached "no move-layers record"

reset; printf 'MOVE_OLD_LANDING_BUCKET=x\n' > "$MOVED"; run_restore DS-2026-0001 10
nothing_reached "a move-layers record naming no old bucket"

reset; printf 'MOVE_OLD_BUCKET=%s\n' "$RAW_BUCKET" > "$MOVED"; run_restore DS-2026-0001 10
nothing_reached "an old bucket that is also a layer's bucket"

# --- the refusals once the stack is up: still nothing granted --------------------

reset; FAKE_RUNNING=explorer-api run_restore DS-2026-0001 10
check "a lake writer running: refuses" "1" "$RC"
check "and names it" "1" "$(grep -c 'explorer-api' <<<"$OUT")"
check "and grants nothing" "0" "$(calls 'garage bucket allow')"
check "and runs no restore" "0" "$(calls ' run ')"

reset; FAKE_DOCKER_RC=1 run_restore DS-2026-0001 10
check "the containers cannot be listed: refuses" "1" "$RC"
check "and grants nothing" "0" "$(calls 'garage bucket allow')"

# --- a restore that finishes --------------------------------------------------

reset; run_restore DS-2026-0001 10
check "a restore that finishes returns 0" "0" "$RC"
check "the grant is read only, on the old bucket, to the lake key" "1" \
  "$(grep -cx "garage bucket allow --read $OLD --key $KEY_NAME" "$CALLS")"
check "the restore is handed the old bucket and the arguments" "1" \
  "$(grep -c -- "-e RESTORE_OLD_BUCKET=$OLD .*restore_rows.py run --dataset DS-2026-0001 --version 10 --run-dir /restore" "$CALLS")"
check "and its own run directory" "1" "$(calls "$ROOT/$RESTORE_RUN_DIR/DS-2026-0001-v10:/restore")"
check "bootstrap, then the grant, then the restore, then the revoke" "1" "$(
  b="$(line_of '^bootstrap')"; g="$(line_of 'garage bucket allow')"; r="$(line_of ' run ')"
  d="$(line_of "garage bucket deny --read --write --owner $OLD")"
  [ "$b" -lt "$g" ] && [ "$g" -lt "$r" ] && [ "$r" -lt "$d" ] && echo 1)"
for k in "$KEY_NAME" "$RO_KEY_NAME" "$STAGING_KEY_NAME" "$LISTER_KEY_NAME"; do
  check "the revoke denies $k on the old bucket" "1" \
    "$(grep -cx "garage bucket deny --read --write --owner $OLD --key $k" "$CALLS")"
done
check "and reads the grants back" "1" "$(grep -cx "garage bucket info $OLD" "$CALLS")"
check "the revoke runs once: the trap finds nothing left to take back" "4" "$(calls 'garage bucket deny')"
check "it names verify-at-rest as the next step" "1" "$(grep -c "next: 'lake-skeleton.sh verify-at-rest'" <<<"$OUT")"
check "no layer bucket is granted or denied" "0" "$(grep -c "bucket \(allow\|deny\).* lake-raw " "$CALLS")"

# --- every way out takes the grant back -----------------------------------------

reset; FAKE_RUN_RC=1 run_restore DS-2026-0001 10
check "a restore that stops: returns 1" "1" "$RC"
check "and the grant is still taken back" "4" "$(calls "garage bucket deny --read --write --owner $OLD")"
check "and it says to run again" "1" "$(grep -c 'Run restore-rows again' <<<"$OUT")"

reset; FAKE_RUN_DIES=1 run_restore DS-2026-0001 10
check "a restore killed mid-run: the EXIT trap takes the grant back" "4" \
  "$(calls "garage bucket deny --read --write --owner $OLD")"

reset; FAKE_ALLOW_RC=1 run_restore DS-2026-0001 10
check "a grant that fails: refuses" "1" "$RC"
check "and runs no restore" "0" "$(calls ' run ')"
check "and denies whatever half-applied" "4" "$(calls "garage bucket deny --read --write --owner $OLD")"

reset; FAKE_KEYS_LEFT=lake-skeleton-rw run_restore DS-2026-0001 10
check "a grant that cannot be shown gone: returns 1" "1" "$RC"
check "and warns that the lake key may still read the old bucket" "1" "$(grep -c '^WARNING: the lake key may still read' <<<"$OUT")"
check "and the hint names restore-rows, not move-layers" "1" "$(grep -c 'then run restore-rows again' <<<"$OUT")"
check "and does not call it done" "0" "$(grep -c 'next:' <<<"$OUT")"

# --- the catalog lock (system_3 #14737) -------------------------------------------
# Taken after the stack starts (the lock lives in the catalog) and before the
# writers check, so no keyed promotion commits while the rows are restored.
reset; run_restore DS-2026-0001 10
up_at="$(line_of '^compose up -d garage catalog')"
clock_at="$(line_of '^catalog-lock$')"
ps_at="$(line_of '^docker ps')"
if [ -n "$up_at" ] && [ -n "$clock_at" ] && [ -n "$ps_at" ] &&
   [ "$up_at" -lt "$clock_at" ] && [ "$clock_at" -lt "$ps_at" ]; then
  pass "catalog lock: taken after the catalog starts and before the writers check"
else
  fail "catalog lock order: up $up_at, lock $clock_at, writers $ps_at"
fi
reset; FAKE_LOCK_RC=1 run_restore DS-2026-0001 10
check "catalog lock refused: refuses" "1" "$RC"
check "and grants nothing" "0" "$(calls 'garage bucket allow')"
check "and runs no restore" "0" "$(calls ' run ')"
# Negative control: a restore_rows with the take cut out restores with no lock.
eval "$(declare -f restore_rows | sed 's/^\( *\)catalog_lock_take || return 1;*$/\1:/' |
        sed '1s/^restore_rows /restore_rows_neg /')"
reset; ( restore_rows_neg DS-2026-0001 10 ) >/dev/null 2>&1
check "negative control: with the take removed, no lock is recorded, so the order check can go red" \
  "0" "$(calls '^catalog-lock$')"
unset -f restore_rows_neg

# --- the usage text -------------------------------------------------------------

range="$(grep -o "sed -n '3,[0-9]*p'" scripts/lake-skeleton.sh | head -1 | grep -o '3,[0-9]*')"
usage="$(sed -n "${range}p" scripts/lake-skeleton.sh)"
check "the usage text names restore-rows" "1" "$(grep -c 'lake-skeleton.sh restore-rows DATASET VERSION' <<<"$usage")"
check "and ends at the end of its block, not inside an entry" "#" "$(sed -n "$((${range#3,} + 1))p" scripts/lake-skeleton.sh)"
check "the dispatch routes restore-rows to the verb" "1" "$(grep -c 'restore_rows "${@:2}" || exit 1' scripts/lake-skeleton.sh)"

# --- suite 2 (container): the restore itself --------------------------------------

echo
. tests/unit_python.sh
EXT_DIR="${LAKE_DUCKDB_EXT_DIR:-$HOME/.duckdb/extensions}"
if ! command -v docker >/dev/null 2>&1 || ! command docker info >/dev/null 2>&1; then
  echo "[SKIP] docker not available; cannot run the restore round-trip" >&2
else
  IMAGE="$(unit_python_image)" || exit 1
  echo "Running the restore round-trip in ${IMAGE} ..."
  if command docker run --rm \
       -v "$PWD:/repo:ro" -v "$EXT_DIR:/root/.duckdb/extensions:ro" -w /repo "$IMAGE" \
       sh -c "python tests/lake_restore_rows_roundtrip.py"; then
    pass "the restore round-trip"
  else
    fail "the restore round-trip"
  fi
fi

echo
echo "restore-rows: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
