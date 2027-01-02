#!/usr/bin/env bash
#
# `lake-skeleton.sh remove-old-buckets` (system_3 #13808) against a real
# Garage v2.3.0: the verb's own Garage half, and its client half in a
# container, on a throwaway Garage this suite starts under its own skeleton
# name, on its own internal network, in a temporary directory. Nothing reads
# or writes a served lake; every byte is synthetic.
#
# tests/lake_remove_old_buckets_unit.sh stubs garage with what v2.3.0 prints.
# This suite is what shows the stubs are faithful, and answers security's
# two questions for the Garage this lake runs (c101180 on #13808):
#   - key names are not unique: a second `key create` with a name in use
#     succeeds, so the stale-key refusal must see two keys of that name, and
#     `key info NAME` fails once two share it;
#   - what `garage stats` and the data directory show before and after the
#     buckets are deleted (printed, not asserted: Garage frees blocks later,
#     by its own block GC).
#
# Replaced seams, and why: compose (the Garage is started here, not by the
# compose file; `compose run` becomes a `docker run` of the same script in
# the unit image, which pins the boto3 the lake image pins), wait_healthy,
# catalog_lock_take (no catalog: remove-old-buckets never reads it) and
# lake_writers_running (a host that runs a deploy has an explorer-api; the
# refusal has its own case in the stubbed suite).
#
# The cases:
#   1   two stale keys sharing the remover's name: refused, both named by id,
#       nothing created or granted
#   2   an old bucket holding an object no record clears: refused, nothing
#       deleted, the throwaway key gone from `garage key list`
#   3   with the record complete: both buckets gone (`bucket info` fails,
#       `bucket list` does not name them), an unfinished multipart upload
#       cleared first, no remover key left, removed.env written, and no
#       secret in the output; a second run does nothing
#
# Usage: ./tests/lake_remove_old_buckets_garage_unit.sh
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
REPO="$PWD"

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "[PASS] $1"; }
fail() { FAIL=$((FAIL + 1)); echo "[FAIL] $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/       /'; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "want: $2 / got: $3"; fi; }

for tool in docker openssl flock; do
  command -v "$tool" >/dev/null 2>&1 || { echo "[FAIL] $tool is not installed; this suite needs it"; exit 1; }
done
docker info >/dev/null 2>&1 || { echo "[FAIL] docker is not reachable; this suite needs it"; exit 1; }
. tests/unit_python.sh
CLIENT_IMAGE="$(unit_python_image)" || exit 1

T="$(mktemp -d)"
T="$(realpath "$T")"
chmod 700 "$T"
NAME="rm$(openssl rand -hex 3)"
UIDGID="$(id -u):$(id -g)"
cleanup() {
  docker rm -f "$NAME-garage" >/dev/null 2>&1 || true
  docker network rm "aspirant-${NAME}_lake" >/dev/null 2>&1 || true
  rm -rf -- "$T"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

export ASPIRANT_LAKE_SKELETON_LIB=1
export LAKE_SKELETON_NAME="$NAME"
export LAKE_SKELETON_ROOT="$T/root"
export LAKE_SKELETON_DATA_DIR="$T/data"
export XDG_RUNTIME_DIR="$T/run"
unset LAKE_KEK_HEX LAKE_KEK_FILE
mkdir -p "$T/root/garage/meta" "$T/root/move-layers" "$T/data" "$T/run" "$T/seed"

# shellcheck disable=SC1091
source ./scripts/lake-skeleton.sh
set +e
declare -F remove_old_buckets remover_keys_listed >/dev/null ||
  { echo "[FAIL] lake-skeleton.sh defines no remove_old_buckets"; exit 1; }

# --- the Garage -----------------------------------------------------------------
UPSTREAM_GARAGE=dxflrs/garage:v2.3.0@sha256:866bd13ed2038ba7e7190e840482bc27234c4afaf77be8cfa439ae088c1e4690
# The compose file's own pin (restore_pinned_image sits past the lib-mode
# return, so the same sed, not the function).
GARAGE_IMAGE="$(sed -n 's/^    image: \(.*garage:.*\)$/\1/p' "$COMPOSE_FILE" | head -n 1)"
if ! docker image inspect "$GARAGE_IMAGE" >/dev/null 2>&1 && ! docker pull -q "$GARAGE_IMAGE" >/dev/null 2>&1; then
  GARAGE_IMAGE="$UPSTREAM_GARAGE"
  docker pull -q "$GARAGE_IMAGE" >/dev/null 2>&1
fi
case "$GARAGE_IMAGE" in
  *garage:v2.3.0@*) ;;
  *) echo "[FAIL] the compose file's Garage is not v2.3.0 ($GARAGE_IMAGE); this suite's facts are for v2.3.0"; exit 1 ;;
