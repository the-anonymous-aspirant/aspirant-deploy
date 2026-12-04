#!/usr/bin/env bash
set -euo pipefail

# Blue-green client deploy with no gap on the Cloudflare Tunnel (system_3
# #13082, design (a) of #13072, security c82074).
#
# Usage:
#   ./scripts/deploy-client.sh                    # Pull latest into the standby slot + flip
#   ./scripts/deploy-client.sh status             # Show the live slot and its ports
#   ./scripts/deploy-client.sh swap [slot]        # Flip without pulling (rollback).
#                                                 # With an explicit slot (blue|green)
#                                                 # the verb is idempotent: it makes
#                                                 # THAT slot live and no-ops if it
#                                                 # already is — safe to retry.
#   ./scripts/deploy-client.sh port web|break-glass
#                                                 # Print the live slot's loopback port
#   ./scripts/deploy-client.sh migrate            # One-time cutover from the old
#                                                 # docker-compose.override.yml
#
# Each slot owns its loopback ports for good (docker-compose.yml): blue
# 127.0.0.1:8999 and 127.0.0.1:8098, green 127.0.0.1:8997 and 127.0.0.1:8096.
# The container side is 80 and 8098 on both, so the client nginx's break-glass
# source check (`"8098:<bridge gateway>"` in default.conf) holds on either.
#
# `client-active` is the tunnel's target (system_3 #10829-A1): the dashboard's
# service URL is http://client-active:80. Neither slot declares the `tunnel`
# network. The flip attaches the new slot at run time, only after it passes the
# health check, then detaches the old slot and stops it. Nothing that is
# serving is recreated, so the tunnel always has an origin (security c82074,
# points 1 and 2).
#
# Outside a flip exactly one slot runs, and it alone carries `client-active` on
# `tunnel`. Any other state stops status, deploy and swap with exit 3 before
# anything is written, because guessing a slot could put an unchecked one on
# the tunnel. The one exception is the live slot running but off the tunnel
# (it was recreated by hand): status reports it and exits 3, while deploy and
# swap go on, because their flip attaches a health-checked slot, which brings
# the origin back.
#
# Exit codes: 0 done; 1 the new slot failed (start, health check, attach);
# 2 usage; 3 the state refused the run. A 3 is not the image's fault, so
# auto-pull.sh does not mark the image bad for it.
#
# Every compose invocation targets one client service with --no-deps: an
# untargeted `docker compose up -d` pulls every project-wide missing image
# first, and would start both slots.

cd "$(dirname "${BASH_SOURCE[0]}")/.."
LEGACY_OVERRIDE="docker-compose.override.yml"
TUNNEL_ALIAS="client-active"
EXIT_STATE=3

# Pure helpers (unit-tested via ASPIRANT_DEPLOY_CLIENT_LIB=1).

other_slot() {  # other_slot <slot> -> the opposite slot
  [[ "$1" == "green" ]] && echo blue || echo green
}

resolve_swap_target() {  # resolve_swap_target <active> [requested] -> slot | "noop" | "invalid"
  local active="$1" requested="${2:-}"
  if [[ -z "$requested" ]]; then
    other_slot "$active"
    return 0
  fi
  case "$requested" in
    blue|green) ;;
    *) echo "invalid" ; return 0 ;;
  esac
  if [[ "$requested" == "$active" ]]; then
    echo "noop"
  else
    echo "$requested"
  fi
}

# classify_state <blue-running> <green-running> <blue-tunnel> <green-tunnel>
#   running is 1 or 0. tunnel is alias (on `tunnel` with client-active), bare
#   (on `tunnel` without it) or none.
#   -> "live <slot>" | "detached <slot>" | "error <reason>"
classify_state() {
  local br="$1" gr="$2" bt="$3" gt="$4"
  if [[ "$br" == 1 && "$gr" == 1 ]]; then
    echo "error both slots are running"; return 0
  fi
  if [[ "$br" != 1 && "$gr" != 1 ]]; then
    echo "error no slot is running"; return 0
  fi
  local live=blue stopped=green lt="$bt" st="$gt"
  if [[ "$gr" == 1 ]]; then
    live=green; stopped=blue; lt="$gt"; st="$bt"
  fi
  if [[ "$st" != none ]]; then
    echo "error client-$stopped is stopped but still on the tunnel network"; return 0
  fi
  case "$lt" in
    alias) echo "live $live" ;;
    none)  echo "detached $live" ;;
    *)     echo "error client-$live is on the tunnel network without $TUNNEL_ALIAS" ;;
  esac
}

