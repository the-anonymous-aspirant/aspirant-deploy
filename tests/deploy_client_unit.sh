#!/usr/bin/env bash
set -euo pipefail

# Unit tests for scripts/deploy-client.sh (system_3 #13082, security c82074).
#
# Part 1 sources the script in library mode and tests its pure helpers.
# Part 2 runs the script itself against a stub `docker` on PATH that keeps a
# small state (which slot runs, which is on the tunnel network) and records
# every argv, so the flip's order and each refusal are checked without Docker.
#
# Usage: ./tests/deploy_client_unit.sh

cd "$(dirname "${BASH_SOURCE[0]}")/.."
REPO="$PWD"

TMPDIR_TEST="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_TEST"' EXIT

PASS=0
FAIL=0

assert_eq() {
  local expected="$1" actual="$2" label="$3"
  if [[ "$expected" == "$actual" ]]; then
    PASS=$((PASS + 1))
    printf "  PASS  %s\n" "$label"
  else
    FAIL=$((FAIL + 1))
    printf "  FAIL  %s — expected %q got %q\n" "$label" "$expected" "$actual"
  fi
}

# ---------------------------------------------------------------------------
# Part 1: pure helpers.
(
  export ASPIRANT_DEPLOY_CLIENT_LIB=1
  # shellcheck disable=SC1091
  source ./scripts/deploy-client.sh
  declare -f other_slot resolve_swap_target classify_state legacy_override_slot port_target
  echo "TUNNEL_ALIAS=$TUNNEL_ALIAS"
) > "$TMPDIR_TEST/lib.sh"
# shellcheck disable=SC1091
source "$TMPDIR_TEST/lib.sh"

assert_eq "green" "$(other_slot blue)" "other_slot blue -> green"
assert_eq "blue" "$(other_slot green)" "other_slot green -> blue"

assert_eq "green" "$(resolve_swap_target blue)" "swap with no arg toggles blue -> green"
assert_eq "blue" "$(resolve_swap_target green)" "swap with no arg toggles green -> blue"
assert_eq "noop" "$(resolve_swap_target green green)" "swap green while green active -> noop"
assert_eq "noop" "$(resolve_swap_target blue blue)" "swap blue while blue active -> noop"
assert_eq "green" "$(resolve_swap_target blue green)" "swap green while blue active -> green"
assert_eq "blue" "$(resolve_swap_target green blue)" "swap blue while green active -> blue"
assert_eq "invalid" "$(resolve_swap_target blue purple)" "swap rejects unknown slot"

# classify_state <blue-running> <green-running> <blue-tunnel> <green-tunnel>
assert_eq "live blue" "$(classify_state 1 0 alias none)" "state: blue runs with the alias -> live blue"
assert_eq "live green" "$(classify_state 0 1 none alias)" "state: green runs with the alias -> live green"
assert_eq "detached blue" "$(classify_state 1 0 none none)" "state: blue runs off the tunnel -> detached blue"
assert_eq "detached green" "$(classify_state 0 1 none none)" "state: green runs off the tunnel -> detached green"
assert_eq "error both slots are running" "$(classify_state 1 1 alias none)" "state: both running is an error (point 2)"
assert_eq "error both slots are running" "$(classify_state 1 1 alias alias)" "state: both running on the tunnel is an error"
assert_eq "error no slot is running" "$(classify_state 0 0 none none)" "state: neither running is an error (point 2)"
assert_eq "error no slot is running" "$(classify_state 0 0 alias none)" "state: neither running, one still attached, is an error"
assert_eq "error client-green is stopped but still on the tunnel network" "$(classify_state 1 0 alias alias)" \
  "state: a stopped slot left on the tunnel is an error"
assert_eq "error client-blue is stopped but still on the tunnel network" "$(classify_state 0 1 bare alias)" \
  "state: a stopped slot on the tunnel without the alias is an error too"
assert_eq "error client-blue is on the tunnel network without client-active" "$(classify_state 1 0 bare none)" \
  "state: the live slot on the tunnel without the alias is an error"

