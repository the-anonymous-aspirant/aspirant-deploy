#!/usr/bin/env bash
#
# The Gmail key holder's compose service and verify's network check
# (system_3 #14171; security c83518 conditions 3-6 on #12990, c97148 on
# #14171).
#
#   1. static, from `docker compose config --no-interpolate` (variable names
#      only, never values): the gmail-holder service is hardened as ruled,
#      is on its own bridge `gmail_holder` only, publishes nothing, and shares
#      that bridge with garage and catalog alone. explorer-api, in the main
#      compose file, publishes no port and is not on gmail_holder. Each check
#      has a negative control: a copy of the compose file with one line cut or
#      added, which must turn that check red.
#   2. holder_network_check, with a fake `docker` first on PATH: it fails when
#      it finds no explorer-api, or one with no IP, or one that publishes a
#      port, or when the network is missing or the probe fails; it passes only
#      when the probe passes. The probe's own script is run here on the host,
#      against local listeners, for its positive control and its refusal.
#
# Usage: ./tests/gmail_holder_service_unit.sh

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

LAKE=docker-compose.lake-skeleton.yml
MAIN=docker-compose.yml
TMPDIR_TEST="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_TEST"' EXIT

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "[PASS] $1"; }
fail() { FAIL=$((FAIL + 1)); echo "[FAIL] $1${2:+: $2}"; }
check() { if [ "$2" = yes ]; then pass "$1"; else fail "$1"; fi; }

if ! docker compose version >/dev/null 2>&1; then
  echo "[SKIP] docker compose not available; the static checks need it" >&2
  exit 0
fi

# render <file> <profile>: the compose file as JSON, names not values.
render() {
  docker compose -f "$1" --profile "$2" config --no-interpolate --format json 2>/dev/null || true
}

# The service's hardening, one verdict line per rule; "ok" when all hold.
HOLDER_RULES='
import json, sys
try:
    d = json.load(sys.stdin)
    s = d["services"]["gmail-holder"]
except (ValueError, KeyError):
    print("no gmail-holder service"); sys.exit()
bad = []
nets = sorted((s.get("networks") or {}).keys())
if nets != ["gmail_holder"]: bad.append("networks %r" % nets)
if s.get("network_mode"): bad.append("network_mode %r" % s["network_mode"])
if s.get("ports"): bad.append("ports %r" % s["ports"])
if s.get("expose"): bad.append("expose %r" % s["expose"])
if s.get("read_only") is not True: bad.append("read_only %r" % s.get("read_only"))
if s.get("cap_drop") != ["ALL"]: bad.append("cap_drop %r" % s.get("cap_drop"))
if s.get("cap_add") != ["IPC_LOCK"]: bad.append("cap_add %r" % s.get("cap_add"))
if "no-new-privileges:true" not in (s.get("security_opt") or []): bad.append("no no-new-privileges")
core = (s.get("ulimits") or {}).get("core")
if core not in (0, {"soft": 0, "hard": 0}): bad.append("ulimits core %r" % core)
if not s.get("mem_limit"): bad.append("no mem_limit")
user = str(s.get("user") or "")
if not user or user.split(":")[0] in ("0", "root"): bad.append("user %r" % user)
for k in ("privileged", "pid", "ipc", "devices", "cgroup_parent"):
    if s.get(k): bad.append("%s %r" % (k, s[k]))
for v in s.get("volumes") or []:
    if "docker.sock" in str(v.get("source", "")): bad.append("mounts the docker socket")
    if v.get("target") in ("/work/scripts", "/secrets/gmail-oauth-client.json", "/holder-home/.duckdb/extensions") and not v.get("read_only"):
        bad.append("%s is writable" % v.get("target"))
tmp = [t for t in s.get("tmpfs") or [] if t.startswith("/run/gmail-holder:")]
if not tmp or "mode=0700" not in tmp[0] or "noexec" not in tmp[0]:
    bad.append("socket tmpfs %r" % tmp)