# legacy_override_slot <file> -> the slot the old override made live. Before
# #13082 that file published 8999/8098 and put the alias on one slot.
legacy_override_slot() {
  if grep -q "client-green" "$1" 2>/dev/null; then echo green; else echo blue; fi
}

# port_target <name> -> the container port the name means, or "invalid".
port_target() {
  case "$1" in
    web) echo 80 ;;
    break-glass) echo 8098 ;;
    *) echo invalid ;;
  esac
}

# Test-mode escape hatch: source with ASPIRANT_DEPLOY_CLIENT_LIB=1 to expose
# the pure helpers without touching docker.
if [[ "${ASPIRANT_DEPLOY_CLIENT_LIB:-0}" -eq 1 ]]; then
  return 0
fi

# Docker readers.

slot_cid() {  # the slot's container id, running or not; empty if it has none
  docker compose ps -a -q "client-$1" 2>/dev/null | head -1
}

slot_running() {  # 1|0
  if [[ -n "$(docker compose ps -q --status running "client-$1" 2>/dev/null)" ]]; then echo 1; else echo 0; fi
}

TUNNEL_NET=""
tunnel_network() {  # the project's `tunnel` network id, found by compose's labels
  local cid project
  cid="$(slot_cid blue)"; [[ -n "$cid" ]] || cid="$(slot_cid green)"
  [[ -n "$cid" ]] || return 0
  project="$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$cid")"
  docker network ls -q --no-trunc \
    --filter "label=com.docker.compose.project=$project" \
    --filter "label=com.docker.compose.network=tunnel" | head -1
}

slot_tunnel() {  # slot_tunnel <slot> -> alias|bare|none on $TUNNEL_NET
  local cid line id aliases
  cid="$(slot_cid "$1")"
  [[ -n "$cid" ]] || { echo none; return 0; }
  while read -r line; do
    [[ -n "$line" ]] || continue
    id="${line%%=*}"; aliases="${line#*=}"
    if [[ "$id" == "$TUNNEL_NET" ]]; then
      if [[ ",$aliases" == *",$TUNNEL_ALIAS,"* ]]; then echo alias; else echo bare; fi
      return 0
    fi
  done < <(docker inspect --format '{{range $k, $v := .NetworkSettings.Networks}}{{$v.NetworkID}}={{range $v.Aliases}}{{.}},{{end}}{{"\n"}}{{end}}' "$cid")
  echo none
}

STATE="" LIVE=""
read_state() {  # sets STATE (live|detached|error) and LIVE (the slot, or the reason)
  TUNNEL_NET="$(tunnel_network)"
  if [[ -z "$TUNNEL_NET" ]]; then
    STATE=error; LIVE="no client slot or no tunnel network (cloudflared creates it: docker compose up -d cloudflared)"
    return 0
  fi
  local s
  s="$(classify_state "$(slot_running blue)" "$(slot_running green)" "$(slot_tunnel blue)" "$(slot_tunnel green)")"
  STATE="${s%% *}"; LIVE="${s#* }"
}

refuse_state() {  # print the reason and where the repair is, exit 3
  echo "REFUSED: $LIVE." >&2
  echo "Outside a flip exactly one client slot runs, and it alone carries $TUNNEL_ALIAS" >&2
  echo "on the tunnel network. Repair: docs/OPERATIONS.md, 'Client slots: an unclear state'." >&2
  exit "$EXIT_STATE"
}

