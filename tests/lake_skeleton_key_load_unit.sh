#!/usr/bin/env bash
#
# `lake-skeleton.sh lake-key-load` (system_3 #14103; security c83518
# condition 2 on #12990): after a restart the operator types the lake KEK
# once, and every holder in KEY_HOLDERS that is awaiting it gets it.
#
# The verb reads the key as explorer-decrypt-up does (key_preflight and
# key_read_checked, shared), then for each holder reads its state and:
# delivers to one that is awaiting the key and confirms `loaded <prefix>`;
# skips one already loaded with this key; names one holding another key, or
# off, or not answering, and sends it nothing. It recreates nothing.
#
# No real container starts. A fake `docker`, first on PATH, records each
# call's argv, the key variables in its environment, whether explorer-api's
# lock is held, and, for `accept_key`, what arrived on its stdin. Its /health
# answers come from FAKE_HEALTH_SEQ, one per /health call, `|`-separated, so
# a holder can read `awaiting_key` before delivery and `loaded` after. The
# verb runs under `script`, so its stdin is a terminal and the key is typed.
#
# The Gmail key holder (system_3 #14171) is the second holder. Its `state`
# answers come from FAKE_GMAIL_SEQ the same way, and default to DOWN, so the
# explorer-api cases see it as not running; its `accept` records its stdin.
#
# Usage: ./tests/lake_skeleton_key_load_unit.sh

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

TMPDIR_TEST="$(mktemp -d)"
RUNTIME_DIR="$(mktemp -d -p /dev/shm lake-key-load-unit.XXXXXX)"
trap 'rm -rf "$TMPDIR_TEST" "$RUNTIME_DIR"' EXIT

FAKE_BIN="$TMPDIR_TEST/bin"
DEPLOY_DIR="$TMPDIR_TEST/deploy"
mkdir -p "$FAKE_BIN" "$DEPLOY_DIR"

cat > "$FAKE_BIN/docker" <<'SHIM'
#!/usr/bin/env bash
# FAKE_HEALTH_SEQ: what each /health exec prints, in turn, `|`-separated;
#   the word DOWN makes that call fail with no output (not running).
# FAKE_ACCEPT_RC: accept_key's exit code (default 0).
# FAKE_GMAIL_SEQ / FAKE_GMAIL_ACCEPT_RC: the same, for gmail-holder.
n=$(( $(cat "$DOCKER_FAKE_LOG.n" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$DOCKER_FAKE_LOG.n"
stdin=""
case "$*" in
  *" accept_key"|*"/gmail_key_holder.py accept") stdin="$(cat)" ;;
esac
{
  echo "CALL: $n"
  echo "ARGV: $*"
  echo "CWD: $PWD"
  for v in LAKE_KEK_HEX LAKE_KEK_FILE LAKE_KEK_FILE_HOST EXPLORER_DECRYPT; do
    echo "$v: ${!v:-}"
  done
  if flock -n "$XDG_RUNTIME_DIR/explorer-api-decrypt.lock" true; then
    echo "LOCK: free"
  else
    echo "LOCK: held"
  fi
  case "$*" in *" accept_key"|*"/gmail_key_holder.py accept") echo "STDIN: $stdin" ;; esac
  echo "END"
} >> "$DOCKER_FAKE_LOG"
case "$*" in
  *" python -c "*)
    h=$(( $(cat "$DOCKER_FAKE_LOG.h" 2>/dev/null || echo 0) + 1 ))
    echo "$h" > "$DOCKER_FAKE_LOG.h"
    answer="$(printf '%s' "${FAKE_HEALTH_SEQ:-}" | cut -d'|' -f"$h")"
    if [ "$answer" = DOWN ] || [ -z "$answer" ]; then exit 1; fi
    printf '%s\n' "$answer"
    exit 0
    ;;
  *" accept_key") exit "${FAKE_ACCEPT_RC:-0}" ;;
  *" exec -T gmail-holder python "*" state")
    g=$(( $(cat "$DOCKER_FAKE_LOG.g" 2>/dev/null || echo 0) + 1 ))
    echo "$g" > "$DOCKER_FAKE_LOG.g"
    answer="$(printf '%s' "${FAKE_GMAIL_SEQ:-DOWN}" | cut -d'|' -f"$g")"
    if [ "$answer" = DOWN ] || [ -z "$answer" ]; then exit 1; fi
    printf '%s\n' "$answer"
    exit 0
    ;;
  *"/gmail_key_holder.py accept")
    rc="${FAKE_GMAIL_ACCEPT_RC:-0}"
    [ "$rc" = 0 ] && echo "loaded ${stdin:0:4}"
    exit "$rc"
    ;;
