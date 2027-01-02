#!/usr/bin/env bash
#
# `lake-skeleton.sh restore-test` (system_3 #14251, B2 of #12473): the newest
# backup restored into a throwaway Garage and Postgres and compared with the
# live lake, object by object.
#
# A real Garage, a real Postgres, a real restic and the real lake client
# image. The "live" lake is a source stack this suite builds, under its own
# skeleton name, on its own network, in a temporary directory: nothing reads
# or writes a served lake. Every byte in it is synthetic. The backup is the
# script's own backup_lake, and the restore test is the script's own
# restore_test. Only three seams are replaced: layer1_check (a temporary
# directory is not on dm-crypt, so the refusal has its own case),
# restore_client_image (the image is built by CI's earlier step, not by
# compose here) and a wrapper around restore_compare_run that keeps a copy of
# each credentials file it is handed, so the suite can read what left
# $ENV_FILE.
#
# The cases, with the design's numbers (c98122 on #14251) and the reviews'
# (security c98129, plan review c98132):
#   1   a faithful backup is a PASS, with writes after the backup to a DuckLake
#       table, to asset_inventory and to a plain Postgres table (F1), and an
#       object catalogued after the dump named, not failed
#   2   a listed `high` object deleted from the source after the backup: FAIL
#       (security Q2); the same object removed with its row: named, PASS (F2)
#   3   the source is unchanged by a run, with a control that writes (F3)
#   4   the scratch directory, containers and network are gone after PASS,
#       FAIL and TERM; the control removes the cleanup
#   5   a missing block, an uncatalogued object, a snapshot with no catalog
#       dump and a truncated dump each FAIL
#   6   no credential in any argv, any container's environment or the output;
#       the control passes the credentials file as --env-file. Only the
#       read-only pair leaves $ENV_FILE. The throwaway network is internal
#       and publishes nothing
#   7   every refusal exits 2 and restores nothing
#
# Usage: ./tests/lake_restore_test_unit.sh

set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
REPO="$PWD"

