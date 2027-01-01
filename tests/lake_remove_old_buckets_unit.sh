#!/usr/bin/env bash
set -uo pipefail

# Unit tests for `lake-skeleton.sh remove-old-buckets` (system_3 #13808), which
# deletes the two buckets `move-layers` left behind, once every object in them
# is accounted for.
#
# Two suites:
#
#   1. the verb's fence, on the host with no docker: lake-skeleton.sh is
#      sourced, and compose, docker and garage are stubbed to record what
#      reaches them. These cases assert what the verb refuses before it
#      creates, grants or deletes anything; that the throwaway key is granted
#      read and write (never --owner) on the two old buckets only, and is
#      deleted on every way out; and that the old upload bucket is removed,
#      and proven gone, before the old lake bucket is touched.
#
#   2. tests/lake_remove_old_buckets_roundtrip.py, in the unit image
#      (tests/unit-python): the check and the delete themselves against moto
#      S3.
#
# Every byte here is synthetic. Nothing reads or writes a served lake.
#
# Usage: ./tests/lake_remove_old_buckets_unit.sh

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
OLD_UPLOAD="lake-skeleton-staging"
MOVED="$ROOT/$LAYERS_RUN_DIR/moved-from.env"
REMOVED="$ROOT/$LAYERS_RUN_DIR/removed.env"

# --- stubs --------------------------------------------------------------------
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
# garage_cli records each call and keeps just enough state, within one run,
# to answer key info/create/delete and bucket delete/info/list consistently:
# KEY_CREATED tracks the throwaway key's lifecycle, DELETED_BUCKETS what
# `bucket delete` has removed so far.
KEY_CREATED=0
DELETED_BUCKETS=""
garage_cli() {
  echo "garage $*" >> "$CALLS"
  case "$*" in
    "key info $REMOVER_KEY_NAME --show-secret")
      printf 'Key ID:     %s\nSecret key: %s\n' "${FAKE_KEY_ID:-GKremover}" "${FAKE_KEY_SECRET:-stubsecret}"
      return 0
      ;;
    "key info $REMOVER_KEY_NAME")
      if [ -n "${FAKE_KEY_EXISTS:-}" ] || [ "$KEY_CREATED" = "1" ]; then
        printf 'Key ID:     %s\n' "${FAKE_KEY_ID:-GKremover}"
        return 0
      fi
      return 1
      ;;
    "key create $REMOVER_KEY_NAME")
      [ -z "${FAKE_KEY_CREATE_RC:-}" ] || return "$FAKE_KEY_CREATE_RC"
      KEY_CREATED=1
      return 0
      ;;
    "key delete --yes "*)
      [ -z "${FAKE_KEY_DELETE_RC:-}" ] || return "$FAKE_KEY_DELETE_RC"
      KEY_CREATED=0
      return 0
      ;;
    "bucket allow --read --write "*)
      return "${FAKE_ALLOW_RC:-0}"
      ;;
    "bucket cleanup-incomplete-uploads --older-than 1s "*)
      return "${FAKE_CLEANUP_RC:-0}"
      ;;
    "bucket delete --yes "*)
      [ -z "${FAKE_DELETE_RC:-}" ] || return "$FAKE_DELETE_RC"
      DELETED_BUCKETS="$DELETED_BUCKETS ${*: -1}"
      return 0
      ;;
    "bucket info "*)
      local b="${*: -1}"
      case " $DELETED_BUCKETS " in *" $b "*) [ "$b" != "${FAKE_INFO_STILL_OK:-}" ] && return 1 ;; esac
      return 0
      ;;
    "bucket list")
      for b in "$OLD" "$OLD_UPLOAD"; do
        case " $DELETED_BUCKETS " in
          *" $b "*) [ "$b" != "${FAKE_LIST_STILL_NAMES:-}" ] || echo "$b" ;;
          *) echo "$b" ;;
        esac
      done
      return 0
      ;;
  esac
  return 0
}
catalog_lock_take() { echo "catalog-lock" >> "$CALLS"; return "${FAKE_LOCK_RC:-0}"; }

reset() {
  rm -rf "$ROOT"
  mkdir -p "$ROOT/$LAYERS_RUN_DIR"
  printf 'MOVE_OLD_BUCKET=%s\nMOVE_OLD_LANDING_BUCKET=%s\n' "$OLD" "$OLD_UPLOAD" > "$MOVED"
  : > "$CALLS"
  KEY_CREATED=0
  DELETED_BUCKETS=""
  unset FAKE_RUN_RC FAKE_RUN_DIES FAKE_RUNNING FAKE_DOCKER_RC FAKE_ALLOW_RC FAKE_LOCK_RC \
        FAKE_KEY_EXISTS FAKE_KEY_ID FAKE_KEY_SECRET FAKE_KEY_CREATE_RC FAKE_KEY_DELETE_RC \
        FAKE_CLEANUP_RC FAKE_DELETE_RC FAKE_INFO_STILL_OK FAKE_LIST_STILL_NAMES
}
calls() { grep -c -- "$1" "$CALLS"; }
line_of() { grep -n -m1 -- "$1" "$CALLS" | cut -d: -f1; }
run_remove() { RC=0; OUT="$( remove_old_buckets "$@" 2>&1 )" || RC=$?; }
nothing_reached() {
  check "$1: refuses" "1" "$RC"
  check "$1: starts nothing" "0" "$(calls '^compose')"
  check "$1: creates no key" "0" "$(calls 'key create')"
  check "$1: grants nothing" "0" "$(calls 'bucket allow')"
  check "$1: deletes nothing" "0" "$(calls 'bucket delete\|delete_objects')"
}