esac
NET="${PROJECT}_lake"
docker network create --internal "$NET" >/dev/null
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
  -v "$ROOT/garage/meta:/var/lib/garage/meta" -v "$T/data:/var/lib/garage/data" \
  "$GARAGE_IMAGE" >/dev/null
ready=0
for _ in $(seq 1 60); do garage_cli status >/dev/null 2>&1 && { ready=1; break; }; sleep 1; done
[ "$ready" = 1 ] || { echo "[FAIL] the Garage did not start"; exit 1; }
: >"$ENV_FILE"
chmod 600 "$ENV_FILE"
bootstrap_garage >"$T/bootstrap.log" 2>&1 || { echo "[FAIL] the bootstrap failed"; cat "$T/bootstrap.log"; exit 1; }

# --- the seams --------------------------------------------------------------------
compose() {
  case " $* " in
    *" up "*) return 0 ;;
    *" run "*)
      # `compose --profile client run --rm -v A -v B -v C duckdb /work/lake/X.py ARGS`
      # as the same script, in the unit image, on this Garage's network.
      local vols=() rest=()
      shift 3  # --profile client run
      while [ $# -gt 0 ]; do
        case "$1" in
          --rm) shift ;;
          -v) vols+=(-v "$2"); shift 2 ;;
          duckdb) shift; rest=("$@"); break ;;
          *) echo "compose stub: unexpected '$1'" >&2; return 99 ;;
        esac
      done
      local script="${rest[0]#/work/lake/}"
      docker run --rm --network "$NET" --user "$UIDGID" -e HOME=/tmp "${vols[@]}" \
        -v "$REPO/scripts/lake:/work/lake:ro" "$CLIENT_IMAGE" \
        python "/work/lake/$script" "${rest[@]:1}"
      ;;
    *) echo "compose stub: unexpected 'compose $*'" >&2; return 99 ;;
  esac
}
wait_healthy() { return 0; }
catalog_lock_take() { return 0; }
lake_writers_running() { printf ''; }
# The verb's key create output is kept, so the suite can look for its
# secret in what the verb printed.
eval "orig_$(declare -f garage_cli)"
garage_cli() {
  local out rc=0
  out="$(orig_garage_cli "$@")" || rc=$?
  if [ "$1 ${2:-}" = "key create" ] && [ "${3:-}" = "$REMOVER_KEY_NAME" ]; then
    awk '/^Secret key:/ {print $3}' <<<"$out" >>"$T/secrets"
  fi
  [ -z "$out" ] || printf '%s\n' "$out"
  return "$rc"
}

# --- the old lake ------------------------------------------------------------------
OLD="$NAME-oldlake"
OLD_UPLOAD="$NAME-oldupload"
for b in "$OLD" "$OLD_UPLOAD"; do garage_cli bucket create "$b" >/dev/null || { echo "[FAIL] bucket create $b"; exit 1; }; done
# A seeding key, as move-layers' writers were: granted, used, then deleted, so
# only the verb's own key ever holds a grant during its run.
seed_out="$(garage_cli key create seed)"
SEED_ID="$(awk '/^Key ID:/ {print $3}' <<<"$seed_out")"
( umask 077
  { echo "AWS_ACCESS_KEY_ID=$SEED_ID"
    awk '/^Secret key:/ {print "AWS_SECRET_ACCESS_KEY=" $3}' <<<"$seed_out"
  } >"$T/seed/creds"
)
seed_out=""
for b in "$OLD" "$OLD_UPLOAD"; do garage_cli bucket allow --read --write "$b" --key "$SEED_ID" >/dev/null; done
cat >"$T/seed/seed.py" <<'EOF'
"""Writes the old lake and move-layers' record of it. Every byte is synthetic."""
import os, sys
import boto3
sys.path.insert(0, "/work/lake")
import move_layers as ml

old, old_upload, extra = sys.argv[1], sys.argv[2], sys.argv[3]
s3 = boto3.client("s3", endpoint_url="http://garage:3900", region_name="garage",
                  aws_access_key_id=os.environ["AWS_ACCESS_KEY_ID"],
                  aws_secret_access_key=os.environ["AWS_SECRET_ACCESS_KEY"])