esac
exit 0
SHIM
chmod +x "$FAKE_BIN/docker"

# The same test key as lake_skeleton_explorer_decrypt_unit.sh: bytes 0..31,
# its fingerprint computed by Python's hashlib, not by the verb's pipe.
HEX="000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
FPR="$(python3 -c 'import hashlib; print(hashlib.sha256(bytes(range(32))).hexdigest()[:16])')"
[ "$FPR" = 630dcd2966c43366 ] || { echo "test key fingerprint is $FPR"; exit 1; }
OTHER_HEX="ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100"
LOG="$TMPDIR_TEST/docker.log"
OUT="$TMPDIR_TEST/out.log"

PASS=0
FAIL=0
check() {
  local label="$1" ok="$2"
  if [ "$ok" = yes ]; then
    PASS=$((PASS + 1)); echo "[PASS] $label"
  else
    FAIL=$((FAIL + 1)); echo "[FAIL] $label"
  fi
}
has() { grep -qF -- "$2" "$1" && echo yes || echo no; }
calls() { grep -c '^CALL: ' "$LOG" || true; }
accept_calls() { grep -c '^ARGV: .* accept_key$' "$LOG" || true; }
gmail_accept_calls() { grep -c '^ARGV: .*/gmail_key_holder.py accept$' "$LOG" || true; }
explorer_calls() { grep -c '^ARGV: .* explorer-api ' "$LOG" || true; }
GMAIL_ARGV_TAIL='--profile gmail-holder exec -T gmail-holder python /work/scripts/gmail/gmail_key_holder.py'
call_block() { awk -v n="$1" '$0=="CALL: "n{c=1} c{print} c&&/^END$/{exit}' "$LOG"; }
no_key_in_output() { grep -qiF "$HEX" "$OUT" && echo no || echo yes; }
no_key_in_argv() { grep '^ARGV: ' "$LOG" | grep -qiF "$HEX" && echo no || echo yes; }
no_key_in_env() { grep -E '^LAKE_KEK_(HEX|FILE|FILE_HOST): .' "$LOG" >/dev/null && echo no || echo yes; }

# run_verb <script> <typed> [VAR=value ...]: runs lake-key-load at a terminal,
# types <typed> once it asks for the key (nothing, if empty), and sets RC.
run_verb() {
  local script="$1" typed="$2"
  shift 2
  : > "$LOG"; rm -f "$LOG.n" "$LOG.h" "$LOG.g"; : > "$OUT"
  RC=0
  {
    if [ -n "$typed" ]; then
      for _ in $(seq 1 200); do
        grep -q 'not echoed' "$OUT" 2>/dev/null && break
        sleep 0.05
      done
      printf '%s\n' "$typed"
    fi
  } | env -u LAKE_KEK_HEX -u LAKE_KEK_FILE -u LAKE_KEK_FILE_HOST -u LAKE_KEK_FINGERPRINT \
      -u EXPLORER_DECRYPT -u EXPLORER_API_RESTART \
      SHELL=/bin/bash \
      LAKE_SKELETON_ROOT="$TMPDIR_TEST/root" \
      XDG_RUNTIME_DIR="$RUNTIME_DIR" \
      ASPIRANT_DEPLOY_DIR="$DEPLOY_DIR" \
      DOCKER_FAKE_LOG="$LOG" \
      PATH="$FAKE_BIN:$PATH" \
      "$@" script -qefc "bash $script lake-key-load" /dev/null >"$OUT" 2>&1 || RC=$?
}

# run_verb_locked: as run_verb, with explorer-api's lock held on fd 9 for the
# run, as the decrypt-off recovery unit holds it, and released after.
run_verb_locked() {
  exec 9>"$RUNTIME_DIR/explorer-api-decrypt.lock"
  flock -n 9
  run_verb "$@"
  flock -u 9
  exec 9>&-
}