env = s.get("environment") or {}
for name in env:
    if name.startswith("LAKE_KEK") and name not in ("LAKE_KEK_FINGERPRINT", "LAKE_KEK_VERSION"):
        bad.append("environment sets %s" % name)
if env.get("AWS_ACCESS_KEY_ID") != "${LAKE_S3_GMAIL_HOLDER_ACCESS_KEY:-}":
    bad.append("AWS_ACCESS_KEY_ID %r is not the holder key" % env.get("AWS_ACCESS_KEY_ID"))
if s.get("profiles") != ["gmail-holder"]: bad.append("profiles %r" % s.get("profiles"))
on = sorted(n for n, v in d["services"].items() if "gmail_holder" in (v.get("networks") or {}))
if on != ["catalog", "garage", "gmail-holder"]: bad.append("gmail_holder members %r" % on)
net = (d.get("networks") or {}).get("gmail_holder") or {}
if net.get("external"): bad.append("gmail_holder is external")
print("ok" if not bad else "; ".join(bad))
'

EXPLORER_RULES='
import json, sys
try:
    s = json.load(sys.stdin)["services"]["explorer-api"]
except (ValueError, KeyError):
    print("no explorer-api service"); sys.exit()
bad = []
if s.get("ports"): bad.append("ports %r" % s["ports"])
if s.get("network_mode"): bad.append("network_mode %r" % s["network_mode"])
nets = sorted((s.get("networks") or {}).keys())
if "gmail_holder" in nets: bad.append("on gmail_holder")
print("ok" if not bad else "; ".join(bad))
'

holder_verdict() { render "$1" gmail-holder | python3 -c "$HOLDER_RULES"; }
explorer_verdict() { render "$1" explorer | python3 -c "$EXPLORER_RULES"; }

# --- 1. static ---------------------------------------------------------------

v="$(holder_verdict "$LAKE")"
if [ "$v" = ok ]; then pass "gmail-holder: hardened as ruled, on gmail_holder only, which only garage and catalog share"
else fail "gmail-holder's service" "$v"; fi

v="$(explorer_verdict "$MAIN")"
if [ "$v" = ok ]; then pass "explorer-api: publishes no port, not on gmail_holder"
else fail "explorer-api's service" "$v"; fi

# A copy of a compose file with one change, beside the original so its
# relative paths resolve the same. Empty when the change matched nothing.
cut() {
  local src="$1" name="$2" expr="$3" copy
  copy="$(dirname "$src")/.unit-$name-$(basename "$src")"
  python3 - "$src" "$copy" "$expr" <<'PY'
import re, sys
src, copy, expr = sys.argv[1:]
old, new = expr.split("\n=>\n")
text = open(src).read()
# Not preceded by another space/tab: some `old` values are themselves
# indented (a YAML line's leading spaces), and a bare substring count also
# matches them as the tail of a MORE deeply indented line elsewhere in the
# file (e.g. a bind mount's own `read_only: true` one nesting level deeper),
# which made this ambiguous once such a mount existed (system_3 #15447).
# Other `old` values start mid-line (e.g. inside a comma-separated tmpfs
# options string) and still match there, since the excluded characters are
# only space/tab, not "anything".
pattern = re.compile(r"(?<![ \t])" + re.escape(old))
matches = list(pattern.finditer(text))
if len(matches) != 1:
    sys.exit(0)
m = matches[0]
open(copy, "w").write(text[:m.start()] + new + text[m.end():])
PY
  if [ -f "$copy" ]; then echo "$copy"; fi
}
COPIES=()
trap 'rm -rf "$TMPDIR_TEST"; rm -f "${COPIES[@]:-}"' EXIT

# Each control: a name, the file, the exact text and its replacement, and
# what the verdict must then name.
control() {
  local name="$1" file="$2" expr="$3" want="$4" copy v
  copy="$(cut "$file" "$name" "$expr")"
  if [ -z "$copy" ]; then fail "negative control $name: the change matched nothing"; return; fi
  COPIES+=("$copy")
  if [ "$file" = "$LAKE" ]; then v="$(holder_verdict "$copy")"; else v="$(explorer_verdict "$copy")"; fi
  case "$v" in
    *"$want"*) pass "negative control $name: caught ($want)" ;;
    *) fail "negative control $name: not caught" "$v" ;;
  esac
}

