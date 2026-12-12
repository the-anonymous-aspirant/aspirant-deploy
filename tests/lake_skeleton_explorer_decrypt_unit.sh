#!/usr/bin/env bash
#
# `lake-skeleton.sh explorer-decrypt-up` and explorer-api's decrypt wiring
# (system_3 #12965, B1; security c76709 on #12234).
#
# The verb reads the KEK at a terminal, checks it against the ceremony
# fingerprint, recreates explorer-api with decrypt on, no key and the default
# restart policy (so a crash restarts it awaiting its key), pipes the
# key into `accept_key` inside the container, and says "delivered" only when
# the service's /health reads `loaded`. No key reaches the container through
# compose: no file, no environment variable, no argv.
#
# No real container starts. A fake `docker`, first on PATH, records for each
# call its argv, its working directory, the decrypt variables in its
# environment, whether the verb's lock is held, and, for `accept_key`, what
# arrived on its stdin. The verb runs under `script`, so its stdin is a real
# terminal and the key is typed, as an operator types it. The static half
# reads docker-compose.yml, and the rendered half runs the real
# `docker compose config`.
#
# Usage: ./tests/lake_skeleton_explorer_decrypt_unit.sh

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

TMPDIR_TEST="$(mktemp -d)"
RUNTIME_DIR="$(mktemp -d -p /dev/shm lake-explorer-decrypt-unit.XXXXXX)"
trap 'rm -rf "$TMPDIR_TEST" "$RUNTIME_DIR"' EXIT

FAKE_BIN="$TMPDIR_TEST/bin"
DEPLOY_DIR="$TMPDIR_TEST/deploy"
mkdir -p "$FAKE_BIN" "$DEPLOY_DIR"

cat > "$FAKE_BIN/docker" <<'SHIM'
#!/usr/bin/env bash
# DOCKER_FAKE_RCS="0 1" gives each call in turn its own exit code.
# FAKE_HEALTH: what the /health exec prints (state and fingerprint prefix).
n=$(( $(cat "$DOCKER_FAKE_LOG.n" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$DOCKER_FAKE_LOG.n"
stdin=""
case "$*" in
  *" accept_key") stdin="$(cat)" ;;
esac
{
  echo "CALL: $n"
  echo "ARGV: $*"
  echo "CWD: $PWD"
  for v in LAKE_KEK_HEX LAKE_KEK_FILE LAKE_KEK_FILE_HOST EXPLORER_DECRYPT EXPLORER_API_RESTART LAKE_KEK_FINGERPRINT; do
    echo "$v: ${!v:-}"
  done
  if flock -n "$XDG_RUNTIME_DIR/explorer-api-decrypt.lock" true; then
    echo "LOCK: free"
  else
    echo "LOCK: held"
  fi
  case "$*" in *" accept_key") echo "STDIN: $stdin" ;; esac
  echo "END"
} >> "$DOCKER_FAKE_LOG"
case "$*" in
  *" python -c "*) printf '%s\n' "${FAKE_HEALTH-loaded 630d}" ;;
esac
if [[ -n "${DOCKER_FAKE_RCS:-}" ]]; then
  rc="$(echo "$DOCKER_FAKE_RCS" | cut -d' ' -f"$n")"
  exit "${rc:-0}"
fi
exit 0
SHIM
chmod +x "$FAKE_BIN/docker"

# A key and its ceremony fingerprint, sha256(KEK)[:16], computed by Python's
# hashlib rather than by the verb's own pipe: bytes 0..31, the same test key
# aspirant-explorer's tests/test_key_intake.py uses.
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
# call_block <n>: the fake docker's record of call n.
call_block() { awk -v n="$1" '$0=="CALL: "n{c=1} c{print} c&&/^END$/{exit}' "$LOG"; }
no_key_in_output() { grep -qiF "$HEX" "$OUT" && echo no || echo yes; }
no_key_in_argv() { grep '^ARGV: ' "$LOG" | grep -qiF "$HEX" && echo no || echo yes; }

# run_verb <script> <typed> [VAR=value ...]: runs the verb at a terminal,
# types <typed> once it asks for the key (nothing, if empty), and sets RC.
run_verb() {
  local script="$1" typed="$2"
  shift 2
  : > "$LOG"; rm -f "$LOG.n"; : > "$OUT"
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
      "$@" script -qefc "bash $script explorer-decrypt-up" /dev/null >"$OUT" 2>&1 || RC=$?
}