objs = [(old_upload, "landing/DS-1/a.pdf", os.urandom(3 << 20)),
        (old, "raw/x.parquet", os.urandom(2 << 20)),
        (old, "bronze/y.parquet", os.urandom(1 << 20))]
moves = []
for b, k, body in objs:
    s3.put_object(Bucket=b, Key=k, Body=body)
    moves.append(ml.Move(kind="raw", src_bucket=b, src_key=k, dst_bucket="new", dst_key=k,
                         sha256=ml.stored_sha256(s3, b, k)))
# The object no record clears (case 2); its record line is written aside,
# for case 3 to add.
s3.put_object(Bucket=old, Key=extra, Body=b"stray")
ml.write_moves("/out/moves.tsv", moves)
ml.write_moves("/out/extra.tsv", [ml.Move(kind="raw", src_bucket=old, src_key=extra, dst_bucket="new",
                                          dst_key=extra, sha256=ml.stored_sha256(s3, old, extra))])
# An upload begun and never finished, as the cell's staging bucket holds 27.
up = s3.create_multipart_upload(Bucket=old_upload, Key="landing/DS-2/unfinished.bin")
s3.upload_part(Bucket=old_upload, Key="landing/DS-2/unfinished.bin", UploadId=up["UploadId"],
               PartNumber=1, Body=os.urandom(5 << 20))
print("seeded")
EOF
if ! docker run --rm --network "$NET" --user "$UIDGID" -e HOME=/tmp --env-file "$T/seed/creds" \
       -v "$REPO/scripts/lake:/work/lake:ro" -v "$T/seed/seed.py:/seed.py:ro" -v "$T/seed:/out" \
       "$CLIENT_IMAGE" python /seed.py "$OLD" "$OLD_UPLOAD" "_probe/stray.parquet" >"$T/seed.log" 2>&1; then
  echo "[FAIL] seeding the old lake failed"; cat "$T/seed.log"; exit 1
fi
for b in "$OLD" "$OLD_UPLOAD"; do garage_cli bucket deny --read --write --owner "$b" --key "$SEED_ID" >/dev/null; done
garage_cli key delete --yes "$SEED_ID" >/dev/null
rm -f -- "$T/seed/creds"
cp "$T/seed/moves.tsv" "$ROOT/$LAYERS_RUN_DIR/moves.tsv"
printf 'MOVE_OLD_BUCKET=%s\nMOVE_OLD_LANDING_BUCKET=%s\n' "$OLD" "$OLD_UPLOAD" >"$ROOT/$LAYERS_RUN_DIR/moved-from.env"

run_remove() { RC=0; OUT="$( remove_old_buckets 2>&1 )" || RC=$?; printf '%s\n' "$OUT" >>"$T/all-out"; }
remover_ids() { garage_cli key list 2>/dev/null | awk -v n="$REMOVER_KEY_NAME" '$1 ~ /^GK/ && $3 == n {print $1}'; }
exists() { garage_cli bucket info "$1" >/dev/null 2>&1 && echo yes || echo no; }

# --- case 1: two stale keys sharing the name ----------------------------------------
s1="$(garage_cli key create "$REMOVER_KEY_NAME" | awk '/^Key ID:/ {print $3}')"
s2="$(garage_cli key create "$REMOVER_KEY_NAME" | awk '/^Key ID:/ {print $3}')"
: >"$T/secrets"  # those two are the suite's, not the verb's
check "v2.3.0: a second key create with a name in use succeeds (names are not unique)" "2" \
  "$(remover_ids | wc -l | tr -d ' ')"
check "v2.3.0: and 'key info NAME' then fails" "1" \
  "$(garage_cli key info "$REMOVER_KEY_NAME" >/dev/null 2>&1 && echo 0 || echo 1)"
run_remove
check "two stale keys: refuses" "1" "$RC"
check "and gives the delete for each by its id" "2" \
  "$(grep -cE "garage key delete --yes ($s1|$s2)\$" <<<"$OUT")"
check "and creates no third key" "2" "$(remover_ids | wc -l | tr -d ' ')"
check "and grants nothing on the old lake bucket" "0" \
  "$(garage_cli bucket info "$OLD" | sed -n '/^==== KEYS FOR THIS BUCKET ====$/,$p' | grep -c '^R\|^W')"
