#!/usr/bin/env bash
#
# Test surface for the staging promotion runner, scripts/lake_promote_staging.py.
# Task #9758 (#9546-A2), child E2 of the explorer-upload epic #4121 (#9546).
#
# Two suites, mirroring tests/lake_ingest_unit.sh's split exactly:
#
#   1. tests/lake_promote_staging_roundtrip.py — drives the runner end-to-end
#      against moto S3 and a real DuckDB. Needs cryptography + boto3 + moto +
#      duckdb, none of which the cell's host python carries, so it runs in
#      the unit image (tests/unit-python), same as tests/lake_ingest_unit.sh.
#
#   2. the static checks below — run on the host, no docker. They assert the
#      structural property the round-trip cannot: that the runner still
#      IMPORTS the catalog contract, the envelope gate and lake_ingest.py's
#      catalog-store wrapper rather than growing its own copies.
#
# Every KEK exercised here is an EPHEMERAL synthetic key generated inside the
# test process, and every fixture byte is obviously-fake. No production key
# material is touched and nothing is persisted.
#
# Usage: ./tests/lake_promote_staging_unit.sh
#   Requires docker for suite 1. The Python is tests/unit-python's image (tests/unit_python.sh).

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

. tests/unit_python.sh
fails=0

pass() { echo "  [PASS] $1"; }
fail() { echo "  [FAIL] $1${2:+ — $2}"; fails=$((fails + 1)); }

# --- suite 2 (host): the runner consumes the contracts, it does not fork them --

echo "static: the runner reuses the shared contracts:"

if grep -q '^from envelope_store import encrypt_for_storage_stream' scripts/lake_promote_staging.py; then
  pass "lake_promote_staging.py encrypts through envelope_store's streaming storage gate"
else
  fail "lake_promote_staging.py does not import encrypt_for_storage_stream" \
       "the crypto must come from scripts/kek, not be re-derived"
fi

if grep -q '^import catalog' scripts/lake_promote_staging.py; then
  pass "lake_promote_staging.py imports the catalog contract"
else
  fail "lake_promote_staging.py does not import the catalog contract" \
       "it must use catalog.asset_row / catalog.run_row"
fi

if grep -qE '^from lake_ingest import .*DuckDBCatalogStore' scripts/lake_promote_staging.py; then
  pass "lake_promote_staging.py reuses lake_ingest.py's catalog-store wrapper"
else
  fail "lake_promote_staging.py does not import DuckDBCatalogStore from lake_ingest" \
       "a second catalog-store implementation could drift from the first (#4270)"
fi

if grep -qE 'AESGCM|Cipher\(|from cryptography' scripts/lake_promote_staging.py; then
  fail "lake_promote_staging.py contains cryptography primitives" \
       "all object crypto belongs in scripts/kek/dek_envelope.py (#4133)"
else
  pass "lake_promote_staging.py contains no cryptography primitives of its own"
fi

if grep -qE '^\s*sha256 VARCHAR, object_key VARCHAR' scripts/lake_promote_staging.py; then
  fail "lake_promote_staging.py re-declares the asset_inventory DDL inline" \
       "it must use catalog.ASSET_INVENTORY_COLUMNS"
else
  pass "lake_promote_staging.py does not re-declare the asset_inventory DDL"
fi

for mount in \
  './scripts/lake_promote_staging.py:/work/promote.py:ro' \
  './scripts/lake_ingest.py:/work/lake_ingest.py:ro' \
  ':/scratch-spool'
do
  if grep -qF "$mount" docker-compose.lake-skeleton.yml; then
    pass "compose mounts ${mount}"
  else
    fail "compose does not mount ${mount}" "the promoter will fail inside the container"
  fi
done

if grep -q 'promote)' scripts/lake-skeleton.sh; then
  pass "lake-skeleton.sh exposes the promote verb"
else
  fail "lake-skeleton.sh has no promote verb" "the compose invocation would be unreproducible"