control holder-on-lake "$LAKE" '    networks:
      - gmail_holder

networks:
=>
    networks:
      - gmail_holder
      - lake

networks:' "networks ['gmail_holder', 'lake']"
control holder-port "$LAKE" '    mem_limit: 2g
=>
    mem_limit: 2g
    ports:
      - "127.0.0.1:9999:9999"' "ports"
control holder-network-mode "$LAKE" '    mem_limit: 2g
=>
    mem_limit: 2g
    network_mode: "service:garage"' "network_mode"
control cap-sys-admin "$LAKE" '    cap_add: [IPC_LOCK]
=>
    cap_add: [IPC_LOCK, SYS_ADMIN]' "cap_add"
control cap-drop-none "$LAKE" '    cap_drop: [ALL]
=>
    cap_drop: [NET_RAW]' "cap_drop"
control writable-root "$LAKE" '    read_only: true
=>
    read_only: false' "read_only"
control no-new-privileges-gone "$LAKE" '      - no-new-privileges:true
    ulimits:
      core: 0
=>
      - apparmor:unconfined
    ulimits:
      core: 0' "no no-new-privileges"
control core-files "$LAKE" '      core: 0
    mem_limit: 2g
=>
      core: -1
    mem_limit: 2g' "ulimits core"
control no-mem-limit "$LAKE" '    mem_limit: 2g
    environment:
      HOME: /holder-home
=>
    environment:
      HOME: /holder-home' "no mem_limit"
control root-user "$LAKE" '    user: "${GMAIL_HOLDER_UID:-1000}:${GMAIL_HOLDER_GID:-1000}"
=>
    user: "0:0"' "user"
control kek-hex-env "$LAKE" '      LAKE_KEK_FINGERPRINT: ${LAKE_KEK_FINGERPRINT:-}
      LAKE_KEK_VERSION: ${LAKE_KEK_VERSION:-1}
    tmpfs:
=>
      LAKE_KEK_FINGERPRINT: ${LAKE_KEK_FINGERPRINT:-}
      LAKE_KEK_VERSION: ${LAKE_KEK_VERSION:-1}
      LAKE_KEK_HEX: ${LAKE_KEK_HEX:-}
    tmpfs:' "environment sets LAKE_KEK_HEX"
control runner-key "$LAKE" '      AWS_ACCESS_KEY_ID: ${LAKE_S3_GMAIL_HOLDER_ACCESS_KEY:-}
=>
      AWS_ACCESS_KEY_ID: ${LAKE_S3_ACCESS_KEY:-}' "is not the holder key"
control docker-socket "$LAKE" '      - ./scripts:/work/scripts:ro
=>
      - ./scripts:/work/scripts:ro
      - /var/run/docker.sock:/var/run/docker.sock' "docker socket"
control writable-scripts "$LAKE" '      - ./scripts:/work/scripts:ro
=>
      - ./scripts:/work/scripts' "/work/scripts is writable"
control socket-tmpfs-exec "$LAKE" 'size=65536,noexec,nosuid,nodev
=>
size=65536,nosuid,nodev' "socket tmpfs"
control garage-off-the-bridge "$LAKE" '      # garage by name there, and shares no network with explorer-api.
      - gmail_holder
=>
      # garage by name there, and shares no network with explorer-api.' "gmail_holder members ['catalog', 'gmail-holder']"
control no-profile "$LAKE" '    profiles: ["gmail-holder"]
    restart: unless-stopped
=>
    restart: unless-stopped' "profiles"
control explorer-port "$MAIN" '      - explorer_api
      - lake
    # Healthy on a 200 from /health
=>
      - explorer_api
      - lake
    ports:
      - "127.0.0.1:8000:8000"
    # Healthy on a 200 from /health' "ports"

# --- 2. holder_network_check, with a fake docker ---------------------------------