# --- awaiting the key: delivered ---------------------------------------------

run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" \
  FAKE_HEALTH_SEQ="awaiting_key |loaded 630d"
check "awaiting: exit 0" "$([ "$RC" = 0 ] && echo yes || echo no)"
check "awaiting: says delivered, with the fingerprint's first 4 characters" \
  "$(has "$OUT" "explorer-api: delivered, the key 630d")"
check "awaiting: three explorer-api calls (state, accept_key, state)" "$([ "$(explorer_calls)" = 3 ] && echo yes || echo no)"
check "awaiting: one more call, gmail-holder's state, and nothing sent to it (not running)" \
  "$([ "$(calls)" = 4 ] && [ "$(gmail_accept_calls)" = 0 ] && has "$OUT" "gmail-holder: does not answer (not running?); skipped" | grep -qx yes && echo yes || echo no)"
check "awaiting: call 1 reads /health inside explorer-api" \
  "$(call_block 1 | grep -q '^ARGV: compose --profile explorer exec -T explorer-api python -c ' && echo yes || echo no)"
check "awaiting: call 2 is accept_key inside explorer-api" \
  "$(call_block 2 | grep -qx 'ARGV: compose --profile explorer exec -T explorer-api accept_key' && echo yes || echo no)"
check "awaiting: accept_key receives the typed key on its stdin, once" \
  "$(call_block 2 | grep -qxF "STDIN: $HEX" && [ "$(grep -c "^STDIN: " "$LOG")" = 1 ] && echo yes || echo no)"
check "awaiting: accept_key runs under explorer-api's lock" "$(call_block 2 | grep -qx 'LOCK: held' && echo yes || echo no)"
check "awaiting: runs from the deploy checkout" "$(call_block 2 | grep -qxF "CWD: $DEPLOY_DIR" && echo yes || echo no)"
check "awaiting: nothing is recreated" "$(grep -q '^ARGV: compose .* up ' "$LOG" && echo no || echo yes)"
check "awaiting: the key is in no argv" "$(no_key_in_argv)"
check "awaiting: the key is in no docker environment" "$(no_key_in_env)"
check "awaiting: the key is not in the output" "$(no_key_in_output)"
check "awaiting: the summary counts one holder" "$(has "$OUT" "delivered to 1 holder(s)")"

# A key typed as written down at the ceremony, in groups of 4.
GROUPED="$(printf '%s' "$HEX" | sed 's/..../& /g; s/ $//')"
run_verb ./scripts/lake-skeleton.sh "$GROUPED" LAKE_KEK_FINGERPRINT="${FPR^^}" \
  FAKE_HEALTH_SEQ="awaiting_key |loaded 630d"
check "grouped key, upper-case fingerprint: delivered" "$([ "$RC" = 0 ] && call_block 2 | grep -qxF "STDIN: $HEX" && echo yes || echo no)"

# --- already loaded with this key -----------------------------------------------

run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_HEALTH_SEQ="loaded 630d"
check "already loaded: exit 0" "$([ "$RC" = 0 ] && echo yes || echo no)"
check "already loaded: nothing sent" "$([ "$(accept_calls)" = 0 ] && echo yes || echo no)"
check "already loaded: says so" "$(has "$OUT" "explorer-api: already loaded with the key 630d")"
check "already loaded: the summary counts no holder" "$(has "$OUT" "delivered to 0 holder(s)")"

# --- loaded with another key ----------------------------------------------------

