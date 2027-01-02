#!/usr/bin/env bash
set -euo pipefail

# docker-compose.lake-skeleton.yml mounts LAKE_DUCKDB_EXT_DIR (the host duckdb
# extension cache) into several services. Docker Compose's short volume
# syntax (`- src:dst:ro`) implies `create_host_path: true`, so a missing or
# mis-set LAKE_DUCKDB_EXT_DIR would make `docker compose up`/`lake-skeleton.sh`
# create that host path as root -- the same pattern system_3 #15432 fixed for
# the lake unit tests, reachable here instead (system_3 #15447, raised by
# security on c101518 while reviewing aspirant-deploy#209). The fix: every
# LAKE_DUCKDB_EXT_DIR mount uses the long syntax with
# `bind: { create_host_path: false }`, so a missing path is refused by the
# Docker daemon instead of created.
#
# Usage: ./tests/lake_skeleton_compose_ext_dir_unit.sh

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

# check_file <path>: every LAKE_DUCKDB_EXT_DIR volume entry, in any service,
# must be a bind mount with create_host_path explicitly false. A short-syntax
# entry still naming the var is refused outright, since it cannot say false.
check_file() {
  python3 - "$1" <<'EOF'
import sys
import yaml

services = (yaml.safe_load(open(sys.argv[1])) or {}).get("services") or {}
bad = 0
for name, spec in services.items():
    for v in (spec or {}).get("volumes") or []:
        if isinstance(v, str):
            if "LAKE_DUCKDB_EXT_DIR" in v:
                print(f"{name}: short-syntax volume entry mounts LAKE_DUCKDB_EXT_DIR "
                      f"(implies create_host_path: true): {v!r}")
                bad += 1
        elif isinstance(v, dict):
            if "LAKE_DUCKDB_EXT_DIR" not in str(v.get("source") or ""):
                continue
            if v.get("type") != "bind":
                print(f"{name}: LAKE_DUCKDB_EXT_DIR mount has type {v.get('type')!r}, want bind")
                bad += 1
            bind = v.get("bind") or {}
            if bind.get("create_host_path") is not False:
                print(f"{name}: LAKE_DUCKDB_EXT_DIR bind mount has "
                      f"create_host_path={bind.get('create_host_path')!r}, want false")
                bad += 1
sys.exit(1 if bad else 0)
EOF
}

# Negative controls: each way the guard could regress.
cat > "$TMPDIR_TEST/short_syntax.yml" <<'EOF'
services:
  duckdb:
    volumes:
      - ${LAKE_DUCKDB_EXT_DIR:-${HOME}/.duckdb/extensions}:/root/.duckdb/extensions:ro
EOF
cat > "$TMPDIR_TEST/create_host_path_true.yml" <<'EOF'
services:
  duckdb:
    volumes:
      - type: bind
        source: ${LAKE_DUCKDB_EXT_DIR:-${HOME}/.duckdb/extensions}
        target: /root/.duckdb/extensions
        read_only: true
        bind:
          create_host_path: true
EOF
cat > "$TMPDIR_TEST/create_host_path_missing.yml" <<'EOF'
services:
  duckdb:
    volumes:
      - type: bind
        source: ${LAKE_DUCKDB_EXT_DIR:-${HOME}/.duckdb/extensions}
        target: /root/.duckdb/extensions
        read_only: true
EOF
cat > "$TMPDIR_TEST/wrong_type.yml" <<'EOF'
services:
  duckdb:
    volumes:
      - type: volume
        source: ${LAKE_DUCKDB_EXT_DIR:-${HOME}/.duckdb/extensions}
        target: /root/.duckdb/extensions
EOF
for bad in short_syntax create_host_path_true create_host_path_missing wrong_type; do
  if check_file "$TMPDIR_TEST/$bad.yml" >/dev/null; then
    record no "negative control ($bad): the check refuses it"
  else
    record yes "negative control ($bad): the check refuses it"
  fi
done

# Positive control: the intended shape, on two different target paths (the
# gmail-holder service mounts to /holder-home, not /root).
cat > "$TMPDIR_TEST/good.yml" <<'EOF'
services:
  duckdb:
    volumes:
      - type: bind
        source: ${LAKE_DUCKDB_EXT_DIR:-${HOME}/.duckdb/extensions}
        target: /root/.duckdb/extensions
        read_only: true
        bind:
          create_host_path: false
  gmail-holder:
    volumes:
      - type: bind
        source: ${LAKE_DUCKDB_EXT_DIR:-${HOME}/.duckdb/extensions}
        target: /holder-home/.duckdb/extensions
        read_only: true
        bind:
          create_host_path: false