FAKE_BIN="$TMPDIR_TEST/bin"
ROOT_DIR="$TMPDIR_TEST/root"
LOG="$TMPDIR_TEST/docker.log"
mkdir -p "$FAKE_BIN" "$ROOT_DIR"
: > "$ROOT_DIR/lake-skeleton.env"
REAL_DOCKER="$(command -v docker)"
cat > "$FAKE_BIN/docker" <<SHIM
#!/usr/bin/env bash
echo "ARGV: \$*" >> "$LOG"
case "\$*" in
  compose*" config --no-interpolate "*) exec "$REAL_DOCKER" "\$@" ;;
  compose*" run --rm duckdb "*) exit 0 ;;
  compose*"build -q gmail-holder") exit "\${FAKE_BUILD_RC:-0}" ;;
  compose*" up -d gmail-holder") echo "UP-FPR: \${LAKE_KEK_FINGERPRINT:-<unset>}" >> "$LOG" ;;
  compose*" exec -T gmail-holder python "*) printf '%s\n' "\${FAKE_HOLDER_STATE:-}" ;;
  "ps -q --filter label=com.docker.compose.service=explorer-api") printf '%s' "\${FAKE_EXPLORERS:-}" | tr ' ' '\n' ;;
  "inspect -f {{range .NetworkSettings.Networks}}"*) printf '%s\n' "\${FAKE_IPS:-}" ;;
  "inspect -f {{range \\\$p, \\\$b := .NetworkSettings.Ports}}"*) printf '%s\n' "\${FAKE_PORTS:-}" ;;
  "network inspect "*) exit "\${FAKE_NET_RC:-0}" ;;
  "run --rm --pull never --network "*) printf '%s\n' "\${FAKE_PROBE_OUT:-}"; exit "\${FAKE_PROBE_RC:-0}" ;;
esac
exit 0
SHIM
chmod +x "$FAKE_BIN/docker"

OUT="$TMPDIR_TEST/out"
run_verify() {
  : > "$LOG"; RC=0
  env -u LAKE_VERIFY_EXPLORER_CONTAINER PATH="$FAKE_BIN:$PATH" LAKE_SKELETON_ROOT="$ROOT_DIR" "$@" \
    bash ./scripts/lake-skeleton.sh verify > "$OUT" 2>&1 || RC=$?
}
has() { grep -qF -- "$1" "$OUT" && echo yes || echo no; }
# The probe's docker run argv on one line: its -c script spans several.
probe_argv() { sed -n '/^ARGV: run --rm --pull never/,/^ARGV: /p' "$LOG" | tr '\n' ' ' | sed 's/ ARGV: .*//'; echo; }

run_verify FAKE_EXPLORERS="" FAKE_PROBE_RC=0
check "no explorer-api found: verify exits 1" "$([ "$RC" = 1 ] && echo yes || echo no)"
check "no explorer-api found: says a check with nothing to try is not a pass" "$(has "a check with nothing to try is not a pass")"
check "no explorer-api found: no probe runs" "$(grep -q '^ARGV: run --rm --pull never' "$LOG" && echo no || echo yes)"

run_verify FAKE_EXPLORERS="abc" FAKE_IPS="" FAKE_PROBE_RC=0
check "explorer-api with no IP: verify exits 1" "$([ "$RC" = 1 ] && has "a check with nothing to try is not a pass" | grep -qx yes && echo yes || echo no)"

run_verify FAKE_EXPLORERS="abc" FAKE_IPS="172.20.0.5 172.21.0.3 " FAKE_PORTS="" FAKE_PROBE_RC=0
check "all good: verify exits 0" "$([ "$RC" = 0 ] && echo yes || echo no)"
check "all good: the static check passes" "$(has "[PASS] gmail-holder is on gmail_holder only, with no published port")"
check "all good: says explorer-api publishes no port" "$(has "[PASS] explorer-api publishes no host port")"
check "all good: the probe runs on the holder's network, unprivileged, with every explorer IP" "$(
  probe_argv | grep -q '^ARGV: run --rm --pull never --network aspirant-lake-skeleton_gmail_holder --cap-drop ALL --read-only --security-opt no-new-privileges:true --entrypoint python aspirant-gmail-holder:local -c .* 172\.20\.0\.5 172\.21\.0\.3 *$' && echo yes || echo no)"
