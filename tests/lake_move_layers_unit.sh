#!/usr/bin/env bash
set -uo pipefail

# Unit tests for `lake-skeleton.sh move-layers` (system_3 #12991-A2), which
# moves a lake from the single-bucket layout into one bucket per layer.
#
# Two suites:
#
#   1. the verb's fence, on the host with no docker: lake-skeleton.sh is
#      sourced, and compose, docker, the Garage bootstrap and the final
#      up/verify are stubbed to record what reaches them. These cases assert
#      what the verb refuses, and that the env file names the layer buckets
#      only once move_layers.py has finished.
#
#   2. tests/lake_move_layers_roundtrip.py, in the unit image (tests/unit-python): the move
#      itself against moto S3 and a real DuckLake catalog. The full move, a
#      corrupted copy that stops before the catalog, an interrupted copy that
#      resumes without copying twice, a death after commit (a), and the
#      module's own refusals.
#
# Every byte here is synthetic. Nothing reads or writes a served lake.
#
# Usage: ./tests/lake_move_layers_unit.sh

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
DEPLOY_ENV_FILE="$TMPDIR_TEST/absent-deploy.env"
MARKER="$ROOT/$LAYERS_MARKER"
RUN_DIR="$ROOT/$LAYERS_RUN_DIR"

# --- stubs --------------------------------------------------------------------
# compose records each call. A `run` also records the five bucket names it
# was handed and whether the env file named a raw bucket at that moment, then
# answers $FAKE_RUN_RC.
compose() {
  echo "compose $*" >> "$CALLS"
  case " $* " in
    *" run "*)
      echo "run-env landing=${LAKE_S3_LANDING_BUCKET:-} raw=${LAKE_S3_RAW_BUCKET:-}" \
           "staging=${LAKE_S3_STAGING_LAYER_BUCKET:-} intermediate=${LAKE_S3_INTERMEDIATE_BUCKET:-}" \
           "curated=${LAKE_S3_CURATED_BUCKET:-}" >> "$CALLS"
      echo "run-envfile-raw=$(grep -c '^LAKE_S3_RAW_BUCKET=' "$ENV_FILE")" >> "$CALLS"
      return "${FAKE_RUN_RC:-0}"
      ;;
  esac
  return 0
}
wait_healthy() { return 0; }
bootstrap_garage() { echo "bootstrap" >> "$CALLS"; }
# docker ps answers one id for the service named in $FAKE_RUNNING.
docker() {
  echo "docker $*" >> "$CALLS"
  if [ "$1" = "ps" ] && [ -n "${FAKE_RUNNING:-}" ]; then
    case "$*" in *"com.docker.compose.service=$FAKE_RUNNING"*) echo "abc123" ;; esac
  fi
  return "${FAKE_DOCKER_RC:-0}"
}
# garage_cli records each call. `bucket info` prints Garage v2.3.0's key
# section (measured 2026-12-09), with $FAKE_KEYS_LEFT as a key still granted;
# FAKE_NO_KEY_SECTION drops the section, FAKE_DENY_RC fails a deny.
garage_cli() {
  echo "garage $*" >> "$CALLS"
  case "$*" in
    "bucket deny "*)
      echo "deny-envfile-raw=$(grep -c '^LAKE_S3_RAW_BUCKET=' "$ENV_FILE")" >> "$CALLS"
      return "${FAKE_DENY_RC:-0}"
      ;;
    "bucket info "*)
      printf '==== BUCKET INFORMATION ====\nGlobal alias:    %s\n\n' "${*##* }"
      if [ -z "${FAKE_NO_KEY_SECTION:-}" ]; then
        printf '==== KEYS FOR THIS BUCKET ====\nPermissions  Access key    Local aliases\n'
        [ -z "${FAKE_KEYS_LEFT:-}" ] || printf 'RW           GKstub  %s\n' "$FAKE_KEYS_LEFT"
      fi
      ;;
  esac
  return 0
}
explorer_env_sync() { echo "explorer-sync" >> "$CALLS"; }
move_layers_start() { echo "start" >> "$CALLS"; }
# The catalog lock (#14737): recorded, and refused when FAKE_LOCK_RC is set.
# The real psql coprocess is covered by tests/lake_skeleton_move_unit.sh.
catalog_lock_take() { echo "catalog-lock" >> "$CALLS"; return "${FAKE_LOCK_RC:-0}"; }

OLD_ENV="LAKE_S3_BUCKET=lake-skeleton-bronze
LAKE_S3_STAGING_BUCKET=lake-skeleton-staging
LAKE_S3_ACCESS_KEY=GKstub"

