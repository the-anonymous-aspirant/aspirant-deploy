#!/usr/bin/env bash
set -euo pipefail

# explorer-api has no auth of its own (system_3 #10353, security review
# #8813 D1): the gate is client-nginx's own auth_request in front of it.
# Before #8813 ever hands it a decryption key, it must sit on a network only
# client-nginx (and itself) can reach — not `default`, which 14 other
# containers share. This test keeps that true in every committed
# docker-compose*.yml: `explorer-api`'s networks are exactly
# {explorer_api, lake}, and no service other than client-blue/client-green
# joins `explorer_api`.
#
# The Cloudflare Tunnel connector likewise (system_3 #10829-A1, security
# c69867): a remotely managed tunnel's ingress lives in the dashboard, so it
# may only ever reach the live client. `cloudflared`'s networks are exactly
# {tunnel}; only cloudflared and a client slot join `tunnel`; and the
# `client-active` alias sits on `tunnel` alone, on a client slot alone.
#
# The client slots' ports (system_3 #13082, security c82074 point 3): every
# `ports:` entry of client-blue and client-green binds 127.0.0.1 explicitly and
# maps container port 80 or 8098, and the slots' host ports are all distinct,
# because each slot owns its own for good. In a committed file (`strict`)
# neither slot declares `tunnel`: deploy-client.sh attaches the live slot at
# run time, after its health check.
#
# Usage: ./tests/compose_network_scope_unit.sh

cd "$(dirname "${BASH_SOURCE[0]}")/.."

TMPDIR_TEST="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_TEST"' EXIT

PASS=0
FAIL=0

record() {
  local ok="$1" label="$2"
  if [[ "$ok" == "yes" ]]; then
    PASS=$((PASS + 1))
    printf "  PASS  %s\n" "$label"
  else
    FAIL=$((FAIL + 1))
    printf "  FAIL  %s\n" "$label"
  fi
}

# check_file <path>: prints one line per violation and exits non-zero if any
# of the two properties above do not hold. Services outside the explorer/
# client profiles (not present at all) are simply absent from the config and
# raise no violation — the check is about what IS rendered, not forcing
# every profile on.
check_file() {  # check_file <path> [strict]
  python3 - "$1" "${2:-}" <<'EOF'
import sys
import yaml

services = (yaml.safe_load(open(sys.argv[1])) or {}).get("services") or {}
strict = sys.argv[2] == "strict"
# "client" is docker-compose.dev.yml's single dev-mode client service,
# standing in for the blue/green pair production runs.
ALLOWED_EXPLORER_API_MEMBERS = {"explorer-api", "client-blue", "client-green", "client"}

def nets(spec):
    n = (spec or {}).get("networks")
    if n is None:
        return set()
    if isinstance(n, dict):
        return set(n.keys())
    return set(n)

bad = 0
api = services.get("explorer-api")
if api is not None:
    got = nets(api)
    if got != {"explorer_api", "lake"}:
        print(f"explorer-api networks are {sorted(got)}, want exactly "
              "{'explorer_api', 'lake'}")
        bad += 1

for name, spec in services.items():
    if name in ALLOWED_EXPLORER_API_MEMBERS:
        continue
    if "explorer_api" in nets(spec):
        print(f"{name} joins explorer_api, which only "
              f"{sorted(ALLOWED_EXPLORER_API_MEMBERS)} may")
        bad += 1

# The tunnel (#10829-A1, security c69867).
ALLOWED_TUNNEL_MEMBERS = {"cloudflared", "client-blue", "client-green"}
cf = services.get("cloudflared")
if cf is not None and nets(cf) != {"tunnel"}:
    print(f"cloudflared networks are {sorted(nets(cf))}, want exactly ['tunnel']")
    bad += 1
for name, spec in services.items():
    if "tunnel" in nets(spec) and name not in ALLOWED_TUNNEL_MEMBERS:
        print(f"{name} joins tunnel, which only {sorted(ALLOWED_TUNNEL_MEMBERS)} may")
        bad += 1
    n = (spec or {}).get("networks")
    if isinstance(n, dict):
        for net, cfg in n.items():
            if "client-active" in ((cfg or {}).get("aliases") or []):
                if net != "tunnel":
                    print(f"{name} carries client-active on {net}, not tunnel")
                    bad += 1
                if name not in {"client-blue", "client-green"}:
                    print(f"{name} carries client-active, which only a client slot may")
                    bad += 1

# The slots' ports (#13082, security c82074 point 3).
def port_entry(e):
    """-> (host_ip, published, target) of a short or long `ports:` entry."""
    if isinstance(e, dict):
        return (str(e.get("host_ip") or ""), str(e.get("published") or ""), str(e.get("target") or ""))
    e = str(e).split("/")[0]
    ip = ""
    if e.startswith("["):
        ip, e = e[1:].split("]", 1)
        e = e.lstrip(":")
        parts = e.split(":")
        return (ip, parts[0] if len(parts) > 1 else "", parts[-1])
    parts = e.split(":")
    if len(parts) == 3:
        return tuple(parts)
    if len(parts) == 2:
        return ("", parts[0], parts[1])
    return ("", "", parts[0])

published = {}
for name in ("client-blue", "client-green"):
    spec = services.get(name)
    if spec is None:
        continue
    for e in (spec.get("ports") or []):
        ip, pub, target = port_entry(e)
        if ip != "127.0.0.1":
            print(f"{name} publishes {e!r} on {ip or 'every interface'}, want 127.0.0.1")
            bad += 1
        if target not in {"80", "8098"}:
            print(f"{name} publishes {e!r} to container port {target}, want 80 or 8098")
            bad += 1
        if pub and pub in published:
            print(f"{name} and {published[pub]} both publish host port {pub}")
            bad += 1
        published.setdefault(pub, name)
    if strict and "tunnel" in nets(spec):
        print(f"{name} declares tunnel; deploy-client.sh attaches the live slot at run time")
        bad += 1

sys.exit(1 if bad else 0)
EOF
}