run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_HEALTH_SEQ="loaded beef"
check "another key: exit 1" "$([ "$RC" = 1 ] && echo yes || echo no)"
check "another key: nothing sent, nothing replaced" "$([ "$(accept_calls)" = 0 ] && echo yes || echo no)"
check "another key: names it" "$(has "$OUT" "explorer-api: holds another key (beef")"

# --- off, and not answering -------------------------------------------------------

run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_HEALTH_SEQ="off "
check "off: exit 0" "$([ "$RC" = 0 ] && echo yes || echo no)"
check "off: nothing sent" "$([ "$(accept_calls)" = 0 ] && echo yes || echo no)"
check "off: named and skipped" "$(has "$OUT" "explorer-api: runs without the key (decrypt off); skipped")"

run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_HEALTH_SEQ="DOWN"
check "not answering: exit 0" "$([ "$RC" = 0 ] && echo yes || echo no)"
check "not answering: nothing sent" "$([ "$(accept_calls)" = 0 ] && echo yes || echo no)"
check "not answering: named and skipped" "$(has "$OUT" "explorer-api: does not answer (not running?); skipped")"

# --- the lock is held: explorer-api is being brought back decrypt-off ----------

run_verb_locked ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_HEALTH_SEQ="awaiting_key "
check "lock held: exit 1" "$([ "$RC" = 1 ] && echo yes || echo no)"
check "lock held: nothing sent" "$([ "$(accept_calls)" = 0 ] && echo yes || echo no)"
check "lock held: says so" "$(has "$OUT" "is held, so it is being brought back")"

# --- the holder refuses, or does not confirm --------------------------------------

run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" \
  FAKE_HEALTH_SEQ="awaiting_key |awaiting_key " FAKE_ACCEPT_RC=2
check "accept_key refuses: exit 1" "$([ "$RC" = 1 ] && echo yes || echo no)"
check "accept_key refuses: says so, with its exit code" "$(has "$OUT" "explorer-api: refused the key (exit 2)")"
check "accept_key refuses: never says delivered" "$(grep -q 'explorer-api: delivered' "$OUT" && echo no || echo yes)"

run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" \
  FAKE_HEALTH_SEQ="awaiting_key |awaiting_key "
check "not confirmed: exit 1" "$([ "$RC" = 1 ] && echo yes || echo no)"
check "not confirmed: says what it read" "$(has "$OUT" "it reads 'awaiting_key ', expected 'loaded 630d'")"
check "not confirmed: never says delivered" "$(grep -q 'explorer-api: delivered' "$OUT" && echo no || echo yes)"

# --- the Gmail key holder (system_3 #14171) ----------------------------------------

run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" \
  FAKE_HEALTH_SEQ="DOWN" FAKE_GMAIL_SEQ="awaiting_key |loaded 630d"
check "gmail awaiting: exit 0" "$([ "$RC" = 0 ] && echo yes || echo no)"
check "gmail awaiting: says delivered" "$(has "$OUT" "gmail-holder: delivered, the key 630d")"
check "gmail awaiting: state, accept, state, each its own program inside gmail-holder" "$(
  [ "$(grep -c "^ARGV: compose .* $GMAIL_ARGV_TAIL state\$" "$LOG")" = 2 ] &&
  [ "$(grep -c "^ARGV: compose .* $GMAIL_ARGV_TAIL accept\$" "$LOG")" = 1 ] && echo yes || echo no)"
check "gmail awaiting: it goes through the lake project's compose" \
  "$(grep -q '^ARGV: compose -p [^ ]* -f [^ ]*docker-compose.lake-skeleton.yml .* accept$' "$LOG" && echo yes || echo no)"
check "gmail awaiting: accept receives the typed key on its stdin, once" \
  "$(grep -qxF "STDIN: $HEX" "$LOG" && [ "$(grep -c "^STDIN: " "$LOG")" = 1 ] && echo yes || echo no)"
check "gmail awaiting: nothing is recreated" "$(grep -q '^ARGV: compose .* up ' "$LOG" && echo no || echo yes)"
check "gmail awaiting: the key is in no argv" "$(no_key_in_argv)"
check "gmail awaiting: the key is in no docker environment" "$(no_key_in_env)"
check "gmail awaiting: the key is not in the output" "$(no_key_in_output)"
check "gmail awaiting: the summary counts one holder" "$(has "$OUT" "delivered to 1 holder(s)")"

run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" \
  FAKE_HEALTH_SEQ="awaiting_key |loaded 630d" FAKE_GMAIL_SEQ="awaiting_key |loaded 630d"
check "both awaiting: one typing, both delivered" \
  "$([ "$RC" = 0 ] && [ "$(accept_calls)" = 1 ] && [ "$(gmail_accept_calls)" = 1 ] && has "$OUT" "delivered to 2 holder(s)" | grep -qx yes && echo yes || echo no)"