OV="$TMPDIR_TEST/override.yml"
printf 'services:\n  client-green:\n    ports:\n      - "127.0.0.1:8999:80"\n' > "$OV"
assert_eq "green" "$(legacy_override_slot "$OV")" "legacy_override_slot reads green"
printf 'services:\n  client-blue:\n    ports:\n      - "127.0.0.1:8999:80"\n' > "$OV"
assert_eq "blue" "$(legacy_override_slot "$OV")" "legacy_override_slot reads blue"

assert_eq "80" "$(port_target web)" "port web -> container port 80"
assert_eq "8098" "$(port_target break-glass)" "port break-glass -> container port 8098"
assert_eq "invalid" "$(port_target ssh)" "port rejects an unknown name"

# ---------------------------------------------------------------------------
# Part 2: the script against a stub docker.
#
# State, one file per fact under $ST: run_<slot> (1|0), tun_<slot>
# (alias|bare|none), health_<slot> (exit code of the in-container wget),
# no_tunnel (present: the project has no tunnel network). A force-recreate
# drops the run-time tunnel attachment, as Docker does. Every argv goes to
# $ST/log, one line each.

BIN="$TMPDIR_TEST/bin"; mkdir -p "$BIN"
cat > "$BIN/docker" <<'EOF'
#!/usr/bin/env bash
ST="$STUB_STATE"
echo "$*" >> "$ST/log"
get() { cat "$ST/$1" 2>/dev/null || echo "$2"; }
slot_of() { local a; for a in "$@"; do case "$a" in client-blue|cid-blue) echo blue; return;; client-green|cid-green) echo green; return;; esac; done; }
if [[ "$1" == compose ]]; then
  shift
  case "$1" in
    ps)
      s="$(slot_of "$@")"
      if [[ " $* " == *" --status running "* ]]; then
        [[ "$(get "run_$s" 0)" == 1 ]] && echo "cid-$s"
      elif [[ " $* " == *" -a -q "* ]]; then
        echo "cid-$s"
      else
        echo "NAME STATUS"
      fi
      exit 0 ;;
    exec) exit "$(get "health_$(slot_of "$@")" 0)" ;;
    pull) exit 0 ;;
    up)
      s="$(slot_of "$@")"; echo 1 > "$ST/run_$s"
      [[ " $* " == *" --force-recreate "* ]] && echo none > "$ST/tun_$s"
      exit 0 ;;
    stop) echo 0 > "$ST/run_$(slot_of "$@")"; exit 0 ;;
  esac
  exit 0
fi
case "$1" in
  inspect)
    s="$(slot_of "$@")"
    if [[ "$*" == *com.docker.compose.project* ]]; then echo proj; exit 0; fi
    echo "defaultnet=client-$s,"
    case "$(get "tun_$s" none)" in
      alias) echo "tunnelnet=client-$s,client-active," ;;
      bare)  echo "tunnelnet=client-$s," ;;
    esac
    exit 0 ;;
  network)
    case "$2" in
      ls) [[ -f "$ST/no_tunnel" ]] || echo tunnelnet; exit 0 ;;
      connect) [[ -f "$ST/connect_fails" ]] && exit 1; echo alias > "$ST/tun_$(slot_of "$@")"; exit 0 ;;
      disconnect) echo none > "$ST/tun_$(slot_of "$@")"; exit 0 ;;
    esac ;;
  port)
    s="$(slot_of "$@")"
    case "$s:$3" in
      blue:80/tcp) echo 127.0.0.1:8999 ;; blue:8098/tcp) echo 127.0.0.1:8098 ;;
      green:80/tcp) echo 127.0.0.1:8997 ;; green:8098/tcp) echo 127.0.0.1:8096 ;;
    esac
    exit 0 ;;
esac
exit 0
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$BIN/sleep"
chmod +x "$BIN/docker" "$BIN/sleep"

# A scratch deploy root: the script cds to its own parent, so the override
# file it reads and removes lives here, never in this checkout.
ROOT="$TMPDIR_TEST/root"; mkdir -p "$ROOT/scripts"
cp "$REPO/scripts/deploy-client.sh" "$ROOT/scripts/deploy-client.sh"