# The tally is a file: several cases run in subshells, whose counters would
# be lost.
TALLY="$(mktemp)"
pass() { echo PASS >>"$TALLY"; echo "[PASS] $1"; }
fail() { echo FAIL >>"$TALLY"; echo "[FAIL] $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/       /'; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "want: $2 / got: $3"; fi; }
has() { if grep -qF -- "$2" "$3"; then pass "$1"; else fail "$1" "no '$2' in:"; sed 's/^/       /' "$3"; fi; }

for tool in docker restic openssl flock; do
  command -v "$tool" >/dev/null 2>&1 || { echo "[FAIL] $tool is not installed; this suite needs it"; exit 1; }
done
LAKE_IMAGE="${LAKE_TEST_IMAGE:-aspirant-lake-duckdb:local}"
. tests/unit_python.sh
EXT_DIR="$(lake_duckdb_ext_dir)" || exit 1
docker image inspect "$LAKE_IMAGE" >/dev/null 2>&1 ||
  { echo "[FAIL] $LAKE_IMAGE is not built (docker build -f Dockerfile-LakeDuckDB -t $LAKE_IMAGE .)"; exit 1; }

T="$(mktemp -d)"
T="$(realpath "$T")"
chmod 700 "$T"
NAME="rt$(openssl rand -hex 3)"
UIDGID="$(id -u):$(id -g)"

restore_leftovers() {  # every container and network a restore run made
  docker ps -aq --filter "name=lake-restore-test-" | xargs -r docker rm -f >/dev/null 2>&1
  docker network ls -q --filter "name=lake-restore-test-" | xargs -r docker network rm >/dev/null 2>&1
  rm -rf -- "$T/root/restore-test"
}
cleanup() {
  touch "$T/stop" 2>/dev/null
  restore_leftovers
  docker rm -f "$NAME-garage" "$NAME-catalog" "$NAME-ctl" >/dev/null 2>&1 || true
  docker network rm "aspirant-${NAME}_lake" >/dev/null 2>&1 || true
  rm -rf -- "$T"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

export ASPIRANT_LAKE_SKELETON_LIB=1
export LAKE_SKELETON_NAME="$NAME"
export LAKE_SKELETON_ROOT="$T/root"
export LAKE_SKELETON_DATA_DIR="$T/data/garage-data"
export LAKE_BACKUP_DATA_REPO="$T/backups/lake"
export LAKE_BACKUP_SSD_MOUNT="$T/ssd"
export LAKE_BACKUP_PASSWORD_FILE="$T/keys/lake-backup.pass"
export XDG_RUNTIME_DIR="$T/run"
export XDG_CACHE_HOME="$T/cache"
unset LAKE_KEK_HEX LAKE_KEK_FILE RESTIC_PASSWORD RESTIC_PASSWORD_FILE RESTIC_REPOSITORY
mkdir -p "$T/root/garage/meta" "$LAKE_SKELETON_DATA_DIR" "$T/backups" "$T/ssd" "$T/run" "$T/cache" "$T/objs" "$T/src"
mkdir -m 700 "$T/keys" "$T/capture"

# shellcheck disable=SC1091
source ./scripts/lake-skeleton.sh
set +e
# The backup and restore-test functions sit past the lib-mode return, so they
# are lifted from the script itself: the code under test, not a copy.
eval "$(sed -n '/^LAKE_BACKUP_KEEP_DAILY=/,/^# Structural, not per-verb (#10492)/p' scripts/lake-skeleton.sh)"
declare -F restore_test backup_lake >/dev/null || { echo "[FAIL] could not lift backup_lake and restore_test"; exit 1; }

layer1_check() { echo "  [PASS] layer 1: stubbed by the test"; return 0; }
restore_client_image() { echo "$LAKE_IMAGE"; }
eval "orig_$(declare -f restore_compare_run)"
restore_compare_run() {
  [ -z "$2" ] || cp -p -- "$2" "$T/capture/$(basename "$2")"
  orig_restore_compare_run "$@"
}

# --- the source lake ----------------------------------------------------------
UPSTREAM_GARAGE=dxflrs/garage:v2.3.0@sha256:866bd13ed2038ba7e7190e840482bc27234c4afaf77be8cfa439ae088c1e4690
UPSTREAM_CATALOG=postgres:16-alpine@sha256:38fc304aa5b136f221507ef048367b45c83eb46f171b72bb944de128966a79d6
pinned_or_upstream() {  # as tests/lake_promoter_grants_unit.sh
  if docker image inspect "$1" >/dev/null 2>&1 || docker pull -q "$1" >/dev/null 2>&1; then
    echo "$1"
  else
    docker pull -q "$2" >/dev/null 2>&1
    echo "$2"
  fi
}
GARAGE_IMAGE="$(pinned_or_upstream "$(restore_pinned_image garage:)" "$UPSTREAM_GARAGE")"
CATALOG_IMAGE="$(pinned_or_upstream "$(restore_pinned_image lake-catalog-postgres:)" "$UPSTREAM_CATALOG")"
# The verb reads its images from the compose file. Where the pinned mirror
# cannot be pulled, the suite runs it on the upstream by digest, as the other
# real-container suites do.
restore_pinned_image() {
  case "$1" in
    garage:) echo "$GARAGE_IMAGE" ;;
    lake-catalog-postgres:) echo "$CATALOG_IMAGE" ;;
  esac
}

NET="${PROJECT}_lake"
docker network create "$NET" >/dev/null
cat >"$T/garage.toml" <<EOF
replication_factor = 1
metadata_dir = "/var/lib/garage/meta"
data_dir = "/var/lib/garage/data"
db_engine = "lmdb"
rpc_bind_addr = "[::]:3901"
rpc_public_addr = "127.0.0.1:3901"
rpc_secret = "$(openssl rand -hex 32)"
[s3_api]
api_bind_addr = "[::]:3900"
s3_region = "garage"
EOF
docker run -d --user "$UIDGID" --name "$GARAGE_CONTAINER" --network "$NET" --network-alias garage \
  -e GARAGE_CONFIG_FILE=/etc/garage/garage.toml \
  -v "$T/garage.toml:/etc/garage/garage.toml:ro" \
  -v "$ROOT/garage/meta:/var/lib/garage/meta" -v "$DATA_DIR:/var/lib/garage/data" \
  "$GARAGE_IMAGE" >/dev/null
owner_pw="$(openssl rand -hex 16)"
docker run -d --name "$CATALOG_CONTAINER" --network "$NET" \
  -e POSTGRES_USER=ducklake -e POSTGRES_DB=lake_catalog_skeleton -e POSTGRES_PASSWORD="$owner_pw" \
  "$CATALOG_IMAGE" >/dev/null