check "both awaiting: each holder's accept got the key, and only those two" \
  "$([ "$(grep -cxF "STDIN: $HEX" "$LOG")" = 2 ] && [ "$(grep -c "^STDIN: " "$LOG")" = 2 ] && echo yes || echo no)"
check "both awaiting: gmail-holder's accept does not run under explorer-api's lock" \
  "$(awk '/^ARGV: .*\/gmail_key_holder\.py accept$/{f=1} f&&/^LOCK:/{print; exit}' "$LOG" | grep -qx 'LOCK: free' && echo yes || echo no)"

run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_GMAIL_SEQ="loaded 630d"
check "gmail already loaded: exit 0, nothing sent" \
  "$([ "$RC" = 0 ] && [ "$(gmail_accept_calls)" = 0 ] && has "$OUT" "gmail-holder: already loaded with the key 630d" | grep -qx yes && echo yes || echo no)"

run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_GMAIL_SEQ="loaded beef"
check "gmail holds another key: exit 1, nothing sent, named" \
  "$([ "$RC" = 1 ] && [ "$(gmail_accept_calls)" = 0 ] && has "$OUT" "gmail-holder: holds another key (beef" | grep -qx yes && echo yes || echo no)"

run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" \
  FAKE_GMAIL_SEQ="awaiting_key |awaiting_key " FAKE_GMAIL_ACCEPT_RC=3
check "gmail accept cannot reach the socket: exit 1, says so with exit 3" \
  "$([ "$RC" = 1 ] && has "$OUT" "gmail-holder: refused the key (exit 3)" | grep -qx yes && echo yes || echo no)"
check "gmail accept fails: never says delivered" "$(grep -q 'gmail-holder: delivered' "$OUT" && echo no || echo yes)"

run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_GMAIL_SEQ="awaiting_key |awaiting_key "
check "gmail not confirmed: exit 1, says what it read" \
  "$([ "$RC" = 1 ] && has "$OUT" "gmail-holder: did not confirm the key: it reads 'awaiting_key '" | grep -qx yes && echo yes || echo no)"

run_verb_locked ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" \
  FAKE_HEALTH_SEQ="awaiting_key " FAKE_GMAIL_SEQ="awaiting_key |loaded 630d"
check "explorer-api's lock held: gmail-holder still gets the key, the verb still exits 1" \
  "$([ "$RC" = 1 ] && [ "$(accept_calls)" = 0 ] && [ "$(gmail_accept_calls)" = 1 ] && has "$OUT" "gmail-holder: delivered" | grep -qx yes && echo yes || echo no)"

# --- refusals: nothing reaches docker ----------------------------------------------

for var in LAKE_KEK_HEX LAKE_KEK_FILE LAKE_KEK_FILE_HOST; do
  case "$var" in LAKE_KEK_HEX) val="$HEX" ;; *) val=/run/secrets/lake_kek ;; esac
  run_verb ./scripts/lake-skeleton.sh "" LAKE_KEK_FINGERPRINT="$FPR" "$var=$val" FAKE_HEALTH_SEQ="awaiting_key "
  check "$var set: refuses (exit 1)" "$([ "$RC" = 1 ] && echo yes || echo no)"
  check "$var set: names it" "$(has "$OUT" "refusing: $var is set")"
  check "$var set: docker is never called" "$([ ! -s "$LOG" ] && echo yes || echo no)"
  check "$var set: the key is not in the output" "$(no_key_in_output)"
done

run_verb ./scripts/lake-skeleton.sh "" FAKE_HEALTH_SEQ="awaiting_key "
check "no fingerprint: refuses" "$([ "$RC" = 1 ] && has "$OUT" "LAKE_KEK_FINGERPRINT is not set" | grep -qx yes && echo yes || echo no)"
check "no fingerprint: docker is never called" "$([ ! -s "$LOG" ] && echo yes || echo no)"

run_verb ./scripts/lake-skeleton.sh "" LAKE_KEK_FINGERPRINT=630dcd29 FAKE_HEALTH_SEQ="awaiting_key "
check "short fingerprint: refuses, docker never called" "$([ "$RC" = 1 ] && [ ! -s "$LOG" ] && echo yes || echo no)"