# Negative controls: each way the boundary could be violated.
cat > "$TMPDIR_TEST/still_default.yml" <<'EOF'
services:
  explorer-api:
    networks:
      - default
      - lake
EOF
cat > "$TMPDIR_TEST/missing_lake.yml" <<'EOF'
services:
  explorer-api:
    networks:
      - explorer_api
EOF
cat > "$TMPDIR_TEST/neighbour_joins.yml" <<'EOF'
services:
  explorer-api:
    networks:
      - explorer_api
      - lake
  browser:
    networks:
      - default
      - explorer_api
EOF
# The tunnel's ways to break (#10829-A1, security c69867).
cat > "$TMPDIR_TEST/cf_on_default.yml" <<'EOF'
services:
  cloudflared:
    networks:
      - default
EOF
cat > "$TMPDIR_TEST/cf_dual_homed.yml" <<'EOF'
services:
  cloudflared:
    networks:
      - tunnel
      - default
EOF
cat > "$TMPDIR_TEST/postgres_joins_tunnel.yml" <<'EOF'
services:
  cloudflared:
    networks:
      - tunnel
  postgres:
    networks:
      - default
      - tunnel
EOF
cat > "$TMPDIR_TEST/alias_on_default.yml" <<'EOF'
services:
  client-green:
    networks:
      default:
        aliases:
          - client-active
EOF
cat > "$TMPDIR_TEST/alias_on_server.yml" <<'EOF'
services:
  server:
    networks:
      tunnel:
        aliases:
          - client-active
EOF
# The slots' ports' ways to break (#13082, security c82074 point 3).
cat > "$TMPDIR_TEST/port_bare.yml" <<'EOF'
services:
  client-green:
    ports:
      - "8096:8098"
EOF
cat > "$TMPDIR_TEST/port_all_interfaces.yml" <<'EOF'
services:
  client-green:
    ports:
      - "0.0.0.0:8997:80"
EOF
cat > "$TMPDIR_TEST/port_ipv6.yml" <<'EOF'
services:
  client-blue:
    ports:
      - "[::1]:8999:80"