ready=0
for _ in $(seq 1 60); do
  garage_cli status >/dev/null 2>&1 &&
    docker exec "$CATALOG_CONTAINER" pg_isready -h 127.0.0.1 -U ducklake -d lake_catalog_skeleton >/dev/null 2>&1 &&
    { ready=1; break; }
  sleep 1
done
[ "$ready" = 1 ] || { echo "[FAIL] the source Garage and Postgres did not start"; exit 1; }

: >"$ENV_FILE"
chmod 600 "$ENV_FILE"
bootstrap_garage >"$T/bootstrap.log" 2>&1 && bootstrap_catalog_role >>"$T/bootstrap.log" 2>&1 ||
  { echo "[FAIL] the source bootstrap failed"; cat "$T/bootstrap.log"; exit 1; }
RO_SECRET="$(env_get "$ENV_FILE" EXPLORER_S3_SECRET_KEY)"
RO_KEY="$(env_get "$ENV_FILE" EXPLORER_S3_ACCESS_KEY)"
RW_SECRET="$(env_get "$ENV_FILE" LAKE_S3_SECRET_KEY)"
RO_PW="$(env_get "$ENV_FILE" LAKE_CATALOG_RO_PASSWORD)"
[ -n "$RO_SECRET" ] && [ -n "$RW_SECRET" ] && [ -n "$RO_PW" ] ||
  { echo "[FAIL] the bootstrap wrote no read-only or read-write credentials"; exit 1; }

( umask 077
  printf 'LAKE_S3_ENDPOINT=garage:3900\nLAKE_S3_REGION=garage\n'
  restore_bucket_env
  printf 'AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\n' \
    "$(env_get "$ENV_FILE" LAKE_S3_ACCESS_KEY)" "$RW_SECRET"
  printf 'LAKE_CATALOG_DSN=postgresql://ducklake:%s@%s:5432/lake_catalog_skeleton\n' "$owner_pw" "$CATALOG_CONTAINER"
) >"$T/owner.env"
lake() {  # the owner's writes to the source lake: this suite's, not the verb's
  docker run --rm --network "$NET" --env-file "$T/owner.env" \
    -e PYTHONPATH=/work:/work/kek:/work/lake \
    -v "$REPO/scripts:/work:ro" -v "$T/src:/source:ro" -v "$T/objs:/objs" \
    -v "$EXT_DIR:/root/.duckdb/extensions:ro" \
    --entrypoint python "$LAKE_IMAGE" "$@"
}
cat >"$T/src/seed.py" <<'EOF'
"""The source lake's owner. Every byte is synthetic."""
import datetime, hashlib, json, os, sys
import boto3, catalog, lake_ingest, layout

env = os.environ
b = layout.buckets_from_env(env)
s3 = boto3.client("s3", endpoint_url=f"http://{env['LAKE_S3_ENDPOINT']}",
                  aws_access_key_id=env["AWS_ACCESS_KEY_ID"],
                  aws_secret_access_key=env["AWS_SECRET_ACCESS_KEY"], region_name="garage")
KEYS = "/objs/keys.json"


def con():
    return lake_ingest._connect_lake(b["staging"], env["LAKE_S3_ENDPOINT"], "garage",
                                     env["LAKE_CATALOG_DSN"])


def keys():
    return json.load(open(KEYS)) if os.path.exists(KEYS) else {}


def put(name, size=None, high=False):
    path = f"/objs/{name}"
    if size is not None:
        with open(path, "wb") as f:
            f.write(os.urandom(size))
    data = open(path, "rb").read()
    # A high object's row carries the plaintext digest; its stored bytes are
    # ciphertext, so they do not hash to it.
    digest = (hashlib.sha256(b"SYNTHETIC plaintext of " + name.encode()).hexdigest()
              if high else hashlib.sha256(data).hexdigest())
    s3.put_object(Bucket=b["raw"], Key=digest, Body=data)
    k = keys()
    k[name] = {"key": digest, "high": high}
    json.dump(k, open(KEYS, "w"))
    return digest