run_verb ./scripts/lake-skeleton.sh "${HEX:0:62}" LAKE_KEK_FINGERPRINT="$FPR" FAKE_HEALTH_SEQ="awaiting_key "
check "short key: refuses" "$([ "$RC" = 1 ] && echo yes || echo no)"
check "short key: says why" "$(has "$OUT" "the key is not 64 hex characters")"
check "short key: docker is never called" "$([ ! -s "$LOG" ] && echo yes || echo no)"

run_verb ./scripts/lake-skeleton.sh "$OTHER_HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_HEALTH_SEQ="awaiting_key "
check "wrong key: refuses" "$([ "$RC" = 1 ] && echo yes || echo no)"
check "wrong key: names the fingerprint mismatch" "$(has "$OUT" "not $FPR. Nothing was changed.")"
check "wrong key: docker is never called" "$([ ! -s "$LOG" ] && echo yes || echo no)"
check "wrong key: it is not in the output" "$(grep -qF "$OTHER_HEX" "$OUT" && echo no || echo yes)"

: > "$LOG"; rm -f "$LOG.n" "$LOG.h"
RC=0
printf '%s\n' "$HEX" | env -u LAKE_KEK_HEX -u LAKE_KEK_FILE -u LAKE_KEK_FILE_HOST \
  XDG_RUNTIME_DIR="$RUNTIME_DIR" ASPIRANT_DEPLOY_DIR="$DEPLOY_DIR" LAKE_SKELETON_ROOT="$TMPDIR_TEST/root" \
  DOCKER_FAKE_LOG="$LOG" PATH="$FAKE_BIN:$PATH" LAKE_KEK_FINGERPRINT="$FPR" FAKE_HEALTH_SEQ="awaiting_key |loaded 630d" \
  bash ./scripts/lake-skeleton.sh lake-key-load >"$OUT" 2>&1 || RC=$?
check "key from a pipe: refuses" "$([ "$RC" = 1 ] && has "$OUT" "stdin is not a terminal" | grep -qx yes && echo yes || echo no)"
check "key from a pipe: docker is never called" "$([ ! -s "$LOG" ] && echo yes || echo no)"

# --- tracing: the key never shows under bash -x --------------------------------

: > "$LOG"; rm -f "$LOG.n" "$LOG.h"; : > "$OUT"
RC=0
{
  for _ in $(seq 1 200); do grep -q 'not echoed' "$OUT" 2>/dev/null && break; sleep 0.05; done
  printf '%s\n' "$HEX"
} | env -u LAKE_KEK_HEX -u LAKE_KEK_FILE -u LAKE_KEK_FILE_HOST SHELL=/bin/bash \
    LAKE_SKELETON_ROOT="$TMPDIR_TEST/root" XDG_RUNTIME_DIR="$RUNTIME_DIR" ASPIRANT_DEPLOY_DIR="$DEPLOY_DIR" \
    DOCKER_FAKE_LOG="$LOG" PATH="$FAKE_BIN:$PATH" LAKE_KEK_FINGERPRINT="$FPR" \
    FAKE_HEALTH_SEQ="awaiting_key |loaded 630d" \
    script -qefc "bash -x ./scripts/lake-skeleton.sh lake-key-load" /dev/null >"$OUT" 2>&1 || RC=$?
check "bash -x: still delivered" "$([ "$RC" = 0 ] && has "$OUT" "explorer-api: delivered" | grep -qx yes && echo yes || echo no)"
check "bash -x: the trace was on before the key was read" "$(grep -q '^+.*key_preflight lake-key-load' "$OUT" && echo yes || echo no)"
check "bash -x: the key is not in the trace" "$(no_key_in_output)"

# --- the text: how the key is held, and the dispatcher ------------------------------

VERB="$TMPDIR_TEST/verb.sh"
sed -n '/^  lake-key-load)$/,/^    ;;$/p' ./scripts/lake-skeleton.sh | grep -vE '^[[:space:]]*#' > "$VERB"
check "the verb block was found" "$([ -s "$VERB" ] && echo yes || echo no)"
check "the verb reads the key through key_preflight and key_read_checked" \
  "$(grep -qx '    key_preflight lake-key-load' "$VERB" && grep -qx '    key_read_checked' "$VERB" && echo yes || echo no)"