fi

if grep -q 'promote-spool' scripts/lake-skeleton.sh; then
  pass "lake-skeleton.sh creates the promote spool directory on 'up'"
else
  fail "lake-skeleton.sh does not create the promote-spool directory" \
       "the promoter's spool mount would be an empty root-owned dir on first run"
fi

# The no-key mode (system_3 #12233, design c80735): the cron's run goes to its
# own service, which can hold no key, and both modes share one lock.
promoter_block="$(awk '/^  promoter-normal:$/{on=1; next} on && /^  [a-z][a-z-]*:$/{exit} on' \
  docker-compose.lake-skeleton.yml)"
if [ -n "$promoter_block" ]; then
  pass "compose has a promoter-normal service"
else
  fail "compose has no promoter-normal service" "the cron's run would hold the KEK mount"
fi
if printf '%s\n' "$promoter_block" | grep -qE 'KEK|lake_kek|/run/secrets|scratch-spool'; then
  fail "promoter-normal carries a KEK variable, a KEK mount or the spool"
else
  pass "promoter-normal carries no KEK variable, no KEK mount and no spool"
fi
if printf '%s\n' "$promoter_block" | grep -qE 'EXPLORER_|LISTER|GMAIL_LINKER|LAKE_CATALOG_RO_DSN'; then
  fail "promoter-normal carries another service's credentials"
else
  pass "promoter-normal carries no other service's credentials"
fi
for mount in \
  './scripts/lake_promote_staging.py:/work/promote.py:ro' \
  './scripts/lake_ingest.py:/work/lake_ingest.py:ro' \
  './scripts/kek:/work/kek:ro' \
  './scripts/lake:/work/lake:ro'
do
  if printf '%s\n' "$promoter_block" | grep -qF -- "$mount"; then
    pass "promoter-normal mounts ${mount}"
  else
    fail "promoter-normal does not mount ${mount}"
  fi
done
# system_3 #14289: the cron's run joins garage's network namespace, so it
# adds no veth to the lake bridge. A container that joined the bridge every 5
# minutes made every Chromium on the host abort its requests in flight.
if printf '%s\n' "$promoter_block" | grep -qE '^    network_mode: service:garage$' \
   && ! printf '%s\n' "$promoter_block" | grep -qE '^    networks:'; then
  pass "promoter-normal runs in garage's network namespace, with no network of its own"
else
  fail "promoter-normal joins a network of its own" \
       "each run would add and remove a veth on the lake bridge (system_3 #14289)"
fi
promote_verb="$(awk '/^  promote\)$/{on=1} on; on && /^    ;;$/{exit}' scripts/lake-skeleton.sh)"
if printf '%s\n' "$promote_verb" | grep -qF -- '--profile client run --rm promoter-normal /work/promote.py'; then
  pass "promote --normal-only runs in promoter-normal"
else
  fail "promote --normal-only does not run in promoter-normal"
fi
# C4 (security c80736 on #12233): the lock is taken above stage_real_kek, so a
# keyed run waiting on it waits with no key staged.
lock_line="$(grep -n 'exec 9>"\$promote_lock"' scripts/lake-skeleton.sh | head -1 | cut -d: -f1 || true)"
stage_line="$(grep -n '^  stage_real_kek$' scripts/lake-skeleton.sh | head -1 | cut -d: -f1 || true)"
if [ -n "$lock_line" ] && [ -n "$stage_line" ] && [ "$lock_line" -lt "$stage_line" ] \
   && grep -qF 'flock -n 9' scripts/lake-skeleton.sh && grep -qF 'flock -w 600 9' scripts/lake-skeleton.sh; then
  pass "both promote modes take the promotion lock, above stage_real_kek"
else
  fail "the promotion lock is not taken above stage_real_kek" "lock ${lock_line:-none}, stage ${stage_line:-none}"