def row(c, name):
    k = keys()[name]
    high = k["high"]
    vals = {"sha256": k["key"], "object_key": k["key"], "source_path": f"SYNTHETIC/{name}",
            "mime": "application/octet-stream", "size_bytes": 1, "kind": "file",
            "sensitivity": "high" if high else "normal",
            "wrapped_dek": "SYNTHETIC-wrapped" if high else None,
            "ingested_at": datetime.datetime(2026, 12, 27), "ingest_run_id": "rt",
            "dataset_id": "rt", "sensitivity_source": "test", "retention_class": "keep",
            "jurisdiction": "none", "kek_version": 1 if high else None}
    c.execute(f"INSERT INTO lake.main.asset_inventory VALUES "
              f"({', '.join('?' * len(catalog.ASSET_INVENTORY_FIELDS))})",
              [vals[f] for f in catalog.ASSET_INVENTORY_FIELDS])


cmd = sys.argv[1]
if cmd == "seed":
    c = con()
    c.execute(f"CREATE TABLE IF NOT EXISTS lake.main.asset_inventory ({catalog.ASSET_INVENTORY_COLUMNS})")
    c.execute("CREATE TABLE lake.curated.notes (x INTEGER)")
    c.execute("INSERT INTO lake.curated.notes VALUES (1), (2), (3)")
    put("n1", 200_000)
    put("n2", 2_600_000)  # three Garage blocks
    put("h1", 300_000, high=True)
    put("h2", 300_000, high=True)
    for n in ("n1", "n2", "h1", "h2"):
        row(c, n)
    put("x", 100_000)  # its row comes after the backup: catalogued after the dump
elif cmd == "after":
    c = con()
    row(c, "x")
    c.execute("INSERT INTO lake.curated.notes VALUES (4)")
elif cmd == "new":
    print(put(sys.argv[2], int(sys.argv[3])))
elif cmd == "del":
    s3.delete_object(Bucket=b["raw"], Key=keys()[sys.argv[2]]["key"])
elif cmd == "delrow":
    con().execute("DELETE FROM lake.main.asset_inventory WHERE object_key = ?",
                  [keys()[sys.argv[2]]["key"]])
elif cmd == "state":
    c = con()
    out = {"snapshot": c.execute("SELECT max(snapshot_id) FROM ducklake_snapshots('lake')").fetchone()[0],
           "assets": c.execute("SELECT count(*) FROM lake.main.asset_inventory").fetchone()[0],
           "objects": sorted([bk, o["Key"], o["ETag"], o["Size"]]
                             for bk in b.values()
                             for page in s3.get_paginator("list_objects_v2").paginate(Bucket=bk)
                             for o in page.get("Contents", []))}
    print(json.dumps(out, sort_keys=True))
EOF
lake /work/lake/layout.py ensure-schemas >"$T/seed.log" 2>&1 && lake /source/seed.py seed >>"$T/seed.log" 2>&1 ||
  { echo "[FAIL] seeding the source lake failed"; tail -n 20 "$T/seed.log"; exit 1; }
key_of() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]]["key"])' "$T/objs/keys.json" "$1"; }
# A plain Postgres table explorer_ro reads, as staged_uploads is: DuckLake
# cannot read it at S, so check (2) must not count it (F1).
catalog_psql -q -c "CREATE TABLE public.restore_probe (x int); GRANT SELECT ON public.restore_probe TO $CATALOG_RO_ROLE;" >/dev/null

state() {  # the source as an outside reader sees it, for case 3
  lake /source/seed.py state 2>/dev/null
  garage_cli key list 2>/dev/null | grep -oE 'GK[0-9a-f]+' | sort
  sha256sum <"$ENV_FILE"
}

rt() {  # rt <log> [target]: the verb under test, in a subshell, as the case dispatch runs it
  local log="$1" rc
  shift
  ( restore_test "$@" ) >"$log" 2>&1
  rc=$?
  echo "$rc"
}
gone_after() {  # gone_after <label>: nothing of a run is left (case 4)
  local left
  left="$(docker ps -aq --filter "name=lake-restore-test-" | wc -l)/$(docker network ls -q --filter "name=lake-restore-test-" | wc -l)/$([ -e "$ROOT/restore-test" ] && echo scratch || echo none)"
  check "4: after $1, no container, network or scratch directory is left" "0/0/none" "$left"
}
rr() { RESTIC_PASSWORD_FILE="$LAKE_BACKUP_PASSWORD_FILE" restic -r "$LAKE_BACKUP_DATA_REPO" "$@"; }
backup() { ( backup_lake ) >"$T/backup.log" 2>&1 || { fail "backup_lake failed" "$(tail -n 5 "$T/backup.log")"; return 1; }; }