check "the verb unsets the key before it returns" "$(grep -q '^    _decrypt_unset$' "$VERB" && echo yes || echo no)"
check "the verb has no here-string or here-doc" "$(grep -qE '<<' "$VERB" && echo no || echo yes)"
check "the verb never exports the key" "$(grep -qE 'export[^#]*_decrypt_hex|declare -x' "$VERB" && echo no || echo yes)"
check "the verb recreates nothing" "$(grep -qE 'compose[^#]* up |--force-recreate' "$VERB" && echo no || echo yes)"
check "the dispatcher stages no key file for this verb" \
  "$(grep -qxF '   [ "${1:-}" != "lake-key-load" ]; then' ./scripts/lake-skeleton.sh && echo yes || echo no)"
check "explorer-api and gmail-holder are the holders" "$(grep -qx 'KEY_HOLDERS=(explorer-api gmail-holder)' ./scripts/lake-skeleton.sh && echo yes || echo no)"
check "every holder has its state and deliver functions" "$(
  holders="$(sed -n 's/^KEY_HOLDERS=(\(.*\))$/\1/p' ./scripts/lake-skeleton.sh)"
  ok=yes
  for h in $holders; do
    f="holder_${h//-/_}"
    grep -q "^${f}_state() {" ./scripts/lake-skeleton.sh || ok=no
    grep -q "^${f}_deliver() {" ./scripts/lake-skeleton.sh || ok=no
  done
  echo "$ok"
)"

# --- negative controls: each cut must turn a check above red ----------------------

cut_copy() {
  local name="$1" expr="$2" copy="$TMPDIR_TEST/lake-skeleton-$1.sh"
  sed "$expr" ./scripts/lake-skeleton.sh > "$copy"
  if diff -q ./scripts/lake-skeleton.sh "$copy" >/dev/null; then
    echo "[FAIL] negative control: the $name cut matched nothing" >&2
    echo ""
  else
    echo "$copy"
  fi
}
cut_found() {
  if [ -z "$1" ]; then FAIL=$((FAIL + 1)); return 1; fi
}

c="$(cut_copy no-env-refusal 's/for var in LAKE_KEK_HEX LAKE_KEK_FILE LAKE_KEK_FILE_HOST; do/for var in; do/')"
if cut_found "$c"; then
  run_verb "$c" "$HEX" LAKE_KEK_FINGERPRINT="$FPR" LAKE_KEK_FILE=/run/secrets/lake_kek FAKE_HEALTH_SEQ="awaiting_key |loaded 630d"
  check "negative control: without the environment refusal, docker is called" "$([ -s "$LOG" ] && echo yes || echo no)"
fi

c="$(cut_copy no-fpr-check 's/if \[ "\$got" != "\$fpr" \]; then/if false; then/')"
if cut_found "$c"; then
  run_verb "$c" "$OTHER_HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_HEALTH_SEQ="awaiting_key |loaded 630d"
  check "negative control: without the fingerprint check, the wrong key is sent" "$(grep -qF "STDIN: $OTHER_HEX" "$LOG" && echo yes || echo no)"
fi

c="$(cut_copy no-confirm 's/if \[ "\$health" != "loaded \${fpr:0:4}" \]; then/if false; then/')"
if cut_found "$c"; then
  run_verb "$c" "$HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_HEALTH_SEQ="awaiting_key |awaiting_key "
  check "negative control: a verb that trusts accept_key's exit alone says delivered" "$([ "$RC" = 0 ] && echo yes || echo no)"
fi

c="$(cut_copy no-flock 's/^  if ! flock -n 8; then$/  if false; then/')"
if cut_found "$c"; then
  run_verb_locked "$c" "$HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_HEALTH_SEQ="awaiting_key |loaded 630d"
  check "negative control: without the flock, the key is sent under a held lock" "$([ "$(accept_calls)" = 1 ] && echo yes || echo no)"
fi