EOF
cat > "$TMPDIR_TEST/port_container_side_moved.yml" <<'EOF'
services:
  client-green:
    ports:
      - "127.0.0.1:8096:8096"
EOF
cat > "$TMPDIR_TEST/port_long_form_public.yml" <<'EOF'
services:
  client-blue:
    ports:
      - target: 80
        published: "8999"
EOF
cat > "$TMPDIR_TEST/port_shared.yml" <<'EOF'
services:
  client-blue:
    ports:
      - "127.0.0.1:8999:80"
  client-green:
    ports:
      - "127.0.0.1:8999:80"
EOF
for bad in still_default missing_lake neighbour_joins cf_on_default cf_dual_homed postgres_joins_tunnel alias_on_default alias_on_server \
    port_bare port_all_interfaces port_ipv6 port_container_side_moved port_long_form_public port_shared; do
  if check_file "$TMPDIR_TEST/$bad.yml" >/dev/null; then
    record no "negative control ($bad): the check refuses it"
  else
    record yes "negative control ($bad): the check refuses it"
  fi
done

cat > "$TMPDIR_TEST/good.yml" <<'EOF'
services:
  explorer-api:
    networks:
      - explorer_api
      - lake
  client-blue:
    networks:
      - default
      - explorer_api
  client-green:
    networks:
      - default
      - explorer_api
  translator:
    networks:
      - default
  cloudflared:
    networks:
      - tunnel
EOF
# The live slot as write_override merges it: base networks plus the alias.
cat > "$TMPDIR_TEST/good_live_slot.yml" <<'EOF'
services:
  cloudflared:
    networks:
      - tunnel
  client-green:
    networks:
      default: null
      explorer_api: null
      tunnel:
        aliases:
          - client-active
EOF
if check_file "$TMPDIR_TEST/good_live_slot.yml" >/dev/null; then
  record yes "positive control: the live slot on tunnel with client-active passes"
else
  record no "positive control: the live slot on tunnel with client-active passes"
fi
if check_file "$TMPDIR_TEST/good.yml" >/dev/null; then
  record yes "positive control: the intended shape passes"
else
  record no "positive control: the intended shape passes"
fi

# A slot that declares tunnel passes the plain check (a resolved live slot is
# on it at run time) and fails the strict one, which committed files get.
cat > "$TMPDIR_TEST/slot_declares_tunnel.yml" <<'EOF'
services:
  client-blue:
    networks:
      - default
      - tunnel
EOF
if check_file "$TMPDIR_TEST/slot_declares_tunnel.yml" strict >/dev/null; then
  record no "negative control (slot_declares_tunnel): the strict check refuses it"
else
  record yes "negative control (slot_declares_tunnel): the strict check refuses it"
fi
cat > "$TMPDIR_TEST/good_slot_ports.yml" <<'EOF'
services:
  client-blue:
    networks:
      - default
      - explorer_api
    ports:
      - "127.0.0.1:8999:80"
      - "127.0.0.1:8098:8098"
  client-green:
    networks:
      - default
      - explorer_api
    ports:
      - "127.0.0.1:8997:80"
      - "127.0.0.1:8096:8098/tcp"
      - host_ip: 127.0.0.1
        target: 8098
        published: "8095"
EOF
if check_file "$TMPDIR_TEST/good_slot_ports.yml" strict >/dev/null; then
  record yes "positive control: loopback slot ports, distinct, to 80/8098, pass strict"
else
  record no "positive control: loopback slot ports, distinct, to 80/8098, pass strict"
fi

for f in docker-compose*.yml; do
  if out="$(check_file "$f" strict)"; then
    record yes "$f: network scope holds (explorer_api, tunnel)"
  else
    record no "$f: network scope holds (explorer_api, tunnel)"
    printf '%s\n' "$out" | sed 's/^/        /'
  fi
done