# The patterns are the secrets themselves, read from a file, so no grep argv
# ever carries one (a grep in a pipeline with ps would otherwise find itself).
# The source catalog's own owner password is not among them: it is this
# suite's, in the source container's environment by design, and no run is
# handed it.
( umask 077; printf '%s\n' "$RO_SECRET" "$RO_PW" "$RW_SECRET" >"$T/secrets.pat" )
sampler() {  # records only where a secret was seen, never the value
  local c n nets
  while [ ! -e "$T/stop.sampler" ]; do
    ps -eo args | grep -qFf "$T/secrets.pat" && echo "argv" >>"$T/hits.log"
    # Only this suite's containers: the restore run's, and whatever is on the
    # source network or a restore network. Never another container on the host.
    nets="$NET $(docker network ls --format '{{.Name}}' --filter "name=lake-restore-test-")"
    for c in $(docker ps -q --filter "name=lake-restore-test-"; for n in $nets; do docker ps -q --filter "network=$n"; done | sort -u); do
      docker inspect -f '{{json .Config.Env}}' "$c" 2>/dev/null | grep -qFf "$T/secrets.pat" &&
        echo "env $(docker inspect -f '{{.Name}}' "$c")" >>"$T/hits.log"
      [ "$(docker inspect -f '{{.Name}}' "$c" 2>/dev/null)" = "/$NAME-ctl" ] ||
        docker inspect -f '{{.Name}} {{json .HostConfig.PortBindings}} {{.HostConfig.PublishAllPorts}}' "$c" \
          >>"$T/ports.log" 2>/dev/null
    done
    for c in $(docker network ls -q --filter "name=lake-restore-test-"); do
      docker network inspect -f '{{.Name}} internal={{.Internal}}' "$c" >>"$T/nets.log" 2>/dev/null
    done
    sleep 0.2
  done
}

echo "--- 7 (design): the verdict engine's self-test"
docker run --rm --network none --user "$UIDGID" -v "$REPO/scripts:/work:ro" \
  --entrypoint python "$LAKE_IMAGE" /work/lake_restore_compare.py --self-test >"$T/selftest.log" 2>&1
check "lake_restore_compare.py --self-test passes, every plant turning the verdict" 0 "$?"
grep -q '^\[FAIL\]' "$T/selftest.log" && sed 's/^/       /' "$T/selftest.log"

echo "--- 6 (c98200): a failed live attach prints no credential"
# A live run whose catalog host does not resolve, with a planted explorer_ro
# password and S3 secret. DuckDB's attach error carries the whole DSN, so
# both the live.json the run writes and the verdict output must lack them.
# The control is the same run with _redact as the identity: the assertion
# must catch it, or it proves nothing.
mkdir -p "$T/leak"
leak_pw="Pl4nted-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
( umask 077
  printf '%s\n' "AWS_ACCESS_KEY_ID=GKplanted" "AWS_SECRET_ACCESS_KEY=s3-$leak_pw" \
    "LAKE_S3_ENDPOINT=garage:3900" "LAKE_S3_REGION=garage" \
    "LAKE_S3_LANDING_BUCKET=lake-landing" "LAKE_S3_RAW_BUCKET=lake-raw" \
    "LAKE_S3_STAGING_LAYER_BUCKET=lake-staging" "LAKE_S3_INTERMEDIATE_BUCKET=lake-intermediate" \
    "LAKE_S3_CURATED_BUCKET=lake-curated" \
    "LAKE_CATALOG_DSN=postgresql://explorer_ro:$leak_pw@no-such-catalog.invalid:5432/lake_catalog" \
    >"$T/leak/creds" )
printf '%s' '{"snapshot": 1, "snapshot_time": "t", "tables": {}, "rows": [], "raw_keys": []}' >"$T/leak/restored.json"
leak_run() {  # $1: label, $2: python to run the module with
  docker run --rm --network none --user "$UIDGID" -e HOME=/tmp -e PYTHONPATH=/work:/work/kek:/work/lake \
    -v "$REPO/scripts:/work:ro" -v "$T/leak:/out" -v "$T/leak/creds:/secrets/creds:ro" \
    -v "$EXT_DIR:/tmp/.duckdb/extensions:ro" --entrypoint python "$LAKE_IMAGE" -c "$2" \
    live --restored /out/restored.json --out "/out/$1.json" >"$T/leak/$1.log" 2>&1
  docker run --rm --network none --user "$UIDGID" -v "$REPO/scripts:/work:ro" -v "$T/leak:/out" \
    --entrypoint python "$LAKE_IMAGE" /work/lake_restore_compare.py compare \
    --restored /out/restored.json --live "/out/$1.json" >>"$T/leak/$1.log" 2>&1
}
leak_main='import sys; sys.argv[0] = "lake_restore_compare.py"; sys.path.insert(0, "/work"); import lake_restore_compare as m'
leak_run redacted "$leak_main; sys.exit(m.main(sys.argv[1:]))"
leak_run identity "$leak_main; m._redact = lambda text, conf: text; sys.exit(m.main(sys.argv[1:]))"
check "6: the failed attach reached the verdict as a live-read FAIL" 1 \
  "$(grep -c '^restore-test: FAIL' "$T/leak/redacted.log")"