check "all good: the probe mounts nothing and takes no environment" "$(probe_argv | grep -qE ' (-v|--volume|--mount|--env-file|-e|--env) ' && echo no || echo yes)"

# A copy's verify probes the copy's own holder image, the tag its compose build
# gave it, never the live aspirant-gmail-holder:local (system_3 #15267).
run_verify LAKE_SKELETON_NAME=hcopy-t FAKE_EXPLORERS="abc" FAKE_IPS="172.20.0.5" FAKE_PORTS="" FAKE_PROBE_RC=0
check "a copy: verify exits 0" "$([ "$RC" = 0 ] && echo yes || echo no)"
check "a copy: the probe runs the copy's image on the copy's network" "$(
  probe_argv | grep -q '^ARGV: run --rm --pull never --network aspirant-hcopy-t_gmail_holder --cap-drop ALL --read-only --security-opt no-new-privileges:true --entrypoint python aspirant-gmail-holder:copy-hcopy-t -c ' && echo yes || echo no)"
check "a copy: the probe never names the live image" "$(probe_argv | grep -q 'aspirant-gmail-holder:local' && echo no || echo yes)"

run_verify FAKE_EXPLORERS="abc def" FAKE_IPS="172.20.0.5" FAKE_PORTS="" FAKE_PROBE_RC=0
check "two explorer-api containers: both are inspected" "$([ "$(grep -c '^ARGV: inspect -f {{range .NetworkSettings.Networks}}' "$LOG")" = 2 ] && echo yes || echo no)"

run_verify FAKE_EXPLORERS="abc" FAKE_IPS="172.20.0.5" FAKE_PORTS="8000/tcp " FAKE_PROBE_RC=0
check "explorer-api publishes a port: verify exits 1, names it" "$([ "$RC" = 1 ] && has "explorer-api publishes a host port (8000/tcp)" | grep -qx yes && echo yes || echo no)"

run_verify FAKE_EXPLORERS="abc" FAKE_IPS="172.20.0.5" FAKE_NET_RC=1
check "gmail_holder network missing: verify exits 1, no probe" "$([ "$RC" = 1 ] && ! grep -q '^ARGV: run --rm --pull never' "$LOG" && has "does not exist" | grep -qx yes && echo yes || echo no)"

run_verify FAKE_EXPLORERS="abc" FAKE_IPS="172.20.0.5" FAKE_BUILD_RC=1
check "holder image cannot build: verify exits 1, no probe" "$([ "$RC" = 1 ] && ! grep -q '^ARGV: run --rm --pull never' "$LOG" && echo yes || echo no)"

run_verify FAKE_EXPLORERS="abc" FAKE_IPS="172.20.0.5" FAKE_PROBE_RC=1 FAKE_PROBE_OUT="  [FAIL] the probe reaches explorer-api at 172.20.0.5:8000"
check "the probe fails: verify exits 1" "$([ "$RC" = 1 ] && has "the probe reaches explorer-api" | grep -qx yes && echo yes || echo no)"

c="$(cut scripts/lake-skeleton.sh no-holder-check '    holder_network_check || verify_rc=1
=>
    true')"
if [ -n "$c" ]; then
  COPIES+=("$c")
  : > "$LOG"; RC=0
  PATH="$FAKE_BIN:$PATH" LAKE_SKELETON_ROOT="$ROOT_DIR" FAKE_EXPLORERS="" bash "$c" verify > "$OUT" 2>&1 || RC=$?
  check "negative control: a verify without the holder check exits 0 with no explorer-api" "$([ "$RC" = 0 ] && echo yes || echo no)"
else
  fail "negative control no-holder-check: the change matched nothing"
fi

# --- gmail-holder-up: refuses before docker when a mount or a value is missing ---------
#
# The fingerprint comes from the verb's shell, never the env file (system_3
# #15332): the cell's env file has no LAKE_KEK_FINGERPRINT line, and full_env
# writes none either.