garage_cli key delete --yes "$s1" >/dev/null
garage_cli key delete --yes "$s2" >/dev/null

# --- case 2: an object no record clears ---------------------------------------------
run_remove
check "an unrecorded object: refuses" "1" "$RC"
check "and names it" "1" "$(grep -c '_probe/stray.parquet' <<<"$OUT")"
check "and both old buckets still exist" "yes yes" "$(exists "$OLD") $(exists "$OLD_UPLOAD")"
check "holding every object" "4" "$(
  { garage_cli bucket info "$OLD"; garage_cli bucket info "$OLD_UPLOAD"; } |
    awk '/^Objects:/ {n += $2} END {print n}')"
check "and 'garage key list' names no remover key afterwards" "0" "$(remover_ids | wc -l | tr -d ' ')"
check "and the scratch directory is gone" "no" \
  "$([ -e "$ROOT/$LAYERS_RUN_DIR/remove-scratch" ] && echo yes || echo no)"
check "and no removed.env" "no" "$([ -f "$ROOT/$LAYERS_RUN_DIR/removed.env" ] && echo yes || echo no)"

# --- case 3: the record complete -------------------------------------------------------
tail -n +2 "$T/seed/extra.tsv" >>"$ROOT/$LAYERS_RUN_DIR/moves.tsv"
stats_before="$(garage_cli stats 2>/dev/null)"
du_before="$(du -sk "$T/data" | cut -f1)"
run_remove
check "the record complete: returns 0" "0" "$RC"
[ "$RC" = 0 ] || printf '%s\n' "$OUT" | sed 's/^/       /'
check "the old upload bucket is gone ('bucket info' fails)" "no" "$(exists "$OLD_UPLOAD")"
check "the old lake bucket is gone ('bucket info' fails)" "no" "$(exists "$OLD")"
check "and 'bucket list' names neither" "0" "$(garage_cli bucket list | grep -cwE -- "$OLD|$OLD_UPLOAD")"
check "the upload bucket went first" "1" "$(
  u="$(grep -n "removed: $OLD_UPLOAD is gone" <<<"$OUT" | cut -d: -f1)"
  l="$(grep -n "removed: $OLD is gone" <<<"$OUT" | cut -d: -f1)"
  [ -n "$u" ] && [ -n "$l" ] && [ "$u" -lt "$l" ] && echo 1)"
check "and 'bucket info' showed no key on either before the delete" "2" \
  "$(grep -c 'no key holds a grant on it' <<<"$OUT")"
check "'garage key list' names no remover key" "0" "$(remover_ids | wc -l | tr -d ' ')"
check "the standing keys are all still there" "0" "$(
  for k in "$KEY_NAME" "$RO_KEY_NAME" "$STAGING_KEY_NAME" "$LISTER_KEY_NAME"; do
    garage_cli key list | awk -v n="$k" '$3 == n' | grep -q . || echo "$k"
  done | wc -l | tr -d ' ')"
check "removed.env names both" "2" \
  "$(grep -cE "^REMOVED_OLD_(LANDING_)?BUCKET=($OLD|$OLD_UPLOAD)\$" "$ROOT/$LAYERS_RUN_DIR/removed.env" 2>/dev/null)"
check "the verb made its key (so the secret check below is not vacuous)" "1" \
  "$([ "$(grep -c . "$T/secrets")" -ge 1 ] && echo 1)"
leaked=0
while read -r sec; do [ -z "$sec" ] || ! grep -qF -- "$sec" "$T/all-out" || leaked=$((leaked + 1)); done <"$T/secrets"
check "no secret of the verb's key in any output" "0" "$leaked"
run_remove
check "a second run: returns 0" "0" "$RC"
check "and says it was already removed" "1" "$(grep -c '^already removed' <<<"$OUT")"

# --- what "gone" covers, on v2.3.0 (printed, not asserted) -------------------------------
echo
echo "Garage v2.3.0 after the delete (security c101180 condition 5; Garage frees"
echo "blocks by its own GC, later, so a block still counted here is expected):"
echo "  data directory: ${du_before} KiB before, $(du -sk "$T/data" | cut -f1) KiB just after"
echo "  garage stats, before:"
grep -iE 'table|block|object|bucket' <<<"$stats_before" | sed 's/^/    /'
echo "  garage stats, just after:"
garage_cli stats 2>/dev/null | grep -iE 'table|block|object|bucket' | sed 's/^/    /'

echo
echo "remove-old-buckets on Garage v2.3.0: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