# --- delivered -------------------------------------------------------------

run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR"
check "delivered: exit 0" "$([ "$RC" = 0 ] && echo yes || echo no)"
check "delivered: says so, with the fingerprint's first 4 characters" "$(has "$OUT" "delivered: explorer-api decrypts with the key 630d")"
check "delivered: three docker calls (recreate, accept_key, health)" "$([ "$(calls)" = 3 ] && echo yes || echo no)"
up="$(call_block 1)"
check "call 1 recreates explorer-api, waiting on its health" \
  "$(printf '%s\n' "$up" | grep -qx 'ARGV: compose --profile explorer up -d --wait --wait-timeout 180 --force-recreate --no-deps explorer-api' && echo yes || echo no)"
check "the recreate runs from the deploy checkout" "$(printf '%s\n' "$up" | grep -qxF "CWD: $DEPLOY_DIR" && echo yes || echo no)"
# security c83183 on system_3 #13250: no restart override, so the compose
# default `unless-stopped` applies and a crash restarts it awaiting its key.
check "the recreate has EXPLORER_DECRYPT=1 and no EXPLORER_API_RESTART" \
  "$(printf '%s\n' "$up" | grep -qx 'EXPLORER_DECRYPT: 1' && printf '%s\n' "$up" | grep -qx 'EXPLORER_API_RESTART: ' && echo yes || echo no)"
check "the recreate's environment carries no key and no key file" \
  "$(printf '%s\n' "$up" | grep -qE '^LAKE_KEK_(HEX|FILE|FILE_HOST): .' && echo no || echo yes)"
check "the recreate passes the fingerprint, lower-cased and checked" "$(printf '%s\n' "$up" | grep -qx "LAKE_KEK_FINGERPRINT: $FPR" && echo yes || echo no)"
check "the recreate runs under the verb's lock" "$(printf '%s\n' "$up" | grep -qx 'LOCK: held' && echo yes || echo no)"
acc="$(call_block 2)"
check "call 2 is accept_key inside explorer-api, with no tty" \
  "$(printf '%s\n' "$acc" | grep -qx 'ARGV: compose --profile explorer exec -T explorer-api accept_key' && echo yes || echo no)"
check "accept_key receives the typed key on its stdin" "$(printf '%s\n' "$acc" | grep -qxF "STDIN: $HEX" && echo yes || echo no)"
check "accept_key's environment has no EXPLORER_DECRYPT or restart override (never exported)" \
  "$(printf '%s\n' "$acc" | grep -qx 'EXPLORER_DECRYPT: ' && printf '%s\n' "$acc" | grep -qx 'EXPLORER_API_RESTART: ' && echo yes || echo no)"
check "call 3 reads /health inside explorer-api" "$(call_block 3 | grep -q '^ARGV: compose --profile explorer exec -T explorer-api python -c ' && echo yes || echo no)"
check "the key is in no docker argv" "$(no_key_in_argv)"
check "the key is not in the output (it is not echoed as typed)" "$(no_key_in_output)"
check "nothing is staged in the runtime dir but the lock" \
  "$([ "$(find "$RUNTIME_DIR" -mindepth 1 ! -name explorer-api-decrypt.lock | wc -l)" = 0 ] && echo yes || echo no)"

# A caller's shell that exports EXPLORER_API_RESTART=no must not reach it.
run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" EXPLORER_API_RESTART=no
check "EXPLORER_API_RESTART=no exported by the caller: delivered" "$([ "$RC" = 0 ] && echo yes || echo no)"
check "EXPLORER_API_RESTART=no exported by the caller: the recreate still has none" \
  "$(call_block 1 | grep -qx 'EXPLORER_API_RESTART: ' && echo yes || echo no)"

# An upper-case fingerprint and key are the same key.
run_verb ./scripts/lake-skeleton.sh "${HEX^^}" LAKE_KEK_FINGERPRINT="${FPR^^}"
check "upper-case key and fingerprint: delivered" "$([ "$RC" = 0 ] && echo yes || echo no)"