SEC="$TMPDIR_TEST/secrets"; STG="$TMPDIR_TEST/staging"
mkdir -p "$SEC/gmail" "$STG"; echo '{}' > "$SEC/gmail-oauth-client.json"
full_env() {
  printf '%s\n' LAKE_S3_GMAIL_HOLDER_ACCESS_KEY=GKsynthetic LAKE_S3_GMAIL_HOLDER_SECRET_KEY=synthetic \
    LAKE_CATALOG_GMAIL_INGEST_DSN=postgresql://synthetic@catalog/x \
    LAKE_CATALOG_GMAIL_LINKER_DSN=postgresql://synthetic@catalog/y \
    > "$ROOT_DIR/lake-skeleton.env"
}
FPR=630dcd2966c43366
# run_up [VAR=value ...]: the shell fingerprint is $UP_FPR (default $FPR);
# UP_FPR= runs with none. UP_SCRIPT picks the script (default the real one).
run_up() {
  : > "$LOG"; RC=0
  local fpr_arg=()
  [ -z "${UP_FPR-$FPR}" ] || fpr_arg=(LAKE_KEK_FINGERPRINT="${UP_FPR-$FPR}")
  env -u LAKE_KEK_FINGERPRINT -u LAKE_KEK_HEX PATH="$FAKE_BIN:$PATH" LAKE_SKELETON_ROOT="$ROOT_DIR" \
    GMAIL_SECRETS_DIR="$SEC" GMAIL_STAGING_DIR="$STG" "${fpr_arg[@]}" "$@" \
    timeout 20 bash "${UP_SCRIPT:-./scripts/lake-skeleton.sh}" gmail-holder-up > "$OUT" 2>&1 || RC=$?
}
no_docker_but_config() { grep '^ARGV: ' "$LOG" | grep -qv ' config ' && echo no || echo yes; }

full_env
run_up GMAIL_STAGING_DIR="$TMPDIR_TEST/no-such-staging"
check "gmail-holder-up, no staging dir: refuses, names it, starts nothing" \
  "$([ "$RC" = 1 ] && has "no-such-staging does not exist" | grep -qx yes && [ "$(no_docker_but_config)" = yes ] && echo yes || echo no)"
run_up GMAIL_SECRETS_DIR="$TMPDIR_TEST/no-such-secrets"
check "gmail-holder-up, no secrets dir: refuses, starts nothing" \
  "$([ "$RC" = 1 ] && has "no-such-secrets/gmail does not exist" | grep -qx yes && [ "$(no_docker_but_config)" = yes ] && echo yes || echo no)"
mv "$SEC/gmail-oauth-client.json" "$SEC/moved.json"
run_up
check "gmail-holder-up, no OAuth client file: refuses, starts nothing" \
  "$([ "$RC" = 1 ] && has "gmail-oauth-client.json does not exist" | grep -qx yes && [ "$(no_docker_but_config)" = yes ] && echo yes || echo no)"
mv "$SEC/moved.json" "$SEC/gmail-oauth-client.json"
sed -i 's/^LAKE_S3_GMAIL_HOLDER_SECRET_KEY=.*/LAKE_S3_GMAIL_HOLDER_SECRET_KEY=pending/' "$ROOT_DIR/lake-skeleton.env"
run_up
check "gmail-holder-up, a pending holder key: refuses by name, starts nothing" \
  "$([ "$RC" = 1 ] && has "LAKE_S3_GMAIL_HOLDER_SECRET_KEY is not set" | grep -qx yes && [ "$(no_docker_but_config)" = yes ] && echo yes || echo no)"
check "gmail-holder-up's refusal does not print the env's values" "$(grep -qE 'synthetic|630dcd' "$OUT" && echo no || echo yes)"
full_env

# The fingerprint (#15332): from the shell, refused when absent or malformed,
# and handed to compose for the holder's container config.
UP_FPR= run_up
check "gmail-holder-up, no fingerprint in the shell: refuses, names the shell form, starts nothing" \
  "$([ "$RC" = 1 ] && has "LAKE_KEK_FINGERPRINT=<fingerprint> ./scripts/lake-skeleton.sh gmail-holder-up" | grep -qx yes && [ "$(no_docker_but_config)" = yes ] && echo yes || echo no)"