reset() {
  rm -rf "$ROOT"
  mkdir -p "$ROOT"
  printf '%s\n' "$1" > "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  : > "$CALLS"
  unset FAKE_RUN_RC FAKE_RUNNING FAKE_DOCKER_RC FAKE_KEYS_LEFT FAKE_NO_KEY_SECTION FAKE_DENY_RC
}
calls() { grep -c "$1" "$CALLS"; }
run_move() { MOVE_RC=0; MOVE_OUT="$( move_layers 2>&1 )" || MOVE_RC=$?; }

# --- the refusals before anything starts ---------------------------------------

reset "$OLD_ENV"
rm -f "$ENV_FILE"
run_move
check "no env file: refuses" "1" "$MOVE_RC"
check "no env file: no compose call" "0" "$(calls '^compose')"

reset "$OLD_ENV
LAKE_S3_RAW_BUCKET=lake-raw"
run_move
check "an env file that already names a raw bucket: refuses, nothing to move" "1" "$MOVE_RC"
check "and writes no marker" "1" "$([ -e "$MARKER" ] || echo 1)"
check "and starts nothing" "0" "$(calls '^compose')"

reset "LAKE_S3_ACCESS_KEY=GKstub"
run_move
check "an env file with no LAKE_S3_BUCKET: refuses" "1" "$MOVE_RC"

reset "LAKE_S3_BUCKET=lake-skeleton-bronze"
run_move
check "no LAKE_S3_STAGING_BUCKET (the uploads cannot be found): refuses" "1" "$MOVE_RC"
check "and starts nothing" "0" "$(calls '^compose')"

reset "LAKE_S3_BUCKET=lake-raw
LAKE_S3_STAGING_BUCKET=lake-skeleton-staging"
run_move
check "an old bucket named as a new layer's bucket: refuses" "1" "$MOVE_RC"
check "and writes no marker" "1" "$([ -e "$MARKER" ] || echo 1)"
check "and starts nothing" "0" "$(calls '^compose')"

reset "LAKE_S3_BUCKET=lake-old
LAKE_S3_STAGING_BUCKET=lake-old"
run_move
check "the two old buckets the same: refuses" "1" "$MOVE_RC"

reset "$OLD_ENV"
printf 'MOVE_OLD_BUCKET=lake-skeleton-bronze\n' > "$MARKER"
run_move
check "a marker that names only one old bucket: refuses" "1" "$MOVE_RC"
check "and starts nothing" "0" "$(calls '^compose')"

# --- a lake writer runs ---------------------------------------------------------

for svc in duckdb promoter-normal staging-lister gmail-linker explorer-api; do
  reset "$OLD_ENV"
  export FAKE_RUNNING="$svc"
  run_move
  check "$svc runs: refuses" "1" "$MOVE_RC"
  check "$svc runs: move_layers.py is not run" "0" "$(calls ' run ')"
  check "$svc runs: the marker this run wrote is taken back" "1" "$([ -e "$MARKER" ] || echo 1)"
  check "$svc runs: the env file is unchanged" "$OLD_ENV" "$(cat "$ENV_FILE")"
done
unset FAKE_RUNNING

reset "$OLD_ENV"
export FAKE_DOCKER_RC=1
run_move
check "docker cannot list containers: refuses" "1" "$MOVE_RC"
check "docker cannot list containers: move_layers.py is not run" "0" "$(calls ' run ')"
unset FAKE_DOCKER_RC

# The writers are checked after the marker is written, so a cron fire that
# passed layout_check just before it is still seen; and after garage starts.
body="$(declare -f move_layers)"
lock_at="$(grep -n 'flock -w 600 9' <<<"$body" | head -n 1 | cut -d: -f1)"
marker_at="$(grep -n 'MOVE_OLD_BUCKET=%s' <<<"$body" | head -n 1 | cut -d: -f1)"
writers_at="$(grep -n 'lake_writers_running' <<<"$body" | head -n 1 | cut -d: -f1)"
run_at="$(grep -n 'move_layers.py run' <<<"$body" | head -n 1 | cut -d: -f1)"
if [ -n "$lock_at" ] && [ -n "$marker_at" ] && [ -n "$writers_at" ] && [ -n "$run_at" ] &&
   [ "$lock_at" -lt "$marker_at" ] && [ "$marker_at" -lt "$writers_at" ] && [ "$writers_at" -lt "$run_at" ]; then
  pass "order: the promotion lock, then the marker, then the writer check, then the move"