refuse_override() {
  echo "REFUSED: $LEGACY_OVERRIDE still exists. Run ./scripts/deploy-client.sh migrate (docs/OPERATIONS.md, 'Client slots: the cutover')." >&2
  exit "$EXIT_STATE"
}

warn_detached() {
  echo "WARNING: client-$LIVE is running but NOT on the tunnel network: the tunnel has no origin." >&2
}

health_check() {  # health_check <slot>: the slot serves HTML on its own port 80
  local i
  for i in 1 2 3 4 5; do
    if docker compose exec -T "client-$1" wget -qO /dev/null --timeout=5 http://127.0.0.1:80/ 2>/dev/null; then
      return 0
    fi
    sleep 2
  done
  return 1
}

# flip <from> <to> <pull:0|1>: bring <to> up and check it, attach it, then
# detach <from> and stop it. <from> may be off the tunnel already.
flip() {
  local from="$1" to="$2" pull="$3"
  if [[ "$pull" == 1 ]]; then
    docker compose pull "client-$to"
    docker compose up -d --no-deps --force-recreate "client-$to"
  else
    docker compose up -d --no-deps "client-$to"
  fi
  echo "Health-checking client-$to..."
  if ! health_check "$to"; then
    echo "FAIL — stopping client-$to; it never joined the tunnel. client-$from is unchanged."
    docker compose stop "client-$to"
    exit 1
  fi
  if ! docker network connect --alias "$TUNNEL_ALIAS" "$TUNNEL_NET" "$(slot_cid "$to")"; then
    echo "FAIL — client-$to could not join the tunnel network; stopping it. client-$from is unchanged."
    docker compose stop "client-$to"
    exit 1
  fi
  if [[ "$(slot_tunnel "$from")" != none ]]; then
    if ! docker network disconnect "$TUNNEL_NET" "$(slot_cid "$from")"; then
      echo "client-$from could not leave the tunnel network; both slots serve and both stay up." >&2
      LIVE="both slots are on the tunnel network"
      refuse_state
    fi
  fi
  docker compose stop "client-$from"
  read_state
  if [[ "$STATE" != live || "$LIVE" != "$to" ]]; then
    [[ "$STATE" == error ]] || LIVE="after the flip the state is '$STATE $LIVE', not 'live $to'"
    refuse_state
  fi
}

# migrate: the one-time cutover from the old override (security c82074,
# point 5). Compose loads docker-compose.override.yml by itself, so a leftover
# file would keep publishing 8999/8098 on the slot it names, and with green
# live it would put the alias back the old way.
migrate() {
  [[ -f "$LEGACY_OVERRIDE" ]] || return 0
  local slot
  slot="$(legacy_override_slot "$LEGACY_OVERRIDE")"
  read_state
  if [[ "$STATE" != live || "$LIVE" != "$slot" ]]; then
    [[ "$STATE" == error ]] || LIVE="$LEGACY_OVERRIDE names client-$slot, but the state is '$STATE $LIVE'"
    refuse_state
  fi
  echo "Migrating from $LEGACY_OVERRIDE (client-$slot live)..."
  rm -f -- "$LEGACY_OVERRIDE"
  if [[ "$slot" == green ]]; then
    # The file gave green blue's 8999/8098, so green is recreated onto its
    # own 8997/8096. This is the one flip with a gap, and it happens once.
    echo "client-green moves to its own ports: recreating it (a gap of a few seconds, once)."
    docker compose up -d --no-deps --force-recreate client-green
    if ! health_check green; then
      echo "FAIL — client-green does not answer after its recreate, and the tunnel has no origin." >&2
      echo "Bring blue up with: ./scripts/deploy-client.sh swap blue" >&2
      exit 1
    fi
    docker network connect --alias "$TUNNEL_ALIAS" "$TUNNEL_NET" "$(slot_cid green)"
  fi
  read_state
  [[ "$STATE" == live && "$LIVE" == "$slot" ]] || refuse_state
  echo "Migrated. Active: client-$slot"
}