EOF
if check_file "$TMPDIR_TEST/good.yml" >/dev/null; then
  record yes "positive control: the intended shape passes"
else
  record no "positive control: the intended shape passes"
fi

# The committed file itself, loaded raw (no docker compose needed: this is
# pure YAML, so it runs even where docker is unavailable).
for f in docker-compose.lake-skeleton.yml; do
  if out="$(check_file "$f")"; then
    record yes "$f: every LAKE_DUCKDB_EXT_DIR mount is bind + create_host_path: false"
  else
    record no "$f: every LAKE_DUCKDB_EXT_DIR mount is bind + create_host_path: false"
    printf '%s\n' "$out" | sed 's/^/        /'
  fi
done

# The resolved configuration, as docker compose itself computes it.
# --no-interpolate prints the mount shape without substituting real values,
# so it needs no .env and touches no secret (system_3_security.md §6.6).
if docker compose version >/dev/null 2>&1; then
  if out="$(docker compose -f docker-compose.lake-skeleton.yml config --no-interpolate --format json 2>"$TMPDIR_TEST/resolved.err")"; then
    printf '%s' "$out" > "$TMPDIR_TEST/resolved.json"
    if check_file "$TMPDIR_TEST/resolved.json" >"$TMPDIR_TEST/resolved.out" 2>&1; then
      record yes "resolved config (--no-interpolate): every LAKE_DUCKDB_EXT_DIR mount is bind + create_host_path: false"
    else
      record no "resolved config (--no-interpolate): every LAKE_DUCKDB_EXT_DIR mount is bind + create_host_path: false"
      sed 's/^/        /' "$TMPDIR_TEST/resolved.out"
    fi
  else
    record no "resolved config: docker compose config failed ($(head -1 "$TMPDIR_TEST/resolved.err"))"
  fi
else
  echo "  SKIP  resolved config: docker compose is not available"
fi

# Acceptance (system_3 #15447 Done-when #2): against the cell's real Docker
# daemon, a missing LAKE_DUCKDB_EXT_DIR must be refused, not created.
# `run --no-deps` creates only the one container, so this needs no other
# service up. The duckdb service's image is built locally; if it is not
# present yet this check is skipped rather than paying for a build here.
if docker compose version >/dev/null 2>&1 && docker image inspect aspirant-lake-duckdb:local >/dev/null 2>&1; then
  MISSING_DIR="$TMPDIR_TEST/missing-ext-dir"
  # No real credential may reach the container config, even on a regression
  # where the run succeeds (security, c101710 on system_3 #15447): an empty
  # --env-file stops compose reading the checkout's .env, and `env -i` stops
  # it reading credentials exported in the caller's shell.
  : > "$TMPDIR_TEST/empty.env"
  CLEAN_ENV=(env -i PATH="$PATH" HOME="$HOME" ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"}
    LAKE_CATALOG_PASSWORD=x LAKE_S3_ACCESS_KEY=x LAKE_S3_SECRET_KEY=x)
  if out="$("${CLEAN_ENV[@]}" LAKE_DUCKDB_EXT_DIR="$MISSING_DIR" \
      docker compose --env-file "$TMPDIR_TEST/empty.env" -f docker-compose.lake-skeleton.yml -p lake-skeleton-extdir-unit run --no-deps --rm duckdb true 2>&1)"; then
    record no "acceptance: docker refuses a missing LAKE_DUCKDB_EXT_DIR (run unexpectedly succeeded)"
    printf '%s\n' "$out" | sed 's/^/        /'
  else
    if printf '%s' "$out" | grep -q "bind source path does not exist"; then
      record yes "acceptance: docker refuses a missing LAKE_DUCKDB_EXT_DIR (daemon: bind source path does not exist)"
    else
      record no "acceptance: docker refuses a missing LAKE_DUCKDB_EXT_DIR for the expected reason"
      printf '%s\n' "$out" | sed 's/^/        /'
    fi
  fi
  if [[ -e "$MISSING_DIR" ]]; then
    record no "acceptance: the missing path was NOT left missing"
  else
    record yes "acceptance: the missing path was left missing (docker did not create it)"
  fi
  "${CLEAN_ENV[@]}" \
    docker compose --env-file "$TMPDIR_TEST/empty.env" -f docker-compose.lake-skeleton.yml -p lake-skeleton-extdir-unit down --remove-orphans >/dev/null 2>&1 || true
else
  echo "  SKIP  acceptance: docker, or the locally-built aspirant-lake-duckdb:local image, is not available"
fi

echo
echo "lake_skeleton_compose_ext_dir_unit: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