fi
# C1: the rendered service, not just its text. No interpolation: it needs no
# env file and renders no value.
if command -v docker >/dev/null 2>&1; then
  rendered="$(docker compose -f docker-compose.lake-skeleton.yml config --no-interpolate --format json 2>/dev/null || true)"
  verdict="$(printf '%s' "$rendered" | python3 -c '
import json, sys
svc = json.load(sys.stdin)["services"]["promoter-normal"]
env = svc.get("environment") or {}
names = list(env) if isinstance(env, dict) else [e.split("=", 1)[0] for e in env]
vols = [v.get("target", "") if isinstance(v, dict) else str(v) for v in svc.get("volumes") or []]
bad = [n for n in names if "KEK" in n] + [v for v in vols if "lake_kek" in v or v == "/scratch-spool"]
# system_3 #14289: no interface of its own on the lake bridge.
if svc.get("network_mode") != "service:garage" or svc.get("networks"):
    bad.append("network_mode %r, networks %r" % (svc.get("network_mode"), svc.get("networks")))
print("ok" if not bad else "bad: " + ", ".join(bad))
' 2>&1 || true)"
  if [ "$verdict" = "ok" ]; then
    pass "compose config: promoter-normal has no LAKE_KEK* variable, no key or spool mount, and garage's network"
  else
    fail "compose config: promoter-normal carries key material or a network of its own" "$verdict"
  fi
else
  fail "docker not available; cannot render promoter-normal with compose config"
fi

if grep -qF 'if not args.normal_only:' scripts/lake_promote_staging.py; then
  pass "main() skips both key loaders in the normal-only mode"
else
  fail "main() does not guard the key loaders on --normal-only"
fi

if [ -f docs/data-lake-design/STAGING_PROMOTION.md ]; then
  pass "the staged-object layout and manifest schema are documented"
else
  fail "docs/data-lake-design/STAGING_PROMOTION.md is missing"
fi

# --- the verb, with a fake docker (security c80736 C1 and C4 on #12233) ------
#
# A shim on PATH records each `docker compose ... run` and whether a KEK
# variable reached it. The runtime dir is a fresh directory on tmpfs, so
# `stage_real_kek` would really write its `lake_kek.*` file there: a file
# appearing is the failure these checks look for.

RUNTIME_PARENT=""
for candidate in "/run/user/$(id -u)" /dev/shm; do
  if [ -d "$candidate" ] && [ -w "$candidate" ] \
     && [ "$(stat -f -c %T "$candidate" 2>/dev/null)" = "tmpfs" ]; then
    RUNTIME_PARENT="$candidate"
    break
  fi
done
if [ -z "$RUNTIME_PARENT" ]; then
  fail "no writable tmpfs for the verb checks" "they would prove nothing on a plain disk"
else
  VERB_TMP="$(mktemp -d)"
  VERB_RUNTIME="$(mktemp -d -p "$RUNTIME_PARENT" lake-promote-test.XXXXXX)"
  mkdir -p "$VERB_TMP/bin"
  cat > "$VERB_TMP/bin/docker" <<'SHIM'
#!/usr/bin/env bash
# The image build before each run (security c97160 condition 2, #14737);
# DOCKER_FAKE_BUILD_RC fails it.
if [[ "$*" == *" build -q promoter-normal"* ]]; then
  echo "BUILD: $*" >> "$DOCKER_FAKE_LOG"
  exit "${DOCKER_FAKE_BUILD_RC:-0}"
fi
if [[ "$*" == *" run --rm "* ]]; then
  hex="unset"; file="unset"
  [[ -n "${LAKE_KEK_HEX:-}" ]] && hex="SET"
  [[ -n "${LAKE_KEK_FILE_HOST:-}" ]] && file="SET"
  echo "hex=$hex file=$file RUN: $*" >> "$DOCKER_FAKE_LOG"