check "6: the failed attach's error names the attach, redacted" 1 \
  "$(grep -q 'Failed to attach DuckLake.*<redacted>' "$T/leak/redacted.json" && echo 1)"
check "6: no planted credential in live.json or the verdict output" 1 \
  "$(cat "$T/leak/redacted.json" "$T/leak/redacted.log" | grep -qF "$leak_pw"; echo $?)"
check "6 (control): with _redact as the identity, the same run does print it" 0 \
  "$(cat "$T/leak/identity.json" "$T/leak/identity.log" | grep -qF "$leak_pw"; echo $?)"

echo "--- backup #1, then writes the backup does not hold"
backup && pass "backup_lake takes the first snapshot"
lake /source/seed.py after >>"$T/seed.log" 2>&1 || fail "the writes after the backup failed"
catalog_psql -q -c "INSERT INTO public.restore_probe VALUES (1)" >/dev/null

echo "--- 1, 3, 6: a faithful backup"
before="$(state)"
: >"$T/hits.log"; : >"$T/ports.log"; : >"$T/nets.log"; rm -f "$T/stop.sampler"
sampler &
sampler_pid=$!
check "1: restore-test exits 0" 0 "$(rt "$T/r1.log")"
touch "$T/stop.sampler"; wait "$sampler_pid"
has "1: one PASS verdict line" "restore-test: PASS - snapshot " "$T/r1.log"
has "1: the four rows at S hashed, two of them high" "4 object(s) hashed (2 normal, 2 high)" "$T/r1.log"
has "1: every DuckLake table counted at S, not at head" "2 table(s) have the same row counts" "$T/r1.log"
has "1: x, written before the dump and catalogued after it, is named, not failed" \
  "catalogued after the dump: $(key_of x)" "$T/r1.log"
check "1: exactly one verdict line" 1 "$(grep -c '^restore-test: \(PASS\|FAIL\|REFUSED\)' "$T/r1.log")"
check "3: the source is unchanged by the run (objects, ETags, catalog, keys, env file)" "$before" "$(state)"
gone_after "a PASS"
check "6: no secret in any argv or container environment during the run" "" "$(sort -u "$T/hits.log")"
check "6: no secret in the run's output" 1 "$(grep -qFf "$T/secrets.pat" "$T/r1.log"; echo $?)"
check "6: the backup password is in no output either" 1 "$(grep -qFf "$LAKE_BACKUP_PASSWORD_FILE" "$T/r1.log"; echo $?)"
check "6: the throwaway network was seen, and was internal" "internal=true" \
  "$(sed 's/^[^ ]* //' "$T/nets.log" | sort -u | tr '\n' ' ' | sed 's/ $//')"
check "6: no restore container published a port" "" \
  "$(grep -E 'lake-restore-test-' "$T/ports.log" | grep -vE ' (null|\{\}|map\[\]) false$' | sort -u)"
check "6: the live run's credentials file was made closed (0600)" 600 "$(stat -c %a "$T/capture/live.creds" 2>/dev/null)"
check "6: the restored run's credentials file was made closed (0600)" 600 "$(stat -c %a "$T/capture/restored.creds" 2>/dev/null)"
check "6: the live run got the explorer's read-only key, not the runner's" "$RO_KEY" \
  "$(sed -n 's/^AWS_ACCESS_KEY_ID=//p' "$T/capture/live.creds")"
check "6: the runner's read-write secret left \$ENV_FILE for no run" 1 \
  "$(cat "$T/capture/"*.creds | grep -qF -- "$RW_SECRET"; echo $?)"