# The key as the ceremony writes it down: 16 groups of 4, space-separated.
GROUPED="$(printf '%s' "$HEX" | sed 's/..../& /g; s/ $//')"
run_verb ./scripts/lake-skeleton.sh "$GROUPED" LAKE_KEK_FINGERPRINT="$FPR"
check "grouped key (16 groups of 4): delivered" "$([ "$RC" = 0 ] && echo yes || echo no)"
check "grouped key: accept_key receives the 64 hex characters, ungrouped" \
  "$(call_block 2 | grep -qxF "STDIN: $HEX" && echo yes || echo no)"
check "grouped key: no group of it is in the output" "$(grep -qF "${GROUPED:0:19}" "$OUT" && echo no || echo yes)"

# --- refusals before anything is touched ------------------------------------

# refused_before_docker <label> <typed> [VAR=value ...]: exit 1, docker never
# called, the key never printed, and the message matched by $WANT.
refused_before_docker() {
  local label="$1" typed="$2"
  shift 2
  run_verb ./scripts/lake-skeleton.sh "$typed" "$@"
  check "$label: refuses (exit 1)" "$([ "$RC" = 1 ] && echo yes || echo no)"
  check "$label: docker is never called" "$([ ! -s "$LOG" ] && echo yes || echo no)"
  check "$label: says why" "$(has "$OUT" "$WANT")"
  check "$label: the key is not in the output" "$(no_key_in_output)"
}
for var in LAKE_KEK_HEX LAKE_KEK_FILE LAKE_KEK_FILE_HOST; do
  WANT="refusing: $var is set"
  refused_before_docker "$var in the environment" "" LAKE_KEK_FINGERPRINT="$FPR" "$var=$HEX"
done
WANT="refusing: LAKE_KEK_HEX is set"
refused_before_docker "LAKE_KEK_HEX set but empty" "" LAKE_KEK_FINGERPRINT="$FPR" LAKE_KEK_HEX=
WANT="LAKE_KEK_FINGERPRINT is not set"
refused_before_docker "no fingerprint" ""
refused_before_docker "a 15-character fingerprint" "" LAKE_KEK_FINGERPRINT="${FPR:0:15}"
WANT="the key is not 64 hex characters"
refused_before_docker "a 63-character key" "${HEX:0:63}" LAKE_KEK_FINGERPRINT="$FPR"
refused_before_docker "a 65-character key" "${HEX}0" LAKE_KEK_FINGERPRINT="$FPR"
refused_before_docker "a key with a non-hex character" "${HEX:0:63}g" LAKE_KEK_FINGERPRINT="$FPR"
refused_before_docker "an empty key" " " LAKE_KEK_FINGERPRINT="$FPR"
refused_before_docker "a grouped key with a dash" "${GROUPED:0:4}-${GROUPED:5}" LAKE_KEK_FINGERPRINT="$FPR"
WANT="that key's fingerprint is"
run_verb ./scripts/lake-skeleton.sh "$OTHER_HEX" LAKE_KEK_FINGERPRINT="$FPR"
check "the wrong key: refuses (exit 1)" "$([ "$RC" = 1 ] && echo yes || echo no)"
check "the wrong key: docker is never called" "$([ ! -s "$LOG" ] && echo yes || echo no)"
check "the wrong key: says why" "$(has "$OUT" "$WANT")"
check "the wrong key: it is not in the output" "$(grep -qF "$OTHER_HEX" "$OUT" && echo no || echo yes)"

# Not a terminal: the key is never read from a pipe or a file.
: > "$LOG"; rm -f "$LOG.n"; RC=0
printf '%s\n' "$HEX" | env -u LAKE_KEK_HEX -u LAKE_KEK_FILE -u LAKE_KEK_FILE_HOST \
  XDG_RUNTIME_DIR="$RUNTIME_DIR" ASPIRANT_DEPLOY_DIR="$DEPLOY_DIR" LAKE_SKELETON_ROOT="$TMPDIR_TEST/root" \
  DOCKER_FAKE_LOG="$LOG" PATH="$FAKE_BIN:$PATH" LAKE_KEK_FINGERPRINT="$FPR" \
  bash ./scripts/lake-skeleton.sh explorer-decrypt-up >"$OUT" 2>&1 || RC=$?