fi
exit 0
SHIM
  chmod +x "$VERB_TMP/bin/docker"
  run_verb() {
    : > "$VERB_TMP/docker.log"
    VERB_RC=0
    LAKE_KEK_HEX="feedfacefeedfacefeedfacefeedfacefeedfacefeedfacefeedfacefeedface" \
      LAKE_SKELETON_ROOT="$VERB_TMP/root" XDG_RUNTIME_DIR="$VERB_RUNTIME" \
      DOCKER_FAKE_LOG="$VERB_TMP/docker.log" PATH="$VERB_TMP/bin:$PATH" \
      timeout "$1" bash ./scripts/lake-skeleton.sh "${@:2}" >"$VERB_TMP/out.log" 2>&1 || VERB_RC=$?
  }
  kek_files() { find "$VERB_RUNTIME" -maxdepth 1 -name 'lake_kek.*' | wc -l; }

  # C1: a key in the cron's environment is never staged, never reaches docker.
  run_verb 60 promote --normal-only
  if [ "$VERB_RC" = 0 ] && grep -q '^hex=unset file=unset RUN: .*run --rm promoter-normal /work/promote.py --normal-only' \
       "$VERB_TMP/docker.log" && [ "$(kek_files)" = 0 ]; then
    pass "promote --normal-only with a key in the env: runs promoter-normal, no key reaches docker, no lake_kek file"
  else
    fail "promote --normal-only with a key in the env" \
         "rc=$VERB_RC files=$(kek_files) run=$(cat "$VERB_TMP/docker.log")"
  fi

  # The keyed run still goes to duckdb, with the key staged (not exported).
  run_verb 60 promote --dry-run
  if grep -q '^hex=unset file=SET RUN: .*run --rm duckdb /work/promote.py --dry-run' "$VERB_TMP/docker.log"; then
    pass "a keyed promote still runs in duckdb, the key staged as a file, LAKE_KEK_HEX unset at docker"
  else
    fail "a keyed promote did not reach duckdb as before" "$(cat "$VERB_TMP/docker.log")"
  fi

  # Security c97160 condition 2 (#14737): each run builds the client image
  # first, so a merged dependency is in the image before the code uses it.
  run_verb 60 promote --normal-only
  build_at="$(grep -n -m1 '^BUILD: ' "$VERB_TMP/docker.log" | cut -d: -f1)"
  run_at="$(grep -n -m1 'RUN: ' "$VERB_TMP/docker.log" | cut -d: -f1)"
  if [ "$VERB_RC" = 0 ] && [ -n "$build_at" ] && [ -n "$run_at" ] && [ "$build_at" -lt "$run_at" ]; then
    pass "promote builds the client image, then runs"
  else
    fail "promote does not build before it runs" "rc=$VERB_RC log=$(cat "$VERB_TMP/docker.log")"
  fi
  # A build that fails stops the verb: nothing runs on the image from before.
  for mode in --normal-only --dry-run; do
    DOCKER_FAKE_BUILD_RC=1 run_verb 60 promote "$mode"
    if [ "$VERB_RC" != 0 ] && ! grep -q 'RUN: ' "$VERB_TMP/docker.log" \
       && [ "$(grep -c 'promote: refused; the lake client image did not build' "$VERB_TMP/out.log")" = 1 ]; then
      pass "promote $mode with a failed build: refuses in one line, runs nothing"
    else
      fail "promote $mode with a failed build" "rc=$VERB_RC log=$(cat "$VERB_TMP/docker.log") out=$(cat "$VERB_TMP/out.log")"
    fi
  done
  # Negative control: the same failed build on a copy of the verb without the
  # build step reaches the run, so the check above can go red.
  NEG_TMP="$(mktemp -d)"
  cp -r scripts docker-compose.lake-skeleton.yml "$NEG_TMP/"
  /usr/bin/env python3 - "$NEG_TMP/scripts/lake-skeleton.sh" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p).read()