check "6: the live run's catalog DSN is explorer_ro's" "postgresql://$CATALOG_RO_ROLE:" \
  "$(sed -n 's/^LAKE_CATALOG_DSN=\(postgresql:\/\/[^:]*:\).*/\1/p' "$T/capture/live.creds")"
check "6: the restored run used a key made for it, none of the live ones" 1 \
  "$(grep -E '^AWS_' "$T/capture/restored.creds" | grep -qFf <(env_get "$ENV_FILE" LAKE_S3_ACCESS_KEY; echo "$RO_KEY"; cat "$T/secrets.pat"); echo $?)"

echo "--- 6, control: the same credentials file as --env-file is caught"
docker run -d --name "$NAME-ctl" --network "$NET" --env-file "$T/capture/live.creds" --entrypoint sleep "$LAKE_IMAGE" 30 >/dev/null
: >"$T/hits.log"; rm -f "$T/stop.sampler"
( sleep 2; touch "$T/stop.sampler" ) &
sampler
docker rm -f "$NAME-ctl" >/dev/null 2>&1
has "6, control: --env-file puts the secret in Config.Env, and the sampler sees it" "env /$NAME-ctl" "$T/hits.log"

echo "--- 3, control: a write between the two reads shows"
before="$(state)"
lake /source/seed.py new f3probe 1000 >/dev/null 2>&1
after="$(state)"
if [ "$before" != "$after" ]; then pass "3, control: one object written shows as a change"; else fail "3, control: a write did not show"; fi
lake /source/seed.py del f3probe >/dev/null 2>&1

echo "--- 2: a high object gone from the live lake (security Q2; F2)"
lake /source/seed.py del h1 >/dev/null 2>&1
check "2: a listed high object deleted from the source: exit 1" 1 "$(rt "$T/r2.log")"
has "2: it is named, with why" "$(key_of h1): high, gone from the live lake while the live catalog still lists it" "$T/r2.log"
has "2: one FAIL verdict line" "restore-test: FAIL - snapshot " "$T/r2.log"
gone_after "a FAIL"
lake /source/seed.py delrow h1 >/dev/null 2>&1
check "2: the same object removed with its row: exit 0" 0 "$(rt "$T/r3.log")"
has "2: it is counted and named by key" "1 high object(s) removed from the live lake and its catalog since S, not compared: $(key_of h1)" "$T/r3.log"

echo "--- 5: a missing block"
# Garage names a block by the first 32 bytes of its BLAKE2b-512 digest, and
# n1 is one block. The file may be zstd-compressed (.zst), so it is found by
# name, not by content.
n1_hash="$(python3 -c 'import hashlib,sys; print(hashlib.blake2b(open(sys.argv[1],"rb").read()).digest()[:32].hex())' "$T/objs/n1")"
n1_block="$(find "$DATA_DIR" -type f -name "$n1_hash*" | head -n 1)"
if [ -z "$n1_block" ]; then
  fail "5: could not find n1's block in the source data directory"
else
  mv -- "$n1_block" "$T/n1.block"
  backup
  check "5: a snapshot missing one block: exit 1" 1 "$(rt "$T/r5a.log")"
  has "5: the object is named as unreadable" "$(key_of n1): could not be read from the restore" "$T/r5a.log"
  mv -- "$T/n1.block" "$n1_block"
fi

echo "--- 5: an object with no row, in the dump or at head"
lake /source/seed.py new stray 50000 >/dev/null 2>&1
backup
check "5: an uncatalogued object: exit 1" 1 "$(rt "$T/r5b.log")"
has "5: it is named" "$(key_of stray): in the restored raw bucket with no catalog row, here or in the live catalog" "$T/r5b.log"
lake /source/seed.py del stray >/dev/null 2>&1
backup