# --- the refusals before anything starts ---------------------------------------

reset; rm -f "$MOVED"; run_remove
nothing_reached "no move-layers record"

reset; printf 'MOVE_OLD_LANDING_BUCKET=%s\n' "$OLD_UPLOAD" > "$MOVED"; run_remove
nothing_reached "a move-layers record naming no old lake bucket"

reset; printf 'MOVE_OLD_BUCKET=%s\n' "$OLD" > "$MOVED"; run_remove
nothing_reached "a move-layers record naming no old upload bucket"

reset; printf 'MOVE_OLD_BUCKET=%s\nMOVE_OLD_LANDING_BUCKET=%s\n' "$RAW_BUCKET" "$OLD_UPLOAD" > "$MOVED"
run_remove
nothing_reached "an old lake bucket that is also a current layer bucket"

reset; printf 'MOVE_OLD_BUCKET=%s\nMOVE_OLD_LANDING_BUCKET=%s\n' "$OLD" "$LANDING_BUCKET" > "$MOVED"
run_remove
nothing_reached "an old upload bucket that is also the current landing bucket"

reset; printf 'REMOVED_OLD_BUCKET=%s\nREMOVED_OLD_LANDING_BUCKET=%s\nREMOVED_AT=2027-01-01T00:00:00Z\n' \
  "$OLD" "$OLD_UPLOAD" > "$REMOVED"
run_remove
check "already removed: returns 0" "0" "$RC"
check "and starts nothing" "0" "$(calls '^compose')"
check "and says so" "1" "$(grep -c 'already removed' <<<"$OUT")"

# --- the refusals once the stack is up: still nothing created or granted ---------

reset; FAKE_RUNNING=explorer-api run_remove
check "a lake writer running: refuses" "1" "$RC"
check "and names it" "1" "$(grep -c 'explorer-api' <<<"$OUT")"
check "and creates no key" "0" "$(calls 'key create')"

reset; FAKE_LOCK_RC=1 run_remove
check "the catalog lock refused: refuses" "1" "$RC"
check "and creates no key" "0" "$(calls 'key create')"

reset; FAKE_KEY_EXISTS=1 run_remove
check "a stale remover key already exists: refuses" "1" "$RC"
check "and names it" "1" "$(grep -c "$REMOVER_KEY_NAME" <<<"$OUT")"
check "and does not try to create it" "0" "$(calls 'key create')"
check "and grants nothing" "0" "$(calls 'bucket allow')"

reset; FAKE_KEY_CREATE_RC=1 run_remove
check "the key cannot be created: refuses" "1" "$RC"
check "and grants nothing" "0" "$(calls 'bucket allow')"

# --- a run that finishes ---------------------------------------------------------

reset; run_remove
check "a run that finishes returns 0" "0" "$RC"
check "the grant is read and write, never --owner, on the old upload bucket" "1" \
  "$(grep -cx "garage bucket allow --read --write $OLD_UPLOAD --key $REMOVER_KEY_NAME" "$CALLS")"
check "and on the old lake bucket" "1" \
  "$(grep -cx "garage bucket allow --read --write $OLD --key $REMOVER_KEY_NAME" "$CALLS")"
check "no --owner is ever granted" "0" "$(grep -c -- '--owner' "$CALLS")"
check "the check/delete is handed both old buckets" "1" \
  "$(grep -c -- "--old-bucket $OLD --old-upload-bucket $OLD_UPLOAD" "$CALLS")"
check "bootstrap, then the key, then the grant, then the run, then the key delete" "1" "$(
  b="$(line_of '^bootstrap')"; k="$(line_of 'key create')"; g="$(line_of 'bucket allow')"
  r="$(line_of ' run ')"; d="$(line_of 'key delete')"
  [ "$b" -lt "$k" ] && [ "$k" -lt "$g" ] && [ "$g" -lt "$r" ] && [ "$r" -lt "$d" ] && echo 1)"
check "the key is deleted by its id" "1" "$(grep -cx "garage key delete --yes GKremover" "$CALLS")"
check "the upload bucket's uploads are cleared before it is deleted" "1" "$(
  c="$(line_of "cleanup-incomplete-uploads --older-than 1s $OLD_UPLOAD")"
  x="$(line_of "bucket delete --yes $OLD_UPLOAD")"
  [ -n "$c" ] && [ -n "$x" ] && [ "$c" -lt "$x" ] && echo 1)"