c="$(cut_copy another-key-overwritten 's/            echo "\$holder: holds another key/            "${hfn}_deliver"; echo "$holder: holds another key/')"
if cut_found "$c"; then
  run_verb "$c" "$HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_HEALTH_SEQ="loaded beef"
  check "negative control: a verb that sends to a holder of another key is caught" "$([ "$(accept_calls)" = 1 ] && echo yes || echo no)"
fi

c="$(cut_copy key-in-argv 's/explorer-api accept_key) ||$/explorer-api accept_key "$_decrypt_hex") ||/')"
if cut_found "$c"; then
  run_verb "$c" "$HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_HEALTH_SEQ="awaiting_key |loaded 630d"
  check "negative control: a key passed as an argument is caught" "$([ "$(no_key_in_argv)" = no ] && echo yes || echo no)"
fi

c="$(cut_copy gmail-key-in-argv 's/python "\$GMAIL_HOLDER_PROGRAM" accept ||$/python "$GMAIL_HOLDER_PROGRAM" accept "$_decrypt_hex" ||/')"
if cut_found "$c"; then
  run_verb "$c" "$HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_GMAIL_SEQ="awaiting_key |loaded 630d"
  check "negative control: a key passed to gmail-holder's accept as an argument is caught" "$([ "$(no_key_in_argv)" = no ] && echo yes || echo no)"
fi

c="$(cut_copy gmail-not-a-holder 's/^KEY_HOLDERS=(explorer-api gmail-holder)$/KEY_HOLDERS=(explorer-api)/')"
if cut_found "$c"; then
  run_verb "$c" "$HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_GMAIL_SEQ="awaiting_key |loaded 630d"
  check "negative control: without the KEY_HOLDERS entry, gmail-holder gets nothing" "$([ "$(gmail_accept_calls)" = 0 ] && echo yes || echo no)"
fi

c="$(cut_copy no-set-x-off 's/^  set +x$/  :/')"
if cut_found "$c"; then
  : > "$LOG"; rm -f "$LOG.n" "$LOG.h"; : > "$OUT"
  {
    for _ in $(seq 1 200); do grep -q 'not echoed' "$OUT" 2>/dev/null && break; sleep 0.05; done
    printf '%s\n' "$HEX"
  } | env -u LAKE_KEK_HEX -u LAKE_KEK_FILE -u LAKE_KEK_FILE_HOST SHELL=/bin/bash \
      LAKE_SKELETON_ROOT="$TMPDIR_TEST/root" XDG_RUNTIME_DIR="$RUNTIME_DIR" ASPIRANT_DEPLOY_DIR="$DEPLOY_DIR" \
      DOCKER_FAKE_LOG="$LOG" PATH="$FAKE_BIN:$PATH" LAKE_KEK_FINGERPRINT="$FPR" \
      FAKE_HEALTH_SEQ="awaiting_key |loaded 630d" \
      script -qefc "bash -x $c lake-key-load" /dev/null >"$OUT" 2>&1 || true
  check "negative control: without set +x, bash -x shows the key" "$([ "$(no_key_in_output)" = no ] && echo yes || echo no)"
fi

c="$(cut_copy no-tty-check 's/if \[ ! -t 0 \]; then/if false; then/')"
if cut_found "$c"; then
  : > "$LOG"; rm -f "$LOG.n" "$LOG.h"
  printf '%s\n' "$HEX" | env -u LAKE_KEK_HEX -u LAKE_KEK_FILE -u LAKE_KEK_FILE_HOST \
    XDG_RUNTIME_DIR="$RUNTIME_DIR" ASPIRANT_DEPLOY_DIR="$DEPLOY_DIR" LAKE_SKELETON_ROOT="$TMPDIR_TEST/root" \
    DOCKER_FAKE_LOG="$LOG" PATH="$FAKE_BIN:$PATH" LAKE_KEK_FINGERPRINT="$FPR" FAKE_HEALTH_SEQ="awaiting_key |loaded 630d" \
    bash "$c" lake-key-load >"$OUT" 2>&1 || true
  check "negative control: without the terminal check, the key is taken from a pipe" "$([ -s "$LOG" ] && echo yes || echo no)"
fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