check "key on a pipe: refuses (exit 1)" "$([ "$RC" = 1 ] && echo yes || echo no)"
check "key on a pipe: docker is never called" "$([ ! -s "$LOG" ] && echo yes || echo no)"
check "key on a pipe: says stdin is not a terminal" "$(has "$OUT" "stdin is not a terminal")"

# --- refusals after the recreate ---------------------------------------------

run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" DOCKER_FAKE_RCS="1"
check "recreate fails: refuses (exit 1)" "$([ "$RC" = 1 ] && echo yes || echo no)"
check "recreate fails: the key is never sent" "$([ "$(calls)" = 1 ] && echo yes || echo no)"
check "recreate fails: says how to bring it back with decrypt off" "$(has "$OUT" "Its key was not sent")"

run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" DOCKER_FAKE_RCS="0 1"
check "accept_key refuses: exit 1" "$([ "$RC" = 1 ] && echo yes || echo no)"
check "accept_key refuses: says so, with its exit code" "$(has "$OUT" "explorer-api refused the key (accept_key exit 1)")"
check "accept_key refuses: no further docker call" "$([ "$(calls)" = 2 ] && echo yes || echo no)"
check "accept_key refuses: the key is not in the output" "$(no_key_in_output)"

run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_HEALTH="awaiting_key "
check "accept_key exits 0 but /health reads awaiting_key: exit 1" "$([ "$RC" = 1 ] && echo yes || echo no)"
check "awaiting_key: says delivery was not confirmed" "$(has "$OUT" "did not confirm the key")"
check "awaiting_key: never says delivered" "$(grep -q '^delivered' "$OUT" && echo no || echo yes)"
run_verb ./scripts/lake-skeleton.sh "$HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_HEALTH="loaded beef"
check "/health loaded with another key's prefix: exit 1" "$([ "$RC" = 1 ] && echo yes || echo no)"

# --- the lock: the verb refuses while the host-side unit holds it (#12203) ---

LOCK_PATH="$RUNTIME_DIR/explorer-api-decrypt.lock"
run_verb_locked() {
  exec 9>"$LOCK_PATH"
  flock -n 9
  run_verb "$1" "$HEX" LAKE_KEK_FINGERPRINT="$FPR"
  flock -u 9
  exec 9>&-
}
run_verb_locked ./scripts/lake-skeleton.sh
check "lock held: refuses (exit 1)" "$([ "$RC" = 1 ] && echo yes || echo no)"
check "lock held: docker is never called" "$([ ! -s "$LOG" ] && echo yes || echo no)"
check "lock held: says the explorer is being brought back" "$(has "$OUT" "is held, so explorer-api is being brought back")"
check "lock held: the key is not in the output" "$(no_key_in_output)"

# --- the verb's text: how the key is held -------------------------------------

# The key is read in key_read_checked, which this verb and lake-key-load share
# (#14103), so the text checked is that function and the verb's own block.
VERB="$TMPDIR_TEST/verb.sh"
{
  sed -n '/^key_read_checked() {$/,/^}$/p' ./scripts/lake-skeleton.sh
  sed -n '/^  explorer-decrypt-up)$/,/^    ;;$/p' ./scripts/lake-skeleton.sh
} | grep -vE '^[[:space:]]*#' > "$VERB"
check "the verb block was found" "$([ -s "$VERB" ] && echo yes || echo no)"
check "the verb reads the key through key_read_checked" "$(grep -qx '    key_read_checked' "$VERB" && echo yes || echo no)"
check "the verb turns tracing off before it reads the key" \
  "$([ "$(grep -n '^ *set +x$' "$VERB" | head -1 | cut -d: -f1)" -lt "$(grep -n 'read -rs _decrypt_hex' "$VERB" | cut -d: -f1)" ] && echo yes || echo no)"
check "the verb traps EXIT, INT and TERM to unset the key" \
  "$(grep -q "trap '_decrypt_unset' EXIT" "$VERB" && grep -q "trap '_decrypt_unset; exit 130' INT TERM" "$VERB" && echo yes || echo no)"
check "the verb has no here-string or here-doc" "$(grep -qE '<<' "$VERB" && echo no || echo yes)"
check "the verb never exports the key" "$(grep -qE 'export[^#]*_decrypt_hex|declare -x' "$VERB" && echo no || echo yes)"
check "the dispatcher stages no key file for this verb" \
  "$(grep -qxF 'if [ "${1:-}" != "seed" ] && [ "${1:-}" != "explorer-decrypt-up" ] &&' ./scripts/lake-skeleton.sh && echo yes || echo no)"