check "the upload bucket is deleted before the lake bucket" "1" "$(
  u="$(line_of "bucket delete --yes $OLD_UPLOAD")"; l="$(line_of "bucket delete --yes $OLD")"
  [ -n "$u" ] && [ -n "$l" ] && [ "$u" -lt "$l" ] && echo 1)"
check "both are proven gone" "2" "$(grep -c 'removed:.*is gone' <<<"$OUT")"
check "removed.env is written" "1" "$([ -f "$REMOVED" ] && echo 1)"
check "naming the old lake bucket" "1" "$(grep -c "REMOVED_OLD_BUCKET=$OLD\$" "$REMOVED")"
check "naming the old upload bucket" "1" "$(grep -c "REMOVED_OLD_LANDING_BUCKET=$OLD_UPLOAD\$" "$REMOVED")"
check "it says done" "1" "$(grep -c '^done:' <<<"$OUT")"

# --- every way out takes the key back ---------------------------------------------

reset; FAKE_RUN_RC=1 run_remove
check "a run that stops: returns 1" "1" "$RC"
check "and the key is still deleted" "1" "$(calls 'key delete --yes GKremover')"
check "and it says to run again" "1" "$(grep -c 'Run remove-old-buckets again' <<<"$OUT")"
check "and deletes no bucket" "0" "$(calls 'bucket delete')"

reset; FAKE_RUN_DIES=1 run_remove
check "a run killed mid-way: the EXIT trap still deletes the key" "1" "$(calls 'key delete --yes GKremover')"

reset; FAKE_ALLOW_RC=1 run_remove
check "a grant that fails: refuses" "1" "$RC"
check "and runs no check/delete" "0" "$(calls ' run ')"
check "and the key is still deleted" "1" "$(calls 'key delete --yes GKremover')"

reset; FAKE_KEY_DELETE_RC=1 run_remove
check "a key delete that fails: returns 1" "1" "$RC"
check "and warns the key may still exist" "1" "$(grep -c '^WARNING: the throwaway key' <<<"$OUT")"
check "and names it by id" "1" "$(grep -c 'GKremover' <<<"$OUT")"

# --- the removal stops if a bucket cannot be proven gone ---------------------------

reset; FAKE_INFO_STILL_OK="$OLD_UPLOAD" run_remove
check "a delete that leaves 'bucket info' succeeding: refuses" "1" "$RC"
check "and names the upload bucket" "1" "$(grep -c "$OLD_UPLOAD still exists" <<<"$OUT")"
check "and never reaches the lake bucket's delete" "0" "$(calls "bucket delete --yes $OLD\$")"
check "and writes no removed.env" "0" "$([ -f "$REMOVED" ] && echo 1 || echo 0)"

reset; FAKE_LIST_STILL_NAMES="$OLD_UPLOAD" run_remove
check "a delete still named in 'bucket list': refuses" "1" "$RC"
check "and names it" "1" "$(grep -c "still named in 'garage bucket list'" <<<"$OUT")"

# --- the usage text -------------------------------------------------------------

range="$(grep -o "sed -n '3,[0-9]*p'" scripts/lake-skeleton.sh | head -1 | grep -o '3,[0-9]*')"
usage="$(sed -n "${range}p" scripts/lake-skeleton.sh)"
check "the usage text names remove-old-buckets" "1" "$(grep -c 'lake-skeleton.sh remove-old-buckets' <<<"$usage")"
check "and ends at the end of its block, not inside an entry" "#" "$(sed -n "$((${range#3,} + 1))p" scripts/lake-skeleton.sh)"
check "the dispatch routes remove-old-buckets to the verb" "1" \
  "$(grep -c 'remove_old_buckets || exit 1' scripts/lake-skeleton.sh)"

# --- suite 2 (container): the check and the delete themselves ----------------------

echo
. tests/unit_python.sh
EXT_DIR="${LAKE_DUCKDB_EXT_DIR:-$HOME/.duckdb/extensions}"
if ! command -v docker >/dev/null 2>&1 || ! command docker info >/dev/null 2>&1; then
  echo "[SKIP] docker not available; cannot run the remove-old-buckets round-trip" >&2
else
  IMAGE="$(unit_python_image)" || exit 1
  echo "Running the remove-old-buckets round-trip in ${IMAGE} ..."
  if command docker run --rm \
       -v "$PWD:/repo:ro" -v "$EXT_DIR:/root/.duckdb/extensions:ro" -w /repo "$IMAGE" \
       sh -c "python tests/lake_remove_old_buckets_roundtrip.py"; then
    pass "the remove-old-buckets round-trip"
  else
    fail "the remove-old-buckets round-trip"
  fi
fi

echo
echo "remove-old-buckets: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