ST="$TMPDIR_TEST/state"
# setup <blue-run> <green-run> <blue-tun> <green-tun>
setup() {
  rm -rf "$ST"; mkdir -p "$ST"; : > "$ST/log"
  echo "$1" > "$ST/run_blue"; echo "$2" > "$ST/run_green"
  echo "$3" > "$ST/tun_blue"; echo "$4" > "$ST/tun_green"
  rm -f "$ROOT/docker-compose.override.yml"
}
RC=0; OUT=""
run() {  # run <args...>: sets RC and OUT (stdout+stderr)
  RC=0
  OUT="$(PATH="$BIN:$PATH" STUB_STATE="$ST" SMOKE_SKIP=1 bash "$ROOT/scripts/deploy-client.sh" "$@" 2>&1)" || RC=$?
}
state() { echo "$(cat "$ST/run_blue")$(cat "$ST/tun_blue") $(cat "$ST/run_green")$(cat "$ST/tun_green")"; }
writes() {  # the state-changing docker calls, in order
  grep -E '^(compose (pull|up|stop)|network (connect|disconnect))' "$ST/log" | sed 's/ --alias client-active//' || true
}
line_of() { grep -nE "$1" "$ST/log" | head -1 | cut -d: -f1; }

# deploy from blue: pull + recreate green, check it, attach it, detach blue, stop blue.
setup 1 0 alias none
run deploy
assert_eq "0" "$RC" "deploy from blue exits 0"
assert_eq "0none 1alias" "$(state)" "deploy from blue: green runs with the alias, blue stopped and off the tunnel"
assert_eq "compose pull client-green
compose up -d --no-deps --force-recreate client-green
network connect tunnelnet cid-green
network disconnect tunnelnet cid-blue
compose stop client-blue" "$(writes)" "deploy: the flip's writes, in order"
CHECK="$(line_of '^compose exec -T client-green')"; CONNECT="$(line_of '^network connect')"
assert_eq "yes" "$([[ -n "$CHECK" && "$CHECK" -lt "$CONNECT" ]] && echo yes || echo no)" \
  "deploy: green joins the tunnel only after its health check (point 1)"
assert_eq "0" "$(grep -c 'client-blue' <(grep -E '^compose up' "$ST/log") || true)" "deploy: the serving slot is never recreated"

# deploy whose new slot fails its check: it never joins the tunnel and is stopped.
setup 1 0 alias none
echo 1 > "$ST/health_green"
run deploy
assert_eq "1" "$RC" "deploy with a failing health check exits 1"
assert_eq "1alias 0none" "$(state)" "failed deploy: blue still live with the alias, green stopped"
assert_eq "0" "$(grep -cE '^network (connect|disconnect)' "$ST/log" || true)" "failed deploy: no network connect or disconnect at all"

# deploy whose attach fails: the new slot is stopped, the old one keeps serving.
setup 1 0 alias none
touch "$ST/connect_fails"
run deploy
assert_eq "1" "$RC" "deploy whose attach fails exits 1"
assert_eq "1alias 0none" "$(state)" "failed attach: blue still live, green stopped"
assert_eq "0" "$(grep -c '^network disconnect' "$ST/log" || true)" "failed attach: the live slot is never detached"

# swap from green: start blue (no pull, no recreate), check, attach, detach, stop.
setup 0 1 none alias
run swap
assert_eq "0" "$RC" "bare swap from green exits 0"
assert_eq "1alias 0none" "$(state)" "bare swap from green: blue live"
assert_eq "compose up -d --no-deps client-blue
network connect tunnelnet cid-blue
network disconnect tunnelnet cid-green
compose stop client-green" "$(writes)" "swap: starts without pull or recreate, then the same flip"
assert_eq "1" "$(grep -c '^compose exec -T client-blue' "$ST/log")" "swap: health-checks the slot it attaches"

setup 0 1 none alias
run swap green
assert_eq "0" "$RC" "swap to the live slot exits 0"
assert_eq "" "$(writes)" "swap to the live slot writes nothing"

setup 1 0 alias none
run swap purple
assert_eq "2" "$RC" "swap to an unknown slot exits 2"

# Unclear states: every verb refuses with 3 before any write (point 2).
for case in "both-running 1 1 alias none" "neither-running 0 0 none none" \
            "stopped-on-tunnel 1 0 alias alias" "live-without-alias 1 0 bare none" "no-tunnel-network 1 0 alias none"; do
  read -r name br gr bt gt <<<"$case"
  for verb in status deploy swap "swap green" "port web"; do
    setup "$br" "$gr" "$bt" "$gt"
    [[ "$name" == no-tunnel-network ]] && touch "$ST/no_tunnel"
    # shellcheck disable=SC2086
    run $verb
    assert_eq "3 " "$RC $(writes | tr '\n' ' ')" "$name: '$verb' refuses with 3 and writes nothing"
  done