echo "--- 5: a snapshot with no catalog dump, and one with a truncated dump"
sid="$(rr backup --host "$LAKE_BACKUP_HOST" --tag "$LAKE_BACKUP_TAG" --json "$DATA_DIR" 2>/dev/null | grep -oE '"snapshot_id":"[0-9a-f]+"' | cut -d'"' -f4)"
check "5: a snapshot with no catalog dump: exit 1" 1 "$(rt "$T/r5c.log")"
has "5: it says so" "restore-test: FAIL - snapshot ${sid:0:8} holds no catalog dump" "$T/r5c.log"
rr forget "$sid" >/dev/null 2>&1
stage="$ROOT/$LAKE_BACKUP_STAGE_NAME"
mkdir -p "$stage"
backup_stage "$stage" >/dev/null 2>&1
size="$(stat -c %s "$stage/catalog.dump")"
head -c $((size / 2)) "$stage/catalog.dump" >"$stage/catalog.half" && mv -- "$stage/catalog.half" "$stage/catalog.dump"
sid="$(rr backup --host "$LAKE_BACKUP_HOST" --tag "$LAKE_BACKUP_TAG" --json "$DATA_DIR" "$stage" 2>/dev/null | grep -oE '"snapshot_id":"[0-9a-f]+"' | cut -d'"' -f4)"
rm -rf -- "$stage"
check "5: a snapshot with a truncated dump: exit 1" 1 "$(rt "$T/r5d.log")"
has "5: it says so" "the catalog dump does not restore" "$T/r5d.log"
rr forget "$sid" >/dev/null 2>&1
gone_after "the FAILs"

echo "--- 4: TERM mid-run, and the control with the cleanup removed"
term_run() {  # term_run <log> [no-cleanup]
  local pid i
  if [ -n "${2:-}" ]; then
    ( restore_cleanup() { :; }; restore_test ) >"$1" 2>&1 &
  else
    ( restore_test ) >"$1" 2>&1 &
  fi
  pid=$!
  for i in $(seq 1 120); do
    docker ps --format '{{.Names}}' | grep -q '^lake-restore-test-.*-pg$' && break
    sleep 0.5
  done
  kill -TERM "$pid" 2>/dev/null
  wait "$pid"
  echo $?
}
check "4: a TERM ends the run with 130" 130 "$(term_run "$T/r4.log")"
gone_after "a TERM"
term_run "$T/r4c.log" no-cleanup >/dev/null
left="$(docker ps -aq --filter "name=lake-restore-test-" | wc -l)"
if [ "$left" -gt 0 ] && [ -e "$ROOT/restore-test" ]; then
  pass "4, control: with the cleanup removed, a TERM leaves containers and the scratch directory"
else
  fail "4, control: the leftovers check saw nothing with the cleanup removed" "containers=$left"
fi
restore_leftovers

echo "--- 7: refusals restore nothing"
refused() {  # refused <label> <expected text> <log>
  check "7: $1: exit 2" 2 "$(rt "$3" "${@:4}")"
  check "7: $1: one REFUSED verdict line, saying why" 1 \
    "$(grep '^restore-test: REFUSED - ' "$3" | grep -cF -- "$2")"
  check "7: $1: nothing restored" none "$([ -e "$ROOT/restore-test" ] && echo scratch || echo none)"
}
refused "an unknown target" "unknown target 'tape'" "$T/x1.log" tape
exec 8>"$XDG_RUNTIME_DIR/lake-backup.lock"; flock -n 8
refused "the backup lock held" "is held; a backup or restore test is still going" "$T/x2.log"
exec 8>&-
chmod 644 "$LAKE_BACKUP_PASSWORD_FILE"
refused "a password file that is not 0600" "is not mode 600" "$T/x3.log"
chmod 600 "$LAKE_BACKUP_PASSWORD_FILE"
( LAKE_BACKUP_PASSWORD_FILE="$T/keys/none"; refused "no password file" "is missing or empty" "$T/x4.log" )
( LAKE_BACKUP_DATA_REPO="$T/backups/none"; refused "no repository" "holds no restic repository" "$T/x5.log" )
( layer1_check() { return 2; }; refused "a ROOT off dm-crypt" "is not on dm-crypt" "$T/x6.log" )
( GARAGE_CONTAINER="$NAME-nope"; refused "the live lake down" "the live lake is not up" "$T/x7.log" )
( : >"$T/empty.env"; ENV_FILE="$T/empty.env"; refused "no read-only credentials" "has no read-only credential set" "$T/x8.log" )
( df() { printf 'Avail\n1\n'; }; refused "too little room" "bytes free; the snapshot restores to" "$T/x9.log" )
( findmnt() { return 1; }; refused "the SSD not mounted" "is not mounted (the ssd target)" "$T/x10.log" ssd )
check "7: a refusal ran no container" 0 "$(docker ps -aq --filter "name=lake-restore-test-" | wc -l)"

PASS="$(grep -c PASS "$TALLY")"
FAIL="$(grep -c FAIL "$TALLY")"
rm -f -- "$TALLY"
echo
echo "lake_restore_test_unit: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