else
  fail "order: lock $lock_at, marker $marker_at, writers $writers_at, move $run_at"
fi

# --- the catalog lock (system_3 #14737) ---------------------------------------------
# Taken after the stack starts (the lock lives in the catalog) and before the
# writers check, as the verb runs, not only as its text reads.
reset "$OLD_ENV"
run_move
up_at="$(grep -n -m1 '^compose up -d garage catalog' "$CALLS" | cut -d: -f1)"
clock_at="$(grep -n -m1 '^catalog-lock$' "$CALLS" | cut -d: -f1)"
ps_at="$(grep -n -m1 '^docker ps' "$CALLS" | cut -d: -f1)"
if [ -n "$up_at" ] && [ -n "$clock_at" ] && [ -n "$ps_at" ] &&
   [ "$up_at" -lt "$clock_at" ] && [ "$clock_at" -lt "$ps_at" ]; then
  pass "catalog lock: taken after the catalog starts and before the writers check"
else
  fail "catalog lock order: up $up_at, lock $clock_at, writers $ps_at"
fi
reset "$OLD_ENV"
export FAKE_LOCK_RC=1
run_move
check "catalog lock refused: refuses" "1" "$MOVE_RC"
check "catalog lock refused: move_layers.py is not run" "0" "$(calls ' run ')"
check "catalog lock refused: the marker this run wrote is taken back" "1" "$([ -e "$MARKER" ] || echo 1)"
check "catalog lock refused: the env file is unchanged" "$OLD_ENV" "$(cat "$ENV_FILE")"
unset FAKE_LOCK_RC
# Negative control: a move_layers with the take cut out runs to the move with no lock.
eval "$(declare -f move_layers | sed 's/^\( *\)if ! catalog_lock_take; then$/\1if false; then/' |
        sed '1s/^move_layers /move_layers_neg /')"
reset "$OLD_ENV"
# In a subshell, as run_move: the verb's flock on fd 9 must end with it.
MOVE_RC=0; ( move_layers_neg ) >/dev/null 2>&1 || MOVE_RC=$?
check "negative control: with the take removed, no lock is recorded, so the order check can go red" \
  "0" "$(calls '^catalog-lock$')"
unset -f move_layers_neg

# --- the move fails part way ------------------------------------------------------

reset "$OLD_ENV"
export FAKE_RUN_RC=1
run_move
check "move_layers.py fails: refuses" "1" "$MOVE_RC"
check "move_layers.py fails: the marker stays" "0" "$([ -e "$MARKER" ]; echo $?)"
check "move_layers.py fails: the marker holds the old lake bucket" "lake-skeleton-bronze" \
  "$(env_file_value "$MARKER" MOVE_OLD_BUCKET)"
check "move_layers.py fails: the env file is unchanged" "$OLD_ENV" "$(cat "$ENV_FILE")"
check "move_layers.py fails: no up or verify" "0" "$(calls '^start')"
rc=0; ( layout_check ) 2>/dev/null || rc=$?
check "while the marker is there, layout_check refuses every other lake verb" "1" "$rc"
rc=0; out="$( layout_check 2>&1 )" || rc=$?
check "and its message names move-layers" "1" "$(grep -c 'move-layers' <<<"$out")"
unset FAKE_RUN_RC

# --- resumed, it finishes -------------------------------------------------------

: > "$CALLS"
run_move
check "resumed: succeeds" "0" "$MOVE_RC"
check "resumed: says it resumes" "1" "$(grep -c 'resuming the move' <<<"$MOVE_OUT")"
check "resumed: bootstrap runs before the move" "bootstrap" \
  "$(grep -E '^(bootstrap|compose .* run )' "$CALLS" | head -n 1)"
run_line="$(grep '^compose .* run ' "$CALLS")"
check "the move is move_layers.py run, in the duckdb client" "1" \
  "$(grep -c -- '--profile client run --rm .* duckdb /work/lake/move_layers.py run --run-dir /move$' <<<"$run_line")"
check "it is handed the old buckets" "1" \
  "$(grep -c -- '-e MOVE_OLD_BUCKET=lake-skeleton-bronze -e MOVE_OLD_LANDING_BUCKET=lake-skeleton-staging' <<<"$run_line")"
check "it is handed the run directory under ROOT" "1" "$(grep -c -- "-v $RUN_DIR:/move" <<<"$run_line")"
check "it is handed the five layer buckets" \
  "run-env landing=lake-landing raw=lake-raw staging=lake-staging intermediate=lake-intermediate curated=lake-curated" \
  "$(grep '^run-env ' "$CALLS")"