check "gmail-holder-up, no fingerprint: the refusal does not send you to up" \
  "$(grep -qE "run '[^']*' up first|lake-skeleton.sh up" "$OUT" && echo no || echo yes)"
UP_FPR=630dcd29 run_up
check "gmail-holder-up, a malformed fingerprint: refuses, starts nothing" \
  "$([ "$RC" = 1 ] && has "16 hex characters" | grep -qx yes && [ "$(no_docker_but_config)" = yes ] && echo yes || echo no)"
UP_FPR=630DCD2966C43366 run_up FAKE_HOLDER_STATE="awaiting_key 0"
check "gmail-holder-up, an env file with no fingerprint line and the fingerprint in the shell: starts the holder" \
  "$([ "$RC" = 0 ] && grep -q '^ARGV: compose .* up -d gmail-holder$' "$LOG" && has "gmail-holder: awaiting_key" | grep -qx yes && echo yes || echo no)"
check "gmail-holder-up hands compose the shell's fingerprint, lower-cased" \
  "$(grep -qx "UP-FPR: $FPR" "$LOG" && echo yes || echo no)"
check "gmail-holder-up's closing line gives lake-key-load's fingerprint form" \
  "$(has "Load the key with: LAKE_KEK_FINGERPRINT=<fingerprint> ./scripts/lake-skeleton.sh lake-key-load")"
check "the env file was not written: still no fingerprint line" \
  "$(grep -q '^LAKE_KEK_FINGERPRINT' "$ROOT_DIR/lake-skeleton.env" && echo no || echo yes)"
c="$(cut scripts/lake-skeleton.sh env-file-fingerprint '               LAKE_CATALOG_GMAIL_INGEST_DSN LAKE_CATALOG_GMAIL_LINKER_DSN; do
=>
               LAKE_CATALOG_GMAIL_INGEST_DSN LAKE_CATALOG_GMAIL_LINKER_DSN LAKE_KEK_FINGERPRINT; do')"
if [ -n "$c" ]; then
  COPIES+=("$c")
  # As before #15332: the fingerprint required in the env file. The cell's env file refuses.
  UP_SCRIPT="$c" run_up FAKE_HOLDER_STATE="awaiting_key 0"
  check "negative control: requiring the fingerprint in the env file refuses the cell's env file" \
    "$([ "$RC" = 1 ] && has "LAKE_KEK_FINGERPRINT is not set in" | grep -qx yes && [ "$(no_docker_but_config)" = yes ] && echo yes || echo no)"
else
  fail "negative control env-file-fingerprint: the change matched nothing"
fi
c="$(cut scripts/lake-skeleton.sh no-fingerprint-refusal '    fingerprint_preflight gmail-holder-up
=>
    true')"
if [ -n "$c" ]; then
  COPIES+=("$c")
  UP_FPR= UP_SCRIPT="$c" run_up FAKE_HOLDER_STATE="awaiting_key 0"
  check "negative control: without the fingerprint refusal, the holder starts with none" \
    "$(grep -qx 'UP-FPR: <unset>' "$LOG" && echo yes || echo no)"
else
  fail "negative control no-fingerprint-refusal: the change matched nothing"
fi
c="$(cut scripts/lake-skeleton.sh no-mount-refusal '      if [ ! -d "$path" ]; then
=>
      if false; then')"
if [ -n "$c" ]; then
  COPIES+=("$c")
  # A copy without the refusal goes on to docker (here the fake), past the point the real verb stops.
  : > "$LOG"; RC=0
  PATH="$FAKE_BIN:$PATH" LAKE_SKELETON_ROOT="$ROOT_DIR" GMAIL_SECRETS_DIR="$SEC" GMAIL_STAGING_DIR="$TMPDIR_TEST/no-such-staging" \
    LAKE_KEK_FINGERPRINT="$FPR" timeout 10 bash "$c" gmail-holder-up > "$OUT" 2>&1 || RC=$?
  check "negative control: without the mount refusal, gmail-holder-up calls docker up" \
    "$(grep -q '^ARGV: compose .* up -d gmail-holder$' "$LOG" && echo yes || echo no)"