# --- negative controls: each cut must turn a check above red ------------------

# cut_copy <name> <sed expression>: prints a copy of the script with the cut,
# or nothing (and a failed check) if the cut matched nothing.
cut_copy() {
  local name="$1" expr="$2" copy="$TMPDIR_TEST/lake-skeleton-$1.sh"
  sed "$expr" ./scripts/lake-skeleton.sh > "$copy"
  if diff -q ./scripts/lake-skeleton.sh "$copy" >/dev/null; then
    echo "[FAIL] negative control: the $name cut matched something" >&2
    echo ""
  else
    echo "$copy"
  fi
}
# cut_found <copy>: counts a cut that matched nothing as a failure.
cut_found() {
  if [ -z "$1" ]; then FAIL=$((FAIL + 1)); return 1; fi
}

c="$(cut_copy no-env-refusal 's/for var in LAKE_KEK_HEX LAKE_KEK_FILE LAKE_KEK_FILE_HOST; do/for var in; do/')"
if cut_found "$c"; then
  run_verb "$c" "$HEX" LAKE_KEK_FINGERPRINT="$FPR" LAKE_KEK_FILE=/run/secrets/lake_kek
  check "negative control: a verb without the environment refusal goes on to call docker" "$([ -s "$LOG" ] && echo yes || echo no)"
fi

c="$(cut_copy no-fpr-check 's/if \[ "\$got" != "\$fpr" \]; then/if false; then/')"
if cut_found "$c"; then
  run_verb "$c" "$OTHER_HEX" LAKE_KEK_FINGERPRINT="$FPR"
  check "negative control: a verb without the fingerprint check calls docker with the wrong key" "$([ -s "$LOG" ] && echo yes || echo no)"
fi

c="$(cut_copy no-health 's/if \[ "\$health" != "loaded \${fpr:0:4}" \]; then/if false; then/')"
if cut_found "$c"; then
  run_verb "$c" "$HEX" LAKE_KEK_FINGERPRINT="$FPR" FAKE_HEALTH="awaiting_key "
  check "negative control: a verb that trusts accept_key's exit alone says delivered" "$([ "$RC" = 0 ] && echo yes || echo no)"
fi

c="$(cut_copy restart-leaks 's/env -u EXPLORER_API_RESTART EXPLORER_DECRYPT=1 \\$/EXPLORER_DECRYPT=1 \\/')"
if cut_found "$c"; then
  run_verb "$c" "$HEX" LAKE_KEK_FINGERPRINT="$FPR" EXPLORER_API_RESTART=no
  check "negative control: a recreate that lets the caller's EXPLORER_API_RESTART through is caught" \
    "$(call_block 1 | grep -qx 'EXPLORER_API_RESTART: ' && echo no || echo yes)"
fi
c="$(cut_copy restart-no 's/env -u EXPLORER_API_RESTART EXPLORER_DECRYPT=1 \\$/EXPLORER_DECRYPT=1 EXPLORER_API_RESTART=no \\/')"
if cut_found "$c"; then
  run_verb "$c" "$HEX" LAKE_KEK_FINGERPRINT="$FPR"
  check "negative control: a recreate with EXPLORER_API_RESTART=no is caught" \
    "$(call_block 1 | grep -qx 'EXPLORER_API_RESTART: ' && echo no || echo yes)"
fi

c="$(cut_copy no-flock 's/if ! flock -n 8; then/if false; then/')"
if cut_found "$c"; then
  run_verb_locked "$c"
  check "negative control: a verb without the flock calls docker under a held lock" "$([ -s "$LOG" ] && echo yes || echo no)"
fi

c="$(cut_copy key-in-argv 's/explorer-api accept_key) ||$/explorer-api accept_key "$_decrypt_hex") ||/')"
if cut_found "$c"; then
  run_verb "$c" "$HEX" LAKE_KEK_FINGERPRINT="$FPR"
  check "negative control: a key passed as an argument is caught" "$([ "$(no_key_in_argv)" = no ] && echo yes || echo no)"
fi