s2, n = re.subn(r"    if ! compose --progress quiet --profile client build -q promoter-normal >/dev/null; then\n.*?\n    fi\n",
                "", s, count=1, flags=re.S)
assert n == 1, "the build step was not found"
open(p, "w").write(s2)
PY
  : > "$VERB_TMP/docker.log"
  DOCKER_FAKE_BUILD_RC=1 LAKE_SKELETON_ROOT="$VERB_TMP/root" XDG_RUNTIME_DIR="$VERB_RUNTIME" \
    DOCKER_FAKE_LOG="$VERB_TMP/docker.log" PATH="$VERB_TMP/bin:$PATH" \
    timeout 60 bash "$NEG_TMP/scripts/lake-skeleton.sh" promote --normal-only >/dev/null 2>&1 || true
  if grep -q 'RUN: ' "$VERB_TMP/docker.log"; then
    pass "negative control: without the build step, a failed build would not stop the run"
  else
    fail "negative control: the copy without the build step did not reach the run"
  fi
  rm -rf "$NEG_TMP"

  # C4: with the lock held, a keyed run waits with no key staged, and a cron
  # fire skips in one line with no docker call.
  flock "$VERB_RUNTIME/lake-promote.lock" sleep 20 &
  holder=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    flock -n "$VERB_RUNTIME/lake-promote.lock" true 2>/dev/null || break
    sleep 0.2
  done
  # Counted DURING the wait, not after: the key file's cleanup is an EXIT
  # trap, which would remove it before an after-the-fact count could see it.
  ( run_verb 4 promote; echo "$VERB_RC" > "$VERB_TMP/keyed.rc" ) &
  waiter=$!
  sleep 2
  files_during_wait="$(kek_files)"
  wait "$waiter" || true
  VERB_RC="$(cat "$VERB_TMP/keyed.rc" 2>/dev/null || echo none)"
  if [ "$VERB_RC" = 124 ] && [ "$files_during_wait" = 0 ] && [ ! -s "$VERB_TMP/docker.log" ]; then
    pass "lock held: a keyed promote waits with no lake_kek file staged and no docker call"
  else
    fail "lock held: a keyed promote" "rc=$VERB_RC files during the wait=$files_during_wait"
  fi
  run_verb 10 promote --normal-only
  if [ "$VERB_RC" = 0 ] && [ ! -s "$VERB_TMP/docker.log" ] \
     && [ "$(grep -c 'promote --normal-only: skipped' "$VERB_TMP/out.log")" = 1 ]; then
    pass "lock held: promote --normal-only prints one skip line, exits 0, calls no docker"
  else
    fail "lock held: promote --normal-only" "rc=$VERB_RC out=$(cat "$VERB_TMP/out.log")"
  fi
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  rm -rf "$VERB_TMP" "$VERB_RUNTIME"
fi

# --- suite 1 (container): the runner actually works -------------------------

echo
if ! command -v docker >/dev/null 2>&1; then
  echo "[SKIP] docker not available; cannot run the promotion round-trip" >&2
else
  # Pinned to the lake client image's own versions (Dockerfile-LakeDuckDB's
  # LAKE_REQUIREMENTS line) — the same pin tests/lake_ingest_unit.sh uses, and
  # for the same reason (system_3 #8810, #9526: an unpinned duckdb wheel dies
  # with "Illegal instruction" on this CPU).
  IMAGE="$(unit_python_image)" || exit 1
  echo "Running the promotion round-trip in ${IMAGE} ..."
  docker run --rm \
    -v "$PWD:/repo:ro" \
    -w /repo \
    "$IMAGE" \
    sh -c "python tests/lake_promote_staging_roundtrip.py" || fails=$((fails + 1))
fi

echo
if [ "$fails" -eq 0 ]; then
  echo "[PASS] staging promotion runner: all checks passed"
  exit 0
fi
echo "[FAIL] staging promotion runner: $fails check(s) failed"
exit 1