live_port() {  # live_port <container-port> -> the live slot's host port
  docker port "$(slot_cid "$LIVE")" "$1/tcp" | head -1 | sed 's/.*://'
}

VERB="${1:-deploy}"
case "$VERB" in
  status)
    [[ ! -f "$LEGACY_OVERRIDE" ]] || refuse_override
    read_state
    [[ "$STATE" != error ]] || refuse_state
    echo "Active: client-$LIVE"
    echo "Loopback: web 127.0.0.1:$(live_port 80), break-glass 127.0.0.1:$(live_port 8098)"
    docker compose ps client-blue client-green 2>/dev/null
    if [[ "$STATE" == detached ]]; then warn_detached; exit "$EXIT_STATE"; fi
    ;;
  port)
    # Break-glass is for when the tunnel is down, so a detached live slot
    # still answers, with the warning.
    TARGET_PORT="$(port_target "${2:-}")"
    if [[ "$TARGET_PORT" == invalid ]]; then
      echo "Usage: $0 port web|break-glass" >&2; exit 2
    fi
    [[ ! -f "$LEGACY_OVERRIDE" ]] || refuse_override
    read_state
    [[ "$STATE" != error ]] || refuse_state
    [[ "$STATE" == live ]] || warn_detached
    live_port "$TARGET_PORT"
    ;;
  migrate)
    if [[ ! -f "$LEGACY_OVERRIDE" ]]; then echo "No $LEGACY_OVERRIDE: nothing to migrate."; exit 0; fi
    migrate
    ;;
  deploy)
    migrate
    read_state
    [[ "$STATE" != error ]] || refuse_state
    [[ "$STATE" == live ]] || warn_detached
    ACTIVE="$LIVE"; STANDBY="$(other_slot "$ACTIVE")"
    echo "Deploying: client-$ACTIVE -> client-$STANDBY"
    flip "$ACTIVE" "$STANDBY" 1
    echo "Done. Active: client-$STANDBY"
    # Validate the now-live cross-service journey (#5921). The per-slot health
    # check above only proves the client serves HTML; it cannot see a broken
    # /decide route or a 502 from the server — the defects that shipped silently.
    # A failure here does NOT auto-rollback (the cause may be the server or the
    # commander, which a client rollback would not fix); it warns loudly and logs
    # a fleet signal so someone looks. Opt out with SMOKE_SKIP=1. The smoke
    # reaches the client on the live slot's own web port.
    # (cwd is the deploy root — see the `cd` at the top of this script.)
    if [ "${SMOKE_SKIP:-0}" != "1" ] && [ -x "scripts/post-deploy-smoke.sh" ]; then
      echo "Running post-deploy valuation smoke check..."
      SMOKE_CLIENT_BASE="${SMOKE_CLIENT_BASE:-http://localhost:$(live_port 80)}" ./scripts/post-deploy-smoke.sh \
        || echo "WARNING: post-deploy smoke check reported a failure (see above); traffic stays on client-$STANDBY — investigate."
    fi
    ;;
  swap)
    migrate
    read_state
    [[ "$STATE" != error ]] || refuse_state
    ACTIVE="$LIVE"
    TARGET="$(resolve_swap_target "$ACTIVE" "${2:-}")"
    case "$TARGET" in
      noop)
        if [[ "$STATE" == detached ]]; then
          warn_detached
          echo "A bare swap brings the other slot up, checks it and attaches it." >&2
          exit "$EXIT_STATE"
        fi
        echo "client-$ACTIVE already active — nothing to do"
        ;;
      invalid)
        echo "Unknown slot '${2:-}' (expected blue|green)"
        exit 2
        ;;
      *)
        [[ "$STATE" == live ]] || warn_detached
        echo "Swapping: client-$ACTIVE -> client-$TARGET (no pull)"
        flip "$ACTIVE" "$TARGET" 0
        echo "Done. Active: client-$TARGET"
        ;;
    esac
    ;;
  *)
    echo "Usage: $0 [deploy|status|swap [blue|green]|port web|break-glass|migrate]"
    exit 2
    ;;
esac