c="$(cut_copy no-tty-check 's/if \[ ! -t 0 \]; then/if false; then/')"
if cut_found "$c"; then
  : > "$LOG"; rm -f "$LOG.n"
  printf '%s\n' "$HEX" | env -u LAKE_KEK_HEX -u LAKE_KEK_FILE -u LAKE_KEK_FILE_HOST \
    XDG_RUNTIME_DIR="$RUNTIME_DIR" ASPIRANT_DEPLOY_DIR="$DEPLOY_DIR" LAKE_SKELETON_ROOT="$TMPDIR_TEST/root" \
    DOCKER_FAKE_LOG="$LOG" PATH="$FAKE_BIN:$PATH" LAKE_KEK_FINGERPRINT="$FPR" \
    bash "$c" explorer-decrypt-up >"$OUT" 2>&1 || true
  check "negative control: a verb without the terminal check takes the key from a pipe" "$([ -s "$LOG" ] && echo yes || echo no)"
fi

# --- docker-compose.yml: no key reaches explorer-api through compose ----------

static_check() {
  python3 - "$1" <<'EOF'
import sys, yaml
svc = yaml.safe_load(open(sys.argv[1]))["services"]["explorer-api"]
env = svc.get("environment") or {}
if isinstance(env, list):
    env = dict(e.split("=", 1) if "=" in e else (e, "") for e in env)
problems = []
for k in ("LAKE_KEK_HEX", "LAKE_KEK_FILE"):
    if k in env or any(k + "}" in str(v) or k + ":" in str(v) for v in env.values()):
        problems.append(f"{k} in environment")
if any("LAKE_KEK_FILE_HOST" in str(v) for v in env.values()):
    problems.append("LAKE_KEK_FILE_HOST read by the environment")
if env.get("LAKE_ENVELOPE_DECRYPT") != "${EXPLORER_DECRYPT:+1}":
    problems.append(f"LAKE_ENVELOPE_DECRYPT is {env.get('LAKE_ENVELOPE_DECRYPT')!r}")
# security c83176 on #13249 and c83183 on #13250: no secrets on this
# service at all, no bind mount, and no volume of any kind under
# /run/secrets, so no copy of a key can sit at rest at any path.
if svc.get("secrets"):
    problems.append(f"secrets: {svc.get('secrets')!r}")
for v in svc.get("volumes") or []:
    if isinstance(v, str) or (isinstance(v, dict) and v.get("type") in ("bind", None)):
        problems.append(f"bind mount {v!r}")
    target = v.split(":")[1] if isinstance(v, str) and ":" in v else (v.get("target", "") if isinstance(v, dict) else "")
    if target == "/run/secrets" or target.startswith("/run/secrets/"):
        problems.append(f"a volume under /run/secrets {v!r}")
tmpfs = svc.get("tmpfs") or []
if isinstance(tmpfs, str):
    tmpfs = [tmpfs]
sock = [t for t in tmpfs if t.split(":", 1)[0] == "/run/explorer-kek"]
if not sock or "mode=0700" not in sock[0]:
    problems.append(f"no 0700 tmpfs at /run/explorer-kek: {tmpfs!r}")
if svc.get("restart") != "${EXPLORER_API_RESTART:-unless-stopped}":
    problems.append(f"restart is {svc.get('restart')!r}")
labels = svc.get("labels") or {}
if isinstance(labels, list):
    labels = dict(l.split("=", 1) if "=" in l else (l, "") for l in labels)
if labels.get("aspirant.explorer.decrypt") != "${EXPLORER_DECRYPT:+on}":
    problems.append(f"label aspirant.explorer.decrypt is {labels.get('aspirant.explorer.decrypt')!r}")
for p in problems:
    print(p)
sys.exit(1 if problems else 0)
EOF
}

rc=0; static_check docker-compose.yml > "$TMPDIR_TEST/static.out" 2>&1 || rc=$?
check "compose: decrypt keyed on EXPLORER_DECRYPT, the socket tmpfs, no key variable, no secret, no bind mount" \
  "$([ "$rc" = 0 ] && echo yes || echo no)"
[ "$rc" = 0 ] || sed 's/^/       /' "$TMPDIR_TEST/static.out"