check "while it runs, the env file names no raw bucket yet" "run-envfile-raw=0" "$(grep '^run-envfile-raw' "$CALLS")"
for key in LAKE_S3_LANDING_BUCKET LAKE_S3_RAW_BUCKET LAKE_S3_STAGING_LAYER_BUCKET \
           LAKE_S3_INTERMEDIATE_BUCKET LAKE_S3_CURATED_BUCKET; do
  check "afterwards, the env file names $key" "1" "$(grep -c "^$key=lake-" "$ENV_FILE")"
done
check "the marker is gone" "1" "$([ -e "$MARKER" ] || echo 1)"
for b in lake-skeleton-bronze lake-skeleton-staging; do
  for k in "$KEY_NAME" "$RO_KEY_NAME" "$STAGING_KEY_NAME" "$LISTER_KEY_NAME"; do
    check "key $k loses read, write and owner on the old bucket $b" "1" \
      "$(grep -cx "garage bucket deny --read --write --owner $b --key $k" "$CALLS")"
  done
  check "and the grants on $b are read back" "1" "$(grep -cx "garage bucket info $b" "$CALLS")"
done
check "the grants are revoked after the move, before the env file names a raw bucket" \
  "run deny-envfile-raw=0" \
  "$(grep -oE '^(compose .* run |deny-envfile-raw=[0-9])' "$CALLS" | sed 's/^compose .* run $/run/' | awk '!seen[$0]++' | tr '\n' ' ' | sed 's/ $//')"
check "the old names are kept in the run directory" "lake-skeleton-bronze lake-skeleton-staging" \
  "$(env_file_value "$RUN_DIR/moved-from.env" MOVE_OLD_BUCKET) $(env_file_value "$RUN_DIR/moved-from.env" MOVE_OLD_LANDING_BUCKET)"
check "up and verify run once" "1" "$(calls '^start')"
check "with no deploy .env here, the explorer sync is skipped" "0" "$(calls '^explorer-sync')"
rc=0; ( layout_check ) 2>/dev/null || rc=$?
check "after the move, layout_check passes" "0" "$rc"

# A run that died after the env file was written, before the marker moved:
# the env names the layer buckets and the marker is still there.
reset "$OLD_ENV"
mkdir -p "$RUN_DIR"
printf 'MOVE_OLD_BUCKET=lake-skeleton-bronze\nMOVE_OLD_LANDING_BUCKET=lake-skeleton-staging\n' > "$MARKER"
layout_env_write
rc=0; ( layout_check ) 2>/dev/null || rc=$?
check "the env file names the layer buckets but the marker is there: layout_check still refuses" "1" "$rc"
run_move
check "died after the env write: a second run finishes it" "0" "$MOVE_RC"
check "and the marker is gone" "1" "$([ -e "$MARKER" ] || echo 1)"

# A resumed run that finds a writer keeps the marker it did not write.
reset "$OLD_ENV"
printf 'MOVE_OLD_BUCKET=lake-skeleton-bronze\nMOVE_OLD_LANDING_BUCKET=lake-skeleton-staging\n' > "$MARKER"
export FAKE_RUNNING="explorer-api"
run_move
check "resumed with a writer running: refuses" "1" "$MOVE_RC"
check "resumed with a writer running: the earlier run's marker stays" "0" "$([ -e "$MARKER" ]; echo $?)"
unset FAKE_RUNNING

# With a deploy .env, the explorer's copy is synced before the marker goes.
reset "$OLD_ENV"
DEPLOY_ENV_FILE="$TMPDIR_TEST/deploy.env"
: > "$DEPLOY_ENV_FILE"
run_move
check "with a deploy .env: the explorer sync runs" "1" "$(calls '^explorer-sync')"
explorer_env_sync() { echo "explorer-sync" >> "$CALLS"; return 1; }
reset "$OLD_ENV"
run_move
check "the explorer sync fails: refuses" "1" "$MOVE_RC"
check "the explorer sync fails: the marker stays, so a re-run syncs again" "0" "$([ -e "$MARKER" ]; echo $?)"
check "the explorer sync fails: no up or verify" "0" "$(calls '^start')"
DEPLOY_ENV_FILE="$TMPDIR_TEST/absent-deploy.env"

# --- the old buckets' grants (security, #13785) ---------------------------------