done
setup 1 1 alias none
run status
assert_eq "1" "$(grep -c 'REFUSED: both slots are running' <<<"$OUT")" "the refusal names the state"

# The live slot off the tunnel: status says so and exits 3; deploy repairs it.
setup 1 0 none none
run status
assert_eq "3" "$RC" "detached: status exits 3"
assert_eq "1" "$(grep -c 'NOT on the tunnel network' <<<"$OUT")" "detached: status says the tunnel has no origin"
setup 1 0 none none
run deploy
assert_eq "0" "$RC" "detached: deploy goes on"
assert_eq "0none 1alias" "$(state)" "detached: deploy leaves green live with the alias"
assert_eq "0" "$(grep -c '^network disconnect' "$ST/log" || true)" "detached: nothing to detach"
setup 1 0 none none
run swap blue
assert_eq "3" "$RC" "detached: swap to the detached live slot exits 3 rather than calling it done"

# status and port read the live slot's own ports.
setup 0 1 none alias
run status
assert_eq "0" "$RC" "status with green live exits 0"
assert_eq "1" "$(grep -c 'Loopback: web 127.0.0.1:8997, break-glass 127.0.0.1:8096' <<<"$OUT")" "status prints green's ports"
run port break-glass
assert_eq "0 8096" "$RC $OUT" "port break-glass with green live -> 8096"
setup 1 0 alias none
run port web
assert_eq "0 8999" "$RC $OUT" "port web with blue live -> 8999"
setup 1 0 none none
run port break-glass
assert_eq "0" "$RC" "port still answers while the live slot is off the tunnel (break-glass is for that)"
run port ssh
assert_eq "2" "$RC" "port rejects an unknown name"

# The old override (point 5).
OVR="$ROOT/docker-compose.override.yml"
setup 1 0 alias none
printf 'services:\n  client-blue:\n    ports:\n      - "127.0.0.1:8999:80"\n' > "$OVR"
run status
assert_eq "3" "$RC" "override present: status refuses"
assert_eq "yes" "$([[ -f "$OVR" ]] && echo yes || echo no)" "override present: status leaves the file"
run migrate
assert_eq "0" "$RC" "migrate with blue live exits 0"
assert_eq "no" "$([[ -f "$OVR" ]] && echo yes || echo no)" "migrate removes the override"
assert_eq "" "$(writes)" "migrate with blue live recreates nothing (no gap)"
run migrate
assert_eq "0" "$RC" "migrate again is a no-op"

setup 0 1 none alias
printf 'services:\n  client-green:\n    ports:\n      - "127.0.0.1:8999:80"\n' > "$OVR"
run migrate
assert_eq "0" "$RC" "migrate with green live exits 0"
assert_eq "no" "$([[ -f "$OVR" ]] && echo yes || echo no)" "migrate (green) removes the override"
assert_eq "compose up -d --no-deps --force-recreate client-green
network connect tunnelnet cid-green" "$(writes)" "migrate (green): recreates green onto its own ports and re-attaches it"
assert_eq "0none 1alias" "$(state)" "migrate (green): green live with the alias"

setup 1 0 alias none
printf 'services:\n  client-green:\n    ports:\n      - "127.0.0.1:8999:80"\n' > "$OVR"
run migrate
assert_eq "3" "$RC" "migrate refuses when the file names a slot that is not live"
assert_eq "yes" "$([[ -f "$OVR" ]] && echo yes || echo no)" "a refused migrate keeps the file"
assert_eq "" "$(writes)" "a refused migrate writes nothing"

setup 1 0 alias none
printf 'services:\n  client-blue:\n    ports:\n      - "127.0.0.1:8999:80"\n' > "$OVR"
run deploy
assert_eq "0" "$RC" "deploy with the override migrates first, then deploys"
assert_eq "no" "$([[ -f "$OVR" ]] && echo yes || echo no)" "deploy's migration removes the override"
assert_eq "0none 1alias" "$(state)" "deploy after migrating: green live"

echo
echo "deploy_client_unit: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