# bad_compose <label> <python statement on svc>: the static check must fail it.
bad_compose() {
  local label="$1" stmt="$2" bad="$TMPDIR_TEST/compose-bad.yml" rc=0
  python3 - docker-compose.yml "$bad" "$stmt" <<'EOF'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
svc = d["services"]["explorer-api"]
exec(sys.argv[3])
yaml.safe_dump(d, open(sys.argv[2], "w"))
EOF
  static_check "$bad" >/dev/null 2>&1 || rc=$?
  check "negative control: the static check fails a compose with $label" "$([ "$rc" = 1 ] && echo yes || echo no)"
}
bad_compose "LAKE_KEK_HEX" 'svc["environment"]["LAKE_KEK_HEX"] = "${LAKE_KEK_HEX:-}"'
bad_compose "LAKE_KEK_FILE" 'svc["environment"]["LAKE_KEK_FILE"] = "/run/secrets/lake_kek"'
bad_compose "a key file bind mount" 'svc["volumes"] = [{"type": "bind", "source": "/dev/shm/k", "target": "/run/secrets/other", "read_only": True}]'
bad_compose "a short-form volume" 'svc["volumes"] = ["/dev/shm/k:/run/k:ro"]'
bad_compose "a secret" 'svc["secrets"] = ["lake_kek"]'
bad_compose "a named volume under /run/secrets" 'svc["volumes"] = [{"type": "volume", "source": "keys", "target": "/run/secrets/other"}]'
bad_compose "a tmpfs volume at /run/secrets" 'svc["volumes"] = [{"type": "tmpfs", "target": "/run/secrets"}]'
bad_compose "no socket tmpfs" 'svc.pop("tmpfs")'
bad_compose "a fixed restart policy" 'svc["restart"] = "unless-stopped"'
bad_compose "decrypt keyed on the old variable" 'svc["environment"]["LAKE_ENVELOPE_DECRYPT"] = "${LAKE_KEK_FILE_HOST:+1}"'

# --- the rendered config, through the real compose (#12203) ------------------
# What dockerd is given: with EXPLORER_DECRYPT, `unless-stopped`, the label
# `on` and decrypt on; without it, `unless-stopped`, an empty label and
# decrypt off, even when EXPLORER_API_RESTART=no leaks in alone. Needs `docker
# compose` on the host; a missing one fails the check rather than skipping.
RENDER_DIR="$TMPDIR_TEST/render"
mkdir -p "$RENDER_DIR"
cp docker-compose.yml "$RENDER_DIR/"
: > "$RENDER_DIR/.env"
# render <VAR=value ...>: prints "<restart>|<label>|<decrypt>|<volumes>|<tmpfs>".
render() {
  (cd "$RENDER_DIR" && env -i PATH="$PATH" HOME="$HOME" \
     DB_PASSWORD=x JWT_SECRET=x PENPOT_DB_PASSWORD=x PENPOT_SECRET_KEY=x "$@" \
     docker compose -f docker-compose.yml --profile explorer config --format json explorer-api 2>/dev/null) |
  python3 -c '
import json, sys
s = json.load(sys.stdin)["services"]["explorer-api"]
print("%s|%s|%s|%d|%s" % (s.get("restart"), (s.get("labels") or {}).get("aspirant.explorer.decrypt"),
      (s.get("environment") or {}).get("LAKE_ENVELOPE_DECRYPT"), len(s.get("volumes") or []),
      ",".join(t.split(":")[0] for t in (s.get("tmpfs") or []))))
' 2>/dev/null || echo "render failed"
}
KEYED="$(render EXPLORER_DECRYPT=1 LAKE_KEK_FINGERPRINT="$FPR")"
PLAIN="$(render)"
STRAY="$(render EXPLORER_API_RESTART=no)"
OLD="$(render LAKE_KEK_FILE_HOST=/dev/shm/lake_kek.test)"
check "rendered, decrypt on: unless-stopped, label on, decrypt 1, no volume, the socket tmpfs (got $KEYED)" \
  "$([ "$KEYED" = "unless-stopped|on|1|0|/run/explorer-kek" ] && echo yes || echo no)"
check "rendered, plain recreate: unless-stopped, empty label, decrypt off (got $PLAIN)" \
  "$([ "$PLAIN" = "unless-stopped|||0|/run/explorer-kek" ] && echo yes || echo no)"