else
  fail "negative control no-mount-refusal: the change matched nothing"
fi
: > "$ROOT_DIR/lake-skeleton.env"

# --- the probe's own script, on the host ------------------------------------------
#
# Extracted from lake-skeleton.sh as it is, with the two control hosts turned
# into local listeners. A listener on a third port stands for explorer-api.

PROBE="$TMPDIR_TEST/probe.py"
sed -n "/\"\\\$GMAIL_HOLDER_IMAGE\" -c '\$/,/^' \\\$ips; then\$/p" scripts/lake-skeleton.sh | sed '1d;$d' > "$PROBE"
check "the probe's script was found" "$([ -s "$PROBE" ] && grep -q 'garage", 3900' "$PROBE" && echo yes || echo no)"
LISTEN="$TMPDIR_TEST/listen.py"
cat > "$LISTEN" <<'PY'
import socket, sys, time
socks = []
for port in sys.argv[1:]:
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", int(port))); s.listen(8); socks.append(s)
print("ready", flush=True)
time.sleep(60)
PY
ports="$(python3 -c 'import socket
ps=[]
for _ in range(3):
    s=socket.socket(); s.bind(("127.0.0.1",0)); ps.append(s.getsockname()[1]); s.close()
print(*ps)')"
set -- $ports
P_GARAGE=$1 P_CATALOG=$2 P_EXPLORER=$3
# The probe with its hosts and ports pointed at the listeners.
LOCAL_PROBE="$TMPDIR_TEST/probe-local.py"
sed -e "s/(\"garage\", 3900)/(\"127.0.0.1\", $P_GARAGE)/; s/(\"catalog\", 5432)/(\"127.0.0.1\", $P_CATALOG)/" \
    -e "s/reach(ip, 8000)/reach(ip, $P_EXPLORER)/; s/%s:8000/%s:$P_EXPLORER/g" "$PROBE" > "$LOCAL_PROBE"
python3 "$LISTEN" "$P_GARAGE" "$P_CATALOG" > "$TMPDIR_TEST/l1" &
L1=$!
for _ in $(seq 1 50); do grep -q ready "$TMPDIR_TEST/l1" 2>/dev/null && break; sleep 0.1; done
RC=0; python3 "$LOCAL_PROBE" 127.0.0.1 > "$OUT" 2>&1 || RC=$?
check "probe: controls reached, explorer not reachable: exit 0" "$([ "$RC" = 0 ] && has "[PASS] no route to explorer-api at 127.0.0.1:$P_EXPLORER" | grep -qx yes && echo yes || echo no)"
python3 "$LISTEN" "$P_EXPLORER" > "$TMPDIR_TEST/l2" &
L2=$!
for _ in $(seq 1 50); do grep -q ready "$TMPDIR_TEST/l2" 2>/dev/null && break; sleep 0.1; done
RC=0; python3 "$LOCAL_PROBE" 127.0.0.1 > "$OUT" 2>&1 || RC=$?
check "probe: explorer reachable: exit 1, names it" "$([ "$RC" = 1 ] && has "the probe reaches explorer-api at 127.0.0.1:$P_EXPLORER" | grep -qx yes && echo yes || echo no)"
kill "$L1" 2>/dev/null || true; wait "$L1" 2>/dev/null || true
RC=0; python3 "$LOCAL_PROBE" 127.0.0.1 > "$OUT" 2>&1 || RC=$?
check "probe: controls unreachable: exit 1, and no explorer verdict is given" \
  "$([ "$RC" = 1 ] && has "so a refusal below would prove nothing" | grep -qx yes && ! grep -q "explorer-api at" "$OUT" && echo yes || echo no)"
kill "$L2" 2>/dev/null || true; wait "$L2" 2>/dev/null || true

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