# The resolved configuration, as docker compose itself computes it, with the
# explorer and client profiles enabled (the only way explorer-api renders at
# all). Skipped where docker compose is absent (the static check above still
# runs) or where the repo's own .env cannot be found.
if docker compose version >/dev/null 2>&1 && [[ -f .env ]]; then
  if out="$(COMPOSE_PROFILES=explorer,client docker compose config --format json 2>"$TMPDIR_TEST/resolved.err")"; then
    printf '%s' "$out" > "$TMPDIR_TEST/resolved.json"
    if check_file "$TMPDIR_TEST/resolved.json" strict >"$TMPDIR_TEST/resolved.out" 2>&1; then
      record yes "resolved config (explorer+client profiles): network scope holds"
    else
      record no "resolved config (explorer+client profiles): network scope holds"
      sed 's/^/        /' "$TMPDIR_TEST/resolved.out"
    fi
  else
    record no "resolved config: docker compose config failed ($(head -1 "$TMPDIR_TEST/resolved.err"))"
  fi
else
  echo "  SKIP  resolved config: docker compose or .env is not available"
fi

# The tunnel as compose itself renders it (#10829-A1, #13082): the base file
# with the tunnel profile. It needs no real .env: every ${VAR} gets a dummy
# value in a scratch project directory, and the token secret points at a
# scratch file, so this runs anywhere docker compose does. Nothing is started.
# Since #13082 no file puts a slot on `tunnel`; deploy-client.sh attaches the
# live one at run time.
if docker compose version >/dev/null 2>&1; then
  PROJ="$TMPDIR_TEST/proj"; mkdir -p "$PROJ"
  grep -ohE '\$\{[A-Z0-9_]+' docker-compose.yml | sort -u | sed 's/^\${//; s/$/=dummy/' > "$PROJ/.env"
  printf 'not-a-token' > "$TMPDIR_TEST/token"
  printf 'secrets:\n  cloudflared_token:\n    file: %s\n' "$TMPDIR_TEST/token" > "$TMPDIR_TEST/secret.yml"
  if docker compose -p netscope --project-directory "$PROJ" -f "$PWD/docker-compose.yml" \
      -f "$TMPDIR_TEST/secret.yml" --profile tunnel config --format json > "$TMPDIR_TEST/merged.json" 2>"$TMPDIR_TEST/merged.err"; then
    if check_file "$TMPDIR_TEST/merged.json" strict >"$TMPDIR_TEST/merged.out" 2>&1; then
      record yes "rendered config (base + tunnel profile): tunnel scope and slot ports hold"
    else
      record no "rendered config (base + tunnel profile): tunnel scope and slot ports hold"
      sed 's/^/        /' "$TMPDIR_TEST/merged.out"
    fi
    # check_file cannot fail on what is absent, so assert presence too: each
    # slot keeps its base networks and is off `tunnel`, publishes its own two
    # loopback ports, and cloudflared is on `tunnel` alone.
    if python3 - "$TMPDIR_TEST/merged.json" <<'EOF'
import json, sys
s = json.load(open(sys.argv[1]))["services"]
def ports(name):
    return sorted((p.get("host_ip"), str(p.get("published")), int(p.get("target")))
                  for p in s[name].get("ports") or [])
ok = (set(s["client-blue"]["networks"]) == {"default", "explorer_api"}
      and set(s["client-green"]["networks"]) == {"default", "explorer_api"}
      and ports("client-blue") == [("127.0.0.1", "8098", 8098), ("127.0.0.1", "8999", 80)]
      and ports("client-green") == [("127.0.0.1", "8096", 8098), ("127.0.0.1", "8997", 80)]
      and set(s["cloudflared"]["networks"]) == {"tunnel"})
sys.exit(0 if ok else 1)
EOF
    then
      record yes "rendered config: blue 127.0.0.1:8999/8098, green 127.0.0.1:8997/8096, neither slot on tunnel, cloudflared on tunnel alone"
    else
      record no "rendered config: blue 127.0.0.1:8999/8098, green 127.0.0.1:8997/8096, neither slot on tunnel, cloudflared on tunnel alone"
    fi
  else
    record no "rendered config: docker compose config failed ($(head -1 "$TMPDIR_TEST/merged.err"))"
  fi
else
  echo "  SKIP  rendered tunnel config: docker compose is not available"
fi

echo
echo "compose_network_scope_unit: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