for case in "FAKE_KEYS_LEFT=some-other-key:a key still holds a grant" \
            "FAKE_NO_KEY_SECTION=1:bucket info shows no key section" \
            "FAKE_DENY_RC=1:a deny fails"; do
  reset "$OLD_ENV"
  export "${case%%:*}"
  label="${case#*:}"
  run_move
  check "$label: refuses" "1" "$MOVE_RC"
  check "$label: the env file still names no raw bucket" "0" "$(grep -c '^LAKE_S3_RAW_BUCKET=' "$ENV_FILE")"
  check "$label: the marker stays, so a re-run revokes again" "0" "$([ -e "$MARKER" ]; echo $?)"
  check "$label: no up or verify" "0" "$(calls '^start')"
  unset "${case%%=*}"
done
reset "$OLD_ENV"
export FAKE_KEYS_LEFT=some-other-key
run_move
check "a key left on an old bucket is named" "1" "$(grep -c 'GKstub  some-other-key' <<<"$MOVE_OUT")"
unset FAKE_KEYS_LEFT

# --- the split and the wiring --------------------------------------------------

# bootstrap_garage itself (the real one, garage_cli stubbed) must not name the
# layer buckets: `move-layers` runs it before anything is copied.
unset -f bootstrap_garage
# shellcheck disable=SC1091
source <(sed -n '/^bootstrap_garage() {/,/^}/p' ./scripts/lake-skeleton.sh)
reset "LAKE_S3_ACCESS_KEY=GKstub"
(
  garage_cli() {
    case "$*" in
      "status") echo "0123456789abcdef  host  dc1  50G" ;;
      "key info "*) printf 'Key ID: GKstub\nSecret key: stubsecret\n' ;;
    esac
  }
  bootstrap_garage > /dev/null 2>&1
)
check "bootstrap_garage writes no layer bucket name" "0" \
  "$(grep -c '^LAKE_S3_\(LANDING\|RAW\|STAGING_LAYER\|INTERMEDIATE\|CURATED\)_BUCKET=' "$ENV_FILE")"
check "but still writes the keys" "1" "$(grep -c '^LAKE_S3_STAGING_LISTER_ACCESS_KEY=GKstub' "$ENV_FILE")"
up_body="$(sed -n '/^  up)$/,/^    ;;$/p' ./scripts/lake-skeleton.sh)"
check "up writes the bucket names right after the bootstrap" "1" \
  "$(grep -A1 '^    bootstrap_garage$' <<<"$up_body" | grep -c '^    layout_env_write$')"
check "the verb is dispatched" "1" "$(grep -c '^    move_layers || exit 1$' ./scripts/lake-skeleton.sh)"
check "destroy's guard knows the move's marker and run directory" "1" \
  "$(grep -c '"\$LAYERS_MARKER"|"\$LAYERS_RUN_DIR"' ./scripts/lake-skeleton.sh)"
check "the usage text lists move-layers" "1" "$(sed -n '3,/^set -euo pipefail$/p' ./scripts/lake-skeleton.sh | grep -c 'lake-skeleton.sh move-layers')"

# lake_writers_running itself, with the docker stub.
: > "$CALLS"
check "no writer runs: prints nothing" "" "$(lake_writers_running)"
check "each lake service and explorer-api are asked about" "5" "$(calls '^docker ps')"
FAKE_RUNNING=gmail-linker
check "a writer runs: it is named" "gmail-linker" "$(lake_writers_running)"
unset FAKE_RUNNING

# --- suite 2 (container): the move itself ----------------------------------------

echo
. tests/unit_python.sh
EXT_DIR="${LAKE_DUCKDB_EXT_DIR:-$HOME/.duckdb/extensions}"
if ! command -v docker >/dev/null 2>&1 || ! command docker info >/dev/null 2>&1; then
  echo "[SKIP] docker not available; cannot run the move round-trip" >&2
else
  # duckdb pinned to the lake client image's own version (Dockerfile-LakeDuckDB),
  # with the host's cached extensions, as tests/lake_gmail_link_unit.sh does.
  IMAGE="$(unit_python_image)" || exit 1
  echo "Running the move round-trip in ${IMAGE} ..."
  if command docker run --rm \
       -v "$PWD:/repo:ro" -v "$EXT_DIR:/root/.duckdb/extensions:ro" -w /repo "$IMAGE" \
       sh -c "python tests/lake_move_layers_roundtrip.py"; then
    pass "the move round-trip"
  else
    fail "the move round-trip"
  fi
fi

echo
echo "move-layers: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