check "rendered, EXPLORER_API_RESTART=no alone: the label and decrypt stay empty (got $STRAY)" \
  "$([ "$STRAY" = "no|||0|/run/explorer-kek" ] && echo yes || echo no)"
check "rendered, a stray LAKE_KEK_FILE_HOST: no longer turns decrypt on or mounts it (got $OLD)" \
  "$([ "$OLD" = "unless-stopped|||0|/run/explorer-kek" ] && echo yes || echo no)"

# --- the healthcheck: the state word, and nothing else (system_3 #13259) ------
# system_3's health row reads explorer-api's decrypt state from
# `.State.Health.Log` (security c83231 on #13259), so the compose healthcheck
# must print exactly `off`, `awaiting_key` or `loaded`, never the fingerprint
# prefix, and stay healthy only on a 200. The real command runs here against
# a local /health that also carries a prefix.
healthcheck_cases() {
  python3 - docker-compose.yml <<'EOF'
import json, subprocess, sys, threading, yaml
from http.server import BaseHTTPRequestHandler, HTTPServer

test = yaml.safe_load(open(sys.argv[1]))["services"]["explorer-api"]["healthcheck"]["test"]
assert test[:3] == ["CMD", "python", "-c"], test
code = test[3]
URL = "http://localhost:8000/health"
if code.count(URL) != 1:
    print("NOURL")
    sys.exit(0)
BODY = {}

class H(BaseHTTPRequestHandler):
    def do_GET(self):
        status, body = BODY["v"]
        raw = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(raw)
    def log_message(self, *a):
        pass

srv = HTTPServer(("127.0.0.1", 0), H)
threading.Thread(target=srv.serve_forever, daemon=True).start()
local = code.replace(URL, f"http://127.0.0.1:{srv.server_port}/health")
cases = [
    ("loaded", 200, {"status": "ok", "decrypt": {"state": "loaded", "fingerprint_prefix": "630d"}}),
    ("awaiting", 200, {"status": "ok", "decrypt": {"state": "awaiting_key"}}),
    ("off", 200, {"status": "ok", "decrypt": {"state": "off"}}),
    ("bogus", 200, {"status": "ok", "decrypt": {"state": "loaded 630d"}}),
    ("olderimage", 200, {"status": "ok"}),
]
for name, status, body in cases:
    BODY["v"] = (status, body)
    r = subprocess.run([sys.executable, "-c", local], capture_output=True, text=True, timeout=20)
    print(f"{name}|{r.returncode}|{r.stdout!r}")
EOF
}
HC="$(healthcheck_cases 2>&1 || true)"
hc() { printf '%s\n' "$HC" | grep -qxF "$1" && echo yes || echo no; }
check "healthcheck names /health once" "$(printf '%s\n' "$HC" | grep -qx NOURL && echo no || echo yes)"
check "healthcheck, loaded: prints 'loaded' only, no prefix, healthy" "$(hc "loaded|0|'loaded\\n'")"
check "healthcheck, awaiting_key: prints 'awaiting_key', healthy" "$(hc "awaiting|0|'awaiting_key\\n'")"
check "healthcheck, off: prints 'off', healthy" "$(hc "off|0|'off\\n'")"
check "healthcheck, an unknown state: prints nothing" "$(hc "bogus|0|'\\n'")"
check "healthcheck, an image without the decrypt block: prints nothing, healthy" "$(hc "olderimage|0|'\\n'")"
check "the healthcheck never prints the fingerprint prefix" "$(printf '%s\n' "$HC" | grep -q 630d && echo no || echo yes)"

# No core files from explorer-api (system_3 #12387): with decrypt on, a core
# dump would hold the key. Read from the source, because `config --format json`
# renders `core: 0` as `{}`.
core_zero() {
  python3 - "$1" <<'EOF'
import sys, yaml
s = (yaml.safe_load(open(sys.argv[1]))["services"]["explorer-api"] or {})
c = (s.get("ulimits") or {}).get("core")
ok = c == 0 or (isinstance(c, dict) and c.get("soft") == 0 and c.get("hard") == 0)
print("yes" if ok else "no")
EOF
}
check "explorer-api: ulimits core 0, so no core holds the key" "$(core_zero docker-compose.yml)"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
