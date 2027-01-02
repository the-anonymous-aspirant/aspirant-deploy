#!/usr/bin/env bash
#
# Drive the phase-0 lake skeleton (DATA_LAKE_DESIGN.md §11.1).
#
#   lake-skeleton.sh up        bring the stack up and bootstrap bucket + key
#   lake-skeleton.sh seed      generate the obviously-synthetic fixture set
#   lake-skeleton.sh ingest M  load REAL records from source manifest M (#4271)
#   lake-skeleton.sh promote   promote verified uploads from landing into raw (#9546-A2)
#   lake-skeleton.sh promote --normal-only
#                              the same for uploads that need no key, loading
#                              none (system_3 #12233; run every 5 minutes by cron)
#   lake-skeleton.sh list-staged
#                              mirror what waits in landing into the catalog
#                              (system_3 #11615; run every 5 minutes by cron)
#   lake-skeleton.sh verify    run the acceptance checks (bucket + catalog), then
#                              the Gmail key holder's network check (#14171)
#   lake-skeleton.sh verify-at-rest
#                              prove data on disk is envelope-encrypted (#4273)
#   lake-skeleton.sh explorer-env [check|sync]
#                              compare (or copy) the explorer's credentials
#                              into the deploy .env (system_3 #9074)
#   lake-skeleton.sh rotate-explorer-ro
#                              give explorer_ro a new password (#11381)
#   lake-skeleton.sh rotate-explorer-drive
#                              give explorer_drive a new password (#14178)
#   lake-skeleton.sh explorer-decrypt-up
#                              recreate explorer-api with decrypt-on-read and
#                              type its key at the terminal (#10777, #12965)
#   lake-key-load              after a restart, type the KEK once and hand it
#                              to every holder awaiting it (#14103)
#   LAKE_KEK_FINGERPRINT=<fp> lake-skeleton.sh gmail-holder-up
#                              build and start the Gmail key holder, which then
#                              awaits the key (system_3 #14171, #15332)
#   lake-skeleton.sh status    show containers, published ports, and disk use
#   lake-skeleton.sh down      stop the stack, keep the scratch data
#   lake-skeleton.sh destroy   stop the stack and delete every byte it owns,
#                              unless it may hold real data (system_3 #12471)
#   lake-skeleton.sh move      move the lake from /scratch to its split
#                              placement, by hand in a stop window (#12472)
#   lake-skeleton.sh move-layers
#                              move the lake into one bucket per layer, by
#                              hand in a stop window (#12991-A2)
#   lake-skeleton.sh restore-rows DATASET VERSION
#                              put a dataset's catalog rows and raw files back
#                              from catalog snapshot VERSION, after move-layers
#                              (system_3 #12526)
#   lake-skeleton.sh remove-old-buckets
#                              delete the old lake and upload buckets, once
#                              move-layers has moved a lake and every waiting
#                              upload is accounted for; by hand, after the
#                              operator approves (system_3 #13808)
#   lake-skeleton.sh backup    one restic snapshot of the catalog, Garage's
#                              metadata and its blocks, in every backup
#                              target (system_3 #14250; nightly by cron)
#   lake-skeleton.sh restore-test [data|ssd]
#                              restore the newest backup into a throwaway
#                              Garage and Postgres and compare it with the
#                              live lake; one verdict line (system_3 #14251)
#
# `destroy` was the point, not an afterthought: under §11.0 this stack ran
# before encryption existed, so its safety rested on being genuinely
# disposable. It is no longer disposable: since 2026-10-30 it holds the
# operator's real records, the only copy on one unmirrored disk (#11565). So
# `destroy` now clears only a skeleton that is empty or provably fixture-only,
# and anything else only on an explicit, path-naming confirmation. See
# destroy_check below.
#
# Where it lives (system_3 #12472, from the operator's split on #11565
# c74958): Garage's blocks in $LAKE_SKELETON_DATA_DIR, default
# /data/lake-skeleton/garage-data, on the mirrored data volume; everything else
# under $LAKE_SKELETON_ROOT, default /lake/lake-skeleton. ROOT is never on
# /data. A ROOT given without a DATA_DIR keeps the one-tree layout, its blocks
# in $ROOT/garage/data, as the tests and any second skeleton do. See "The
# lake's placement" below.

set -euo pipefail

# Until the move, the lake is here (system_3 #11565). Read only by the "not
# moved yet" refusal and as `move`'s default source.
OLD_ROOT="/scratch/lake-skeleton"
if [ -n "${LAKE_SKELETON_ROOT:-}" ]; then
  ROOT="$LAKE_SKELETON_ROOT"
  ROOT_IS_DEFAULT=0
  DATA_DIR="${LAKE_SKELETON_DATA_DIR:-$ROOT/garage/data}"
else
  ROOT="/lake/lake-skeleton"
  ROOT_IS_DEFAULT=1
  DATA_DIR="${LAKE_SKELETON_DATA_DIR:-/data/lake-skeleton/garage-data}"
fi
# The skeleton's name (system_3 #14078, design c89572 on #13793). One variable,
# LAKE_SKELETON_NAME, names a second copy so a verify can run one beside the
# live lake on one Docker daemon: the compose project, every container, the
# catalog DSN hosts and the promotion lock all follow it. Unset or empty, every
# name is the live one, as before. A copy is checked by name_check, at the top
# of the dispatch, before the lock and the KEK.
SKELETON_NAME_DEFAULT="lake-skeleton"
SKELETON_NAME="${LAKE_SKELETON_NAME:-$SKELETON_NAME_DEFAULT}"
if [ "$SKELETON_NAME" = "$SKELETON_NAME_DEFAULT" ]; then
  NAME_IS_DEFAULT=1
  PROMOTE_LOCK_NAME="lake-promote.lock"
else
  NAME_IS_DEFAULT=0
  PROMOTE_LOCK_NAME="lake-promote-$SKELETON_NAME.lock"
fi
PROJECT="aspirant-$SKELETON_NAME"
# The Gmail key holder's image, as compose tags it: a copy's is
# `copy-<name>`, so a copy's build never re-tags the live holder's image.
if [ "$NAME_IS_DEFAULT" = 1 ]; then
  GMAIL_HOLDER_IMAGE="aspirant-gmail-holder:local"
else
  GMAIL_HOLDER_IMAGE="aspirant-gmail-holder:copy-$SKELETON_NAME"
fi
GARAGE_CONTAINER="$SKELETON_NAME-garage"
CATALOG_CONTAINER="$SKELETON_NAME-catalog"
# The live deploy's paths, which a copy may neither use nor contain.
LIVE_ROOT="/lake/lake-skeleton"
LIVE_DATA_DIR="/data/lake-skeleton/garage-data"
# One bucket per layer (system_3 #12991; scripts/lake/layout.py says why).
# Garage grants per key per bucket with no prefix ACL, so a bucket is the only
# fence a key respects: the explorer's write key reaches landing and nothing
# else. The env names are new on purpose. The old LAKE_S3_STAGING_BUCKET meant
# the upload area, and an old name with a new meaning would let a stack that
# was never moved read the wrong bucket without an error (layout_check).
LANDING_BUCKET="${LAKE_S3_LANDING_BUCKET:-lake-landing}"
RAW_BUCKET="${LAKE_S3_RAW_BUCKET:-lake-raw}"
STAGING_LAYER_BUCKET="${LAKE_S3_STAGING_LAYER_BUCKET:-lake-staging}"
INTERMEDIATE_BUCKET="${LAKE_S3_INTERMEDIATE_BUCKET:-lake-intermediate}"
CURATED_BUCKET="${LAKE_S3_CURATED_BUCKET:-lake-curated}"
# The four buckets that hold the lake itself: what the runner writes and the
# explorer's read-only key reads. Landing is apart: uploads, not the lake.
LAYER_BUCKETS=("$RAW_BUCKET" "$STAGING_LAYER_BUCKET" "$INTERMEDIATE_BUCKET" "$CURATED_BUCKET")
KEY_NAME="lake-skeleton-rw"

# The explorer's read-only credentials (#2409-D4, system_3 #2542).
#
# These exist because the mediated lake bridge is only bounded if the
# CREDENTIALS are bounded. The operator authorised a mediated *read* path; a
# read-write key would make it a mediated read-write path with nothing marking
# the difference.
#
# They are issued HERE, by the bootstrap, and not by hand. Both credentials
# previously existed only as manual artifacts on one host: correct on that
# machine, absent from the repo, and silently gone after the destroy-and-
# recreate that LAKE_SKELETON.md makes an acceptance criterion. A bound that
# does not survive a rebuild is not a bound, and one that lives in a single
# host's memory cannot be reviewed.
RO_KEY_NAME="lake-skeleton-explorer-ro"
CATALOG_RO_ROLE="explorer_ro"

# The landing bucket and the explorer's WRITE-ONLY key on it (system_3
# #4121-B, #9601; the bucket was called "staging" before #12991).
#
# Uploads need a key that can write, and Garage grants per key per BUCKET with
# no prefix ACL: a write key on raw could overwrite any sealed blob. So the
# fence is a separate bucket. The explorer can write only there, and the ingest
# runner stays the only writer to the layer buckets (#4121 c55765 F2, operator
# c57337).
#
# Write-only, not read-write: sensitivity=high uploads wait in landing,
# unwrapped, until the operator-attended promotion run (#4121-E). A key that
# cannot read landing cannot hand them back out of a compromised explorer-api.
# Measured on Garage v2.3.0 (2026-11-02): such a key can create, upload,
# complete and abort a multipart upload, and is denied ListParts, so resume
# keeps its own part ledger (#9547 c59028).
# The key's name still says "staging": a stored name from before #12991, kept
# so that moving a running lake re-issues no key.
STAGING_KEY_NAME="lake-skeleton-explorer-staging-wo"

# The landing lister's key and catalog role (system_3 #11615; security c71659
# on #11611, c71693 on #11615). An unattended job lists landing every few
# minutes into two catalog tables, so the explorer can show what is waiting.
# It gets a key of its own, READ on landing only (its names still say
# "staging", as above): Garage has no list-only
# grant, and the promotion runner's key could write the whole lake. Its
# catalog role can write the two tables and nothing else; the tables are
# created here, by the catalog owner, so that role owns neither and
# explorer_ro's default privilege reaches both.
LISTER_KEY_NAME="lake-skeleton-staging-lister"
CATALOG_LISTER_ROLE="staging_lister"

# The Gmail attachment linker's catalog role (system_3 #11557; security c75385
# A6 as amended in c75393). After a fully successful ingest of a Gmail run that
# fetched attachments, a step of its own writes (message_id, part_id, sha256)
# rows into gmail_attachment_links. The ingest attaches as ducklake, the owner,
# so the link rows are not written there: this role can INSERT into that one
# table and do nothing else, not even SELECT it. The table is created here, by
# the catalog owner, so the role owns nothing and explorer_ro can read it.
CATALOG_GMAIL_LINKER_ROLE="gmail_linker"

# The Gmail key holder's own grants (system_3 #14169, #14104-B1; security c83518
# condition 3 on #12990). The holder runs the pull, the ingest and the link as
# plain processes, with no docker socket, so it cannot borrow the owner's
# credentials the way `lake-skeleton.sh ingest` does. Its key is WRITE-only on
# the raw bucket, where the ingest PUTs the encrypted objects and reads none
# back, and read-write on the staging layer, DuckLake's DATA_PATH. It has
# nothing on landing, intermediate or curated. Its catalog role can APPEND
# rows to the lake's existing tables and nothing more: SELECT on the DuckLake
# metadata tables, INSERT on the six a commit adds to, and UPDATE on the two
# stats tables among them that a later commit rewrites. It holds no INSERT or UPDATE on
# ducklake_table, ducklake_column or ducklake_schema, so it cannot create,
# alter or drop a lake table, and it owns nothing. The link keeps its own
# gmail_linker role.
GMAIL_HOLDER_KEY_NAME="lake-skeleton-gmail-holder"
PROMOTER_KEY_NAME="lake-skeleton-promoter"
CATALOG_GMAIL_INGEST_ROLE="gmail_ingest"

# The explorer drive's catalog role (system_3 #14178, D1 of #14089; security
# c89672 on #14088, C1.2). It writes the drive's own records in schema
# `drive` (scripts/lake/drive.sql) and nothing else: SELECT, INSERT and
# UPDATE on drive.buckets and drive.items, INSERT only on drive.events, no
# DELETE anywhere, and nothing in `public`, where DuckLake's own metadata is
# (report 1380 E7). The explorer's DuckLake attach keeps explorer_ro and
# READ_ONLY. The drive DSN is a second, separate setting (C1.3).
CATALOG_DRIVE_ROLE="explorer_drive"

ENV_FILE="$ROOT/lake-skeleton.env"

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE_FILE="$SRC_DIR/docker-compose.lake-skeleton.yml"

# Refuse a ROOT on the data volume. This is a structural stop, not a warning:
# §11.0's re-sequencing was safe only while the skeleton could not touch /data.
# Since #12472 Garage's blocks may live there, in their own named directory
# (data_dir_check below), but ROOT, and so everything `destroy` can delete,
# still may not.
case "$ROOT" in
  /data|/data/*)
    echo "refusing: LAKE_SKELETON_ROOT=$ROOT is on the real lake's volume (§11.0)" >&2
    exit 1
    ;;
esac

# Both paths go to compose from here, ahead of the env file: a shell variable
# wins over --env-file in compose's interpolation. So the mounts are always
# the ones this script checked, whatever an older env file says.
# The name always goes to compose from the shell: a copy's name, or for the live
# skeleton the empty string. A shell value, even an empty one, wins over
# --env-file, so no env file can rename either skeleton. Unsetting it instead
# would let a stray LAKE_SKELETON_NAME line in the live env file rename the live
# services (security c97355 on #14078). Empty resolves every form, the client
# image's `${LAKE_SKELETON_NAME:+copy-}${LAKE_SKELETON_NAME:-local}` included,
# to today's name, even if the caller exported LAKE_SKELETON_NAME=lake-skeleton.
compose() {
  local compose_name=""
  [ "$NAME_IS_DEFAULT" = 1 ] || compose_name="$SKELETON_NAME"
  LAKE_SKELETON_NAME="$compose_name" LAKE_SKELETON_ROOT="$ROOT" LAKE_SKELETON_DATA_DIR="$DATA_DIR" \
    docker compose -p "$PROJECT" -f "$COMPOSE_FILE" --env-file "$ENV_FILE" "$@"
}

# --- The lake's placement (system_3 #12472, step 1 of #11565) ---------------
#
# Every verb but `move` runs placement_check first. It refuses:
#   * a DATA_DIR that cannot be the blocks' own directory (data_dir_check);
#   * the default ROOT when it does not exist but $OLD_ROOT does
#     (not_moved_check). Between the merge and the move, `up` or the */5
#     promoter would otherwise start an empty lake on the new paths while the
#     real one sits in the old tree;
#   * a ROOT whose move has not finished (the marker below);
#   * an env file that names another ROOT or DATA_DIR than this run's: its
#     credentials belong to a stack whose blocks are elsewhere;
#   * Garage metadata with no data directory: Garage would start and serve a
#     lake whose blocks are missing, as on a /data that is not mounted.
MOVE_MARKER=".move-in-progress"
# move-layers' record (system_3 #12991-A2): the marker holds the old bucket
# names while a move runs; its run directory holds the move list. Both under
# ROOT, on the lake's own volume.
LAYERS_MARKER="move-layers.in-progress"
LAYERS_RUN_DIR="move-layers"

# Returns 0 when $2 may hold Garage's blocks for ROOT $1, else says why on
# stderr and returns 1. $ROOT/garage/data, the one-tree layout, is always
# allowed. Any other directory must be at least two levels deep, must not be
# a mount point, and must neither hold ROOT nor sit inside it.
data_dir_check() {
  local root data depth
  root="$(realpath -m -- "$1")" || { echo "refusing: cannot resolve $1" >&2; return 1; }
  data="$(realpath -m -- "$2")" || { echo "refusing: cannot resolve LAKE_SKELETON_DATA_DIR=$2" >&2; return 1; }
  root="${root%/}"
  [ "$data" = "$root/garage/data" ] && return 0
  depth="$(printf '%s' "$data" | tr -cd '/' | wc -c)"
  if [ "$depth" -lt 2 ]; then
    echo "refusing: LAKE_SKELETON_DATA_DIR=$data is too near the filesystem root;" \
         "name a directory of its own, such as /data/lake-skeleton/garage-data" >&2
    return 1
  fi
  case "$root/" in
    "$data"/*)
      echo "refusing: LAKE_SKELETON_DATA_DIR=$data is ROOT ($root) or holds it" >&2
      return 1
      ;;
  esac
  case "$data/" in
    "$root"/*)
      echo "refusing: LAKE_SKELETON_DATA_DIR=$data is inside ROOT ($root);" \
           "inside ROOT, only $root/garage/data may hold the blocks" >&2
      return 1
      ;;
  esac
  if [ -d "$data" ] && mountpoint -q -- "$data"; then
    echo "refusing: LAKE_SKELETON_DATA_DIR=$data is a mount point;" \
         "name a directory under it" >&2
    return 1
  fi
  return 0
}

# $1 ROOT, $2 the old root, $3 1 when ROOT is the default. Refuses only the
# default ROOT: a ROOT named in LAKE_SKELETON_ROOT is a choice, and
# LAKE_SKELETON_ROOT=$OLD_ROOT reaches the old tree until it is moved.
not_moved_check() {
  local root="$1" old="$2" is_default="$3"
  [ "$is_default" = "1" ] || return 0
  [ -e "$root" ] && return 0
  [ -e "$old" ] || return 0
  echo "refusing: the lake has not been moved yet. It is in $old, and $root" \
       "does not exist, so this run would start an empty lake there." >&2
  echo "Move it with 'lake-skeleton.sh move' in an operator-approved stop window" \
       "(system_3 #12472), or set LAKE_SKELETON_ROOT=$old to reach the old tree." >&2
  return 1
}

# The value of KEY in env file $1 (the last one), or nothing.
env_file_value() {
  { grep "^$2=" "$1" 2>/dev/null || true; } | tail -n 1 | cut -d= -f2-
}

placement_check() {
  local env_root env_data meta_used
  not_moved_check "$ROOT" "$OLD_ROOT" "$ROOT_IS_DEFAULT" || return 1
  data_dir_check "$ROOT" "$DATA_DIR" || return 1
  if [ -e "$ROOT/$MOVE_MARKER" ]; then
    echo "refusing: a move into $ROOT has not finished ($ROOT/$MOVE_MARKER is" \
         "there). Its copy was not proven equal to the old tree, so nothing runs" \
         "on it. The old tree was left in place (system_3 #12472)." >&2
    return 1
  fi
  if [ -f "$ENV_FILE" ]; then
    env_root="$(env_file_value "$ENV_FILE" LAKE_SKELETON_ROOT)"
    env_data="$(env_file_value "$ENV_FILE" LAKE_SKELETON_DATA_DIR)"
    # An env file from before #12472 has no DATA_DIR: its blocks were in
    # its ROOT's garage/data.
    [ -n "$env_data" ] || env_data="${env_root:-$ROOT}/garage/data"
    if [ -n "$env_root" ] && [ "$(realpath -m -- "$env_root")" != "$(realpath -m -- "$ROOT")" ]; then
      echo "refusing: $ENV_FILE names LAKE_SKELETON_ROOT=$env_root, not $ROOT;" \
           "its credentials belong to the stack there" >&2
      return 1
    fi
    if [ "$(realpath -m -- "$env_data")" != "$(realpath -m -- "$DATA_DIR")" ]; then
      echo "refusing: $ENV_FILE puts Garage's blocks in $env_data, but this run" \
           "names $DATA_DIR. Set LAKE_SKELETON_DATA_DIR=$env_data, or move the blocks first." >&2
      return 1
    fi
  fi
  meta_used="$(find "$ROOT/garage/meta" -mindepth 1 -print -quit 2>/dev/null || true)"
  if [ -n "$meta_used" ] && [ ! -d "$DATA_DIR" ]; then
    echo "refusing: $ROOT/garage/meta holds Garage's metadata, but its data" \
         "directory $DATA_DIR does not exist (is its volume mounted?)." \
         "Garage would start a lake with its blocks missing." >&2
    return 1
  fi
  return 0
}

# The layer buckets (system_3 #12991). A stack whose env file names the old
# single bucket (LAKE_S3_BUCKET) and no raw bucket still holds its files in
# the old layout. A writer on the new layout would put the new key shape into
# it, or read buckets that do not exist yet. So every verb that reaches the
# lake refuses until `move-layers` has moved it; `status`, `down` and
# `destroy` stay usable, since they read or stop the stack and write no lake
# object.
layout_check() {
  # A move-layers run that has not finished (system_3 #12991-A2): objects may
  # be half copied and the catalog half rewritten. Nothing but move-layers
  # itself, which resumes it, may write the lake until it ends.
  if [ -e "$ROOT/$LAYERS_MARKER" ]; then
    echo "refusing: a move-layers run has not finished ($ROOT/$LAYERS_MARKER is" \
         "there). Run 'lake-skeleton.sh move-layers' again to finish it." >&2
    return 1
  fi
  [ -f "$ENV_FILE" ] || return 0
  if [ -n "$(env_file_value "$ENV_FILE" LAKE_S3_BUCKET)" ] &&
     [ -z "$(env_file_value "$ENV_FILE" LAKE_S3_RAW_BUCKET)" ]; then
    echo "refusing: $ENV_FILE is still in the single-bucket layout (LAKE_S3_BUCKET," \
         "no layer buckets). Move it first, in a stop window:" \
         "'lake-skeleton.sh move-layers' (system_3 #12991, docs/LAKE_SKELETON.md)." >&2
    return 1
  fi
  return 0
}

# Real KEK handling for a verb that takes one (#10354, made structural by
# #10492): dockerd persists a container's `-e` values to this cell's
# unencrypted disk for as long as the container exists, and `docker inspect`
# shows them to every member of the `docker` group — true for compose's env
# interpolation too, since that is still `-e` at the daemon level. Called
# once, before the verb dispatch below, for every verb except `seed`.
# `seed`'s synthetic KEK is unaffected: its `LAKE_KEK_HEX` still reaches the
# duckdb service the way it always has, which the task this fix comes from
# (#10354) keeps as the tests-and-synthetic-skeleton-only path on purpose.
_kek_file=""
_cleanup_kek_file() { [[ -n "$_kek_file" ]] && rm -f "$_kek_file"; return 0; }

stage_real_kek() {
  # The key arrives either as LAKE_KEK_HEX (the one-shot export) or, from
  # scripts/gmail/gmail_pull_and_ingest.sh, on a pipe named by LAKE_KEK_FILE
  # (typically /dev/fd/3), so it is never in this process's environment
  # (security c70261 on #11344). Read once, into LAKE_KEK_HEX unexported, so
  # the rest of this function is unchanged; unset below.
  if [[ -z "${LAKE_KEK_HEX:-}" && -n "${LAKE_KEK_FILE:-}" ]]; then
    local _from_file
    if ! _from_file="$(<"$LAKE_KEK_FILE")"; then
      echo "refusing: cannot read the KEK from LAKE_KEK_FILE" >&2
      exit 1
    fi
    unset LAKE_KEK_FILE
    LAKE_KEK_HEX="$_from_file"
    export -n LAKE_KEK_HEX
  fi
  if [[ -n "${LAKE_KEK_HEX:-}" ]]; then
    local runtime_dir="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    # Refuse a runtime dir that is not tmpfs (security review c64726 on
    # #8813, folded in by #10492): a misconfigured caller must not be able to
    # put the key file on disk just by pointing XDG_RUNTIME_DIR elsewhere.
    local fstype
    fstype="$(stat -f -c %T "$runtime_dir" 2>/dev/null || echo "unreadable")"
    if [[ "$fstype" != "tmpfs" ]]; then
      echo "refusing: \$XDG_RUNTIME_DIR ($runtime_dir) is not tmpfs (filesystem: $fstype)" \
           "— a real KEK must never be staged to a persistent disk" >&2
      exit 1
    fi
    _kek_file="$(mktemp "$runtime_dir/lake_kek.XXXXXX")"
    chmod 600 "$_kek_file"
    printf '%s' "$LAKE_KEK_HEX" >"$_kek_file"
    export LAKE_KEK_FILE_HOST="$_kek_file"
    trap _cleanup_kek_file EXIT
    unset LAKE_KEK_HEX
  fi
}

garage_cli() {
  docker exec -e GARAGE_CONFIG_FILE=/etc/garage/garage.toml "$GARAGE_CONTAINER" /garage "$@"
}

catalog_psql() {
  docker exec -i "$CATALOG_CONTAINER" \
    psql -v ON_ERROR_STOP=1 -U ducklake -d lake_catalog_skeleton "$@"
}

# --- The one catalog lock (system_3 #14737) -----------------------------------
#
# Every promotion takes a Postgres session advisory lock on this key
# (scripts/lake/catalog_lock.py, LOCK_KEY; the bytes spell "lakeprom"). The
# keyed promoter runs in a container and cannot see the host flock, so the
# three stop-window verbs (move, move-layers, restore-rows) take this lock too,
# besides the flock: no promotion commits while they run (R2 c95635 finding 3).
#
# The lock lives in a psql session in the catalog container, run as a
# coprocess of this shell. Nothing releases it by hand: when this shell
# exits, by any path, the coprocess's stdin closes, psql ends, and Postgres
# frees the session's lock. A killed verb therefore cannot leave it held.
CATALOG_LOCK_KEY=7809641312259567469
CATALOG_LOCK_WAIT_S="${CATALOG_LOCK_WAIT_S:-600}"

# catalog_lock_take: hold the lock for the rest of this shell, waiting up to
# CATALOG_LOCK_WAIT_S. Returns 1, naming why, if it cannot.
catalog_lock_take() {
  local answer waited=0
  coproc CATALOG_LOCK {
    docker exec -i -e PGAPPNAME=lake-promote-lock "$CATALOG_CONTAINER" \
      psql -X -q -A -t -v ON_ERROR_STOP=1 -U ducklake -d lake_catalog_skeleton 2>/dev/null
  }
  while :; do
    answer=""
    printf 'SELECT pg_try_advisory_lock(%s);\n' "$CATALOG_LOCK_KEY" >&"${CATALOG_LOCK[1]}" 2>/dev/null &&
      IFS= read -r -t 30 -u "${CATALOG_LOCK[0]}" answer 2>/dev/null || answer=""
    case "$answer" in
      t) echo "holding the catalog lock (promotions wait until this verb ends)"; return 0 ;;
      f) ;;
      *) echo "refusing: cannot take the catalog lock; the catalog did not answer" >&2
         return 1 ;;
    esac
    if [ "$waited" -ge "$CATALOG_LOCK_WAIT_S" ]; then
      echo "refusing: the catalog lock has been held for ${CATALOG_LOCK_WAIT_S}s;" \
           "a promotion run is still going" >&2
      return 1
    fi
    sleep 2
    waited=$((waited + 2))
  done
}

catalog_running() {
  [ -n "$(docker ps -q --filter "name=^${CATALOG_CONTAINER}$")" ]
}

# Upsert a key into $ENV_FILE.
#
# NOT a bare `sed -i "s|^KEY=.*|KEY=$v|"`. That is what the file used before,
# and it silently does nothing when the key is absent — which is exactly the
# case for every env file created before this change, since seed_config only
# writes the template when the file does not already exist. The result would be
# a bootstrap that reports success while leaving the explorer with no
# credentials, on precisely the hosts that already exist.
#
# And no value in any process's argv (system_3 #11381; security c69918 on
# #11368). The previous body ran `sed -i "s|^KEY=.*|KEY=$value|"`, so every
# credential it wrote, including each one `explorer-env sync` copied into the
# deploy .env, was readable in /proc/<pid>/cmdline and by any process
# accounting or audit hook for the life of that sed. Now only bash builtins
# (`read`, `printf`, `[[ ]]`) touch the value. The external commands below
# (mktemp, chmod, mv) are given paths only. tests/lake_skeleton_unit.sh shims
# every external command on PATH and asserts none of them sees the value.
env_set() {
  local key="$1" value="$2" tmp line found=0
  # Every current generator emits hex. These characters were refused while the
  # value was a sed replacement; the refusal stays because nothing should
  # produce them, and explorer_env_sync pre-checks the same set so that it
  # refuses before writing anything. A newline would write a second key.
  case "$value" in
    *'|'* | *'&'* | *'\'* | *$'\n'*)
      echo "refusing: value for $key contains | & \\ or a newline, which env_set does not write" >&2
      return 1
      ;;
  esac
  # mktemp creates the file 0600, beside the target so the mv is a rename on
  # one filesystem. chown and chmod --reference then give it the target's
  # owner and mode, as sed -i kept them. A copy whose owner cannot be kept is
  # refused rather than left to change hands silently. explorer_env_sync
  # still chmods the deploy .env to 600 afterwards.
  # A failure after mktemp removes the copy: it may already hold the value.
  local dir=.
  case "$ENV_FILE" in */*) dir="${ENV_FILE%/*}" ;; esac
  tmp="$(mktemp "$dir/.env_set.XXXXXX")" || return 1
  if [ -f "$ENV_FILE" ]; then
    # Every line already matching ^KEY= is replaced, as sed's s/// did.
    if ! while IFS= read -r line || [ -n "$line" ]; do
           if [[ "$line" == "$key="* ]]; then
             printf '%s=%s\n' "$key" "$value"
             found=1
           else
             printf '%s\n' "$line"
           fi
         done < "$ENV_FILE" > "$tmp"; then
      rm -f -- "$tmp"
      return 1
    fi
    if ! chown --reference="$ENV_FILE" -- "$tmp" 2>/dev/null; then
      rm -f -- "$tmp"
      echo "refusing: cannot keep the owner of $ENV_FILE; run as its owner" >&2
      return 1
    fi
    chmod --reference="$ENV_FILE" -- "$tmp" || { rm -f -- "$tmp"; return 1; }
  fi
  if [ "$found" -eq 0 ]; then
    printf '%s=%s\n' "$key" "$value" >> "$tmp"
  fi
  mv -f -- "$tmp" "$ENV_FILE" || { rm -f -- "$tmp"; return 1; }
}

seed_config() {
  mkdir -p "$ROOT"/{config,garage/meta,catalog,promote-spool} "$DATA_DIR"

  if [ ! -f "$ROOT/config/garage.toml" ]; then
    cat > "$ROOT/config/garage.toml" <<EOF
# Generated by lake-skeleton.sh — regenerated on a fresh 'up' after 'destroy'.
# Single node, replication_factor 1: this is a disposable skeleton, and Garage's
# own docs are explicit that a single-node deployment provides no redundancy.
replication_factor = 1
metadata_dir = "/var/lib/garage/meta"
data_dir = "/var/lib/garage/data"
db_engine = "lmdb"

rpc_bind_addr = "[::]:3901"
rpc_public_addr = "127.0.0.1:3901"
rpc_secret = "$(openssl rand -hex 32)"

[s3_api]
# 0.0.0.0 inside the container only — compose publishes no host port, so this
# listener is reachable from the project's own bridge network and nowhere else.
api_bind_addr = "[::]:3900"
s3_region = "garage"
EOF
    chmod 600 "$ROOT/config/garage.toml"
  fi

  if [ ! -f "$ENV_FILE" ]; then
    cat > "$ENV_FILE" <<EOF
LAKE_SKELETON_ROOT=$ROOT
LAKE_SKELETON_DATA_DIR=$DATA_DIR
# One bucket per layer (system_3 #12991).
LAKE_S3_LANDING_BUCKET=$LANDING_BUCKET
LAKE_S3_RAW_BUCKET=$RAW_BUCKET
LAKE_S3_STAGING_LAYER_BUCKET=$STAGING_LAYER_BUCKET
LAKE_S3_INTERMEDIATE_BUCKET=$INTERMEDIATE_BUCKET
LAKE_S3_CURATED_BUCKET=$CURATED_BUCKET
LAKE_CATALOG_PASSWORD=$(openssl rand -hex 24)
# Filled in by 'up' once Garage issues the keys.
LAKE_S3_ACCESS_KEY=pending
LAKE_S3_SECRET_KEY=pending
# The explorer's read-only pair — read by docker-compose.yml's explorer-api.
EXPLORER_S3_ACCESS_KEY=pending
EXPLORER_S3_SECRET_KEY=pending
# The explorer's write-only pair on the landing bucket (#9601).
EXPLORER_S3_STAGING_ACCESS_KEY=pending
EXPLORER_S3_STAGING_SECRET_KEY=pending
# The landing lister's read-on-landing pair and catalog role (#11615).
LAKE_S3_STAGING_LISTER_ACCESS_KEY=pending
LAKE_S3_STAGING_LISTER_SECRET_KEY=pending
LAKE_CATALOG_STAGING_LISTER_PASSWORD=pending
LAKE_CATALOG_STAGING_LISTER_DSN=pending
# The Gmail attachment linker's catalog role (#11557).
LAKE_CATALOG_GMAIL_LINKER_PASSWORD=pending
LAKE_CATALOG_GMAIL_LINKER_DSN=pending
# The Gmail key holder's key and catalog role (#14169).
LAKE_S3_GMAIL_HOLDER_ACCESS_KEY=pending
LAKE_S3_GMAIL_HOLDER_SECRET_KEY=pending
LAKE_CATALOG_GMAIL_INGEST_PASSWORD=pending
LAKE_CATALOG_GMAIL_INGEST_DSN=pending
# The keyed promoter's key and catalog role (#14736).
LAKE_S3_PROMOTER_ACCESS_KEY=pending
LAKE_S3_PROMOTER_SECRET_KEY=pending
LAKE_CATALOG_PROMOTER_PASSWORD=pending
LAKE_CATALOG_PROMOTER_DSN=pending
# The explorer drive's catalog role (#14178).
LAKE_CATALOG_DRIVE_PASSWORD=pending
LAKE_CATALOG_DRIVE_DSN=pending
LAKE_CATALOG_RO_PASSWORD=pending
LAKE_CATALOG_RO_DSN=pending
EOF
    chmod 600 "$ENV_FILE"
  fi
}

wait_healthy() {
  local svc="$1" tries=0
  until [ "$(docker inspect -f '{{.State.Health.Status}}' "$SKELETON_NAME-$svc" 2>/dev/null)" = "healthy" ]; do
    tries=$((tries + 1))
    [ "$tries" -gt 60 ] && { echo "timed out waiting for $svc" >&2; return 1; }
    sleep 2
  done
}

bootstrap_garage() {
  # Five distinct buckets. With two names equal, the grants below would give
  # a key a bucket and then take it back, safe only by the order of two lines:
  # with landing equal to raw, the explorer's write key would reach the raw
  # files. Refuse instead (security review, #9601 c59052; #12991).
  local all=("$LANDING_BUCKET" "${LAYER_BUCKETS[@]}") dup
  dup="$(printf '%s\n' "${all[@]}" | sort | uniq -d | head -n 1)"
  if [ -n "$dup" ]; then
    echo "refusing: bucket '$dup' is named for two layers; each layer must be its own bucket" >&2
    return 1
  fi

  # A fresh Garage node has no layout, and without a layout the S3 API answers
  # nothing. Assigning it is idempotent-by-check rather than by nature: applying
  # a layout twice bumps the version, so only do it when there are no roles yet.
  if ! garage_cli status 2>/dev/null | grep -qE '^\s*[0-9a-f]{16}\s+.*\s(dc1)\s'; then
    local node_id
    node_id="$(garage_cli node id -q 2>/dev/null | cut -d@ -f1)"
    if [ -n "$node_id" ] && ! garage_cli layout show 2>/dev/null | grep -q "$node_id"; then
      garage_cli layout assign -z dc1 -c 50G "$node_id" >/dev/null
      garage_cli layout apply --version 1 >/dev/null
    fi
  fi

  local b
  for b in "$LANDING_BUCKET" "${LAYER_BUCKETS[@]}"; do
    garage_cli bucket info "$b" >/dev/null 2>&1 || garage_cli bucket create "$b" >/dev/null
  done

  # Every grant below is re-asserted on every run, in BOTH directions: what a
  # key may do and what it must not. Creation and permission are separate
  # operations in Garage, so a key that exists proves nothing about what it
  # is allowed to do, and re-asserting closes the window where a key was
  # created here and widened elsewhere. A deny on a grant the key never held
  # is a no-op, hence `|| true`.

  # The runner's key: read and write on the four layer buckets, and read and
  # delete in landing, because it promotes out of there (#4121-E).
  if ! garage_cli key info "$KEY_NAME" >/dev/null 2>&1; then
    garage_cli key create "$KEY_NAME" >/dev/null
  fi
  for b in "$LANDING_BUCKET" "${LAYER_BUCKETS[@]}"; do
    garage_cli bucket allow --read --write "$b" --key "$KEY_NAME" >/dev/null
  done

  # The explorer's key: --read on the layer buckets, and deliberately no
  # --write anywhere and nothing on landing.
  if ! garage_cli key info "$RO_KEY_NAME" >/dev/null 2>&1; then
    garage_cli key create "$RO_KEY_NAME" >/dev/null
  fi
  for b in "${LAYER_BUCKETS[@]}"; do
    garage_cli bucket allow --read "$b" --key "$RO_KEY_NAME" >/dev/null
    garage_cli bucket deny --write "$b" --key "$RO_KEY_NAME" >/dev/null 2>&1 || true
  done
  garage_cli bucket deny --read --write "$LANDING_BUCKET" --key "$RO_KEY_NAME" >/dev/null 2>&1 || true

  # The explorer's upload key: --write on landing only. No --read there, and
  # nothing on any layer bucket.
  if ! garage_cli key info "$STAGING_KEY_NAME" >/dev/null 2>&1; then
    garage_cli key create "$STAGING_KEY_NAME" >/dev/null
  fi
  garage_cli bucket allow --write "$LANDING_BUCKET" --key "$STAGING_KEY_NAME" >/dev/null
  garage_cli bucket deny --read "$LANDING_BUCKET" --key "$STAGING_KEY_NAME" >/dev/null 2>&1 || true
  for b in "${LAYER_BUCKETS[@]}"; do
    garage_cli bucket deny --read --write "$b" --key "$STAGING_KEY_NAME" >/dev/null 2>&1 || true
  done

  # The landing lister (#11615): READ on landing, nothing on any layer
  # bucket, no write anywhere (c71659 1).
  if ! garage_cli key info "$LISTER_KEY_NAME" >/dev/null 2>&1; then
    garage_cli key create "$LISTER_KEY_NAME" >/dev/null
  fi
  garage_cli bucket allow --read "$LANDING_BUCKET" --key "$LISTER_KEY_NAME" >/dev/null
  garage_cli bucket deny --write "$LANDING_BUCKET" --key "$LISTER_KEY_NAME" >/dev/null 2>&1 || true
  for b in "${LAYER_BUCKETS[@]}"; do
    garage_cli bucket deny --read --write "$b" --key "$LISTER_KEY_NAME" >/dev/null 2>&1 || true
  done

  # The Gmail key holder (#14169): WRITE on raw, READ and WRITE on the
  # staging layer, nothing on landing, intermediate or curated.
  if ! garage_cli key info "$GMAIL_HOLDER_KEY_NAME" >/dev/null 2>&1; then
    garage_cli key create "$GMAIL_HOLDER_KEY_NAME" >/dev/null
  fi
  garage_cli bucket allow --write "$RAW_BUCKET" --key "$GMAIL_HOLDER_KEY_NAME" >/dev/null
  garage_cli bucket deny --read "$RAW_BUCKET" --key "$GMAIL_HOLDER_KEY_NAME" >/dev/null 2>&1 || true
  garage_cli bucket allow --read --write "$STAGING_LAYER_BUCKET" --key "$GMAIL_HOLDER_KEY_NAME" >/dev/null
  for b in "$LANDING_BUCKET" "$INTERMEDIATE_BUCKET" "$CURATED_BUCKET"; do
    garage_cli bucket deny --read --write "$b" --key "$GMAIL_HOLDER_KEY_NAME" >/dev/null 2>&1 || true
  done

  # The keyed promoter (system_3 #14736, #12389-C3-1; c95642 on #12389): READ
  # and WRITE on landing (it reads each `high` upload and deletes it once
  # promoted), WRITE on raw and no read (the keyed path only PUTs there;
  # the read-back is promote_normal's, which it never runs), READ and WRITE on
  # the staging layer (DuckLake's DATA_PATH, where each catalog row it commits
  # is also a parquet file), nothing on intermediate or curated.
  # RESIDUAL, accepted by security in c95641 on #12389: write on the staging
  # layer is also delete of EVERY `main` table's data files, not only the
  # promoter's own, because Garage has no prefix ACL. It is still narrower
  # than the runner's `lake-skeleton-rw`, which holds all five buckets. Write
  # on landing and raw is delete there too (c76709 on #12234, item 5).
  if ! garage_cli key info "$PROMOTER_KEY_NAME" >/dev/null 2>&1; then
    garage_cli key create "$PROMOTER_KEY_NAME" >/dev/null
  fi
  garage_cli bucket allow --read --write "$LANDING_BUCKET" --key "$PROMOTER_KEY_NAME" >/dev/null
  garage_cli bucket allow --write "$RAW_BUCKET" --key "$PROMOTER_KEY_NAME" >/dev/null
  garage_cli bucket deny --read "$RAW_BUCKET" --key "$PROMOTER_KEY_NAME" >/dev/null 2>&1 || true
  garage_cli bucket allow --read --write "$STAGING_LAYER_BUCKET" --key "$PROMOTER_KEY_NAME" >/dev/null
  for b in "$INTERMEDIATE_BUCKET" "$CURATED_BUCKET"; do
    garage_cli bucket deny --read --write "$b" --key "$PROMOTER_KEY_NAME" >/dev/null 2>&1 || true
  done

  local key_id secret ro_key_id ro_secret
  key_id="$(garage_cli key info "$KEY_NAME" --show-secret | awk '/Key ID:/ {print $3}')"
  secret="$(garage_cli key info "$KEY_NAME" --show-secret | awk '/Secret key:/ {print $3}')"
  env_set LAKE_S3_ACCESS_KEY "$key_id"
  env_set LAKE_S3_SECRET_KEY "$secret"

  ro_key_id="$(garage_cli key info "$RO_KEY_NAME" --show-secret | awk '/Key ID:/ {print $3}')"
  ro_secret="$(garage_cli key info "$RO_KEY_NAME" --show-secret | awk '/Secret key:/ {print $3}')"
  # Written under the names the main compose file reads for explorer-api, so
  # the service is bound to THIS key rather than to whatever the environment
  # happened to hold. That binding is the second half of the guarantee: issuing
  # a read-only key changes nothing if the consumer is handed a different one.
  env_set EXPLORER_S3_ACCESS_KEY "$ro_key_id"
  env_set EXPLORER_S3_SECRET_KEY "$ro_secret"

  local st_key_id st_secret
  st_key_id="$(garage_cli key info "$STAGING_KEY_NAME" --show-secret | awk '/Key ID:/ {print $3}')"
  st_secret="$(garage_cli key info "$STAGING_KEY_NAME" --show-secret | awk '/Secret key:/ {print $3}')"
  env_set EXPLORER_S3_STAGING_ACCESS_KEY "$st_key_id"
  env_set EXPLORER_S3_STAGING_SECRET_KEY "$st_secret"

  local li_key_id li_secret
  li_key_id="$(garage_cli key info "$LISTER_KEY_NAME" --show-secret | awk '/Key ID:/ {print $3}')"
  li_secret="$(garage_cli key info "$LISTER_KEY_NAME" --show-secret | awk '/Secret key:/ {print $3}')"
  env_set LAKE_S3_STAGING_LISTER_ACCESS_KEY "$li_key_id"
  env_set LAKE_S3_STAGING_LISTER_SECRET_KEY "$li_secret"

  local gh_key_id gh_secret
  gh_key_id="$(garage_cli key info "$GMAIL_HOLDER_KEY_NAME" --show-secret | awk '/Key ID:/ {print $3}')"
  gh_secret="$(garage_cli key info "$GMAIL_HOLDER_KEY_NAME" --show-secret | awk '/Secret key:/ {print $3}')"
  env_set LAKE_S3_GMAIL_HOLDER_ACCESS_KEY "$gh_key_id"
  env_set LAKE_S3_GMAIL_HOLDER_SECRET_KEY "$gh_secret"

  local pr_key_id pr_secret
  pr_key_id="$(garage_cli key info "$PROMOTER_KEY_NAME" --show-secret | awk '/Key ID:/ {print $3}')"
  pr_secret="$(garage_cli key info "$PROMOTER_KEY_NAME" --show-secret | awk '/Secret key:/ {print $3}')"
  env_set LAKE_S3_PROMOTER_ACCESS_KEY "$pr_key_id"
  env_set LAKE_S3_PROMOTER_SECRET_KEY "$pr_secret"
}

# The five bucket names, apart from bootstrap_garage (system_3 #12991-A2).
# Naming the raw bucket in the env file is what layout_check reads as "this
# lake is in the layer layout". `up` writes them right after the bootstrap;
# `move-layers` bootstraps first, to have the buckets and grants to copy into,
# and writes them only once every object is copied and checked.
layout_env_write() {
  env_set LAKE_S3_LANDING_BUCKET "$LANDING_BUCKET" &&
    env_set LAKE_S3_RAW_BUCKET "$RAW_BUCKET" &&
    env_set LAKE_S3_STAGING_LAYER_BUCKET "$STAGING_LAYER_BUCKET" &&
    env_set LAKE_S3_INTERMEDIATE_BUCKET "$INTERMEDIATE_BUCKET" &&
    env_set LAKE_S3_CURATED_BUCKET "$CURATED_BUCKET"
}

# SELECT-only catalog role, for the same reason and with the same history: it
# existed on one host and in no script.
bootstrap_catalog_role() {
  local pw
  # `|| true`: under pipefail a grep that matches nothing fails the whole
  # assignment, and `set -e` then ends `up` with no message. An env file made
  # before a key existed has no line for it (system_3 #12113).
  pw="$({ grep '^LAKE_CATALOG_RO_PASSWORD=' "$ENV_FILE" 2>/dev/null || true; } | cut -d= -f2-)"
  if [ -z "$pw" ] || [ "$pw" = "pending" ]; then
    pw="$(openssl rand -hex 24)"
    env_set LAKE_CATALOG_RO_PASSWORD "$pw"
  fi

  # Idempotent by construction: CREATE ROLE fails if it exists, so the DO block
  # branches, and the GRANTs are re-asserted every run for the same reason the
  # Garage --read is.
  #
  # The password reaches psql on stdin only: bash 5.1+ feeds a small here-doc
  # through a pipe. No log may keep it either (system_3 #11381; security
  # c69944). The session turns off, before the ALTER, every setting that
  # could record the statement with the password in it (ducklake is the
  # catalog's superuser, so it may):
  # - log_min_error_statement: the server logs a failing statement;
  # - log_statement: at 'ddl' or 'all' it logs a successful one;
  # - pg_stat_statements.track_utility: if the module is loaded, it keeps the
  #   text. When the module is not loaded, the SET only defines a placeholder.
  # psql's own error context is captured and printed with the password
  # redacted.
  local err rc=0
  err="$(catalog_psql 2>&1 >/dev/null <<SQL
SET log_min_error_statement TO panic;
SET log_statement TO 'none';
SET pg_stat_statements.track_utility TO off;
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '$CATALOG_RO_ROLE') THEN
    CREATE ROLE $CATALOG_RO_ROLE LOGIN;
  END IF;
END
\$\$;
ALTER ROLE $CATALOG_RO_ROLE WITH PASSWORD '$pw';
REVOKE ALL ON SCHEMA public FROM $CATALOG_RO_ROLE;
GRANT CONNECT ON DATABASE lake_catalog_skeleton TO $CATALOG_RO_ROLE;
GRANT USAGE ON SCHEMA public TO $CATALOG_RO_ROLE;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO $CATALOG_RO_ROLE;
-- Tables created later by the DuckLake catalog must inherit SELECT, or the
-- role is read-only today and blind tomorrow.
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO $CATALOG_RO_ROLE;
SQL
)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "refusing: the catalog role's SQL failed (psql exit $rc); its error, password redacted:" >&2
    printf '%s\n' "${err//"$pw"/<redacted>}" >&2
    return 1
  fi

  env_set LAKE_CATALOG_RO_DSN \
    "postgresql://$CATALOG_RO_ROLE:$pw@$CATALOG_CONTAINER:5432/lake_catalog_skeleton"
}

# The staging lister's two tables and its catalog role (system_3 #11615;
# security c71693 on #11615). Both tables are created HERE, as ducklake, the
# catalog owner: explorer_ro's `ALTER DEFAULT PRIVILEGES` (above) reaches only
# tables ducklake creates, and a role that created them would own them and
# could ALTER or GRANT on them. The role gets exactly what one run needs:
# DELETE and INSERT on staged_uploads (DELETE, not TRUNCATE, which is its own
# grant and takes a lock that blocks the explorer's reads), and INSERT and
# UPDATE on the one-row staged_uploads_read. Idempotent; grants re-asserted.
# The password reaches psql on stdin, with the same no-log settings and the
# same redaction as the explorer_ro block.
bootstrap_staging_lister_role() {
  local pw
  # `|| true`, as in bootstrap_catalog_role: every env file made before
  # #11615 lacks this line, and without it `up` exited 1 silently (#12113).
  pw="$({ grep '^LAKE_CATALOG_STAGING_LISTER_PASSWORD=' "$ENV_FILE" 2>/dev/null || true; } | cut -d= -f2-)"
  if [ -z "$pw" ] || [ "$pw" = "pending" ]; then
    pw="$(openssl rand -hex 24)"
    env_set LAKE_CATALOG_STAGING_LISTER_PASSWORD "$pw"
  fi

  local err rc=0
  err="$(catalog_psql 2>&1 >/dev/null <<SQL
SET log_min_error_statement TO panic;
SET log_statement TO 'none';
SET pg_stat_statements.track_utility TO off;
CREATE TABLE IF NOT EXISTS public.staged_uploads (
  upload_id text PRIMARY KEY,
  bucket text NOT NULL,
  sensitivity text NOT NULL,
  source_filename text NOT NULL,
  mime text NOT NULL,
  size_bytes bigint NOT NULL,
  upload_time timestamptz NOT NULL
);
CREATE TABLE IF NOT EXISTS public.staged_uploads_read (
  id smallint PRIMARY KEY CHECK (id = 1),
  read_at timestamptz NOT NULL,
  interval_seconds integer NOT NULL,
  upload_count integer NOT NULL
);
-- Uploads the lister found but could not read (design c75275 on #12113). A
-- count about the job, naming no file. Added, not in the CREATE, so a catalog
-- made before it gains it. Nullable with no default (security c75284,
-- condition 2): a row an older lister wrote reads NULL, "not recorded"; a
-- DEFAULT 0 would claim nothing was skipped. Run this before deploying a
-- lister that writes the column: the other order makes each run's write fail
-- and leaves read_at to age, which is safe but shows "out of date".
ALTER TABLE public.staged_uploads_read ADD COLUMN IF NOT EXISTS skipped_count integer;
-- explorer_ro's default privilege covers tables ducklake creates from now on;
-- granted outright too, so a catalog that predates the default still reads them.
GRANT SELECT ON public.staged_uploads, public.staged_uploads_read TO $CATALOG_RO_ROLE;
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '$CATALOG_LISTER_ROLE') THEN
    CREATE ROLE $CATALOG_LISTER_ROLE LOGIN;
  END IF;
END
\$\$;
ALTER ROLE $CATALOG_LISTER_ROLE WITH PASSWORD '$pw';
REVOKE ALL ON SCHEMA public FROM $CATALOG_LISTER_ROLE;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM $CATALOG_LISTER_ROLE;
GRANT CONNECT ON DATABASE lake_catalog_skeleton TO $CATALOG_LISTER_ROLE;
GRANT USAGE ON SCHEMA public TO $CATALOG_LISTER_ROLE;
GRANT SELECT, INSERT, DELETE ON public.staged_uploads TO $CATALOG_LISTER_ROLE;
GRANT SELECT, INSERT, UPDATE ON public.staged_uploads_read TO $CATALOG_LISTER_ROLE;
SQL
)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "refusing: the staging lister's catalog SQL failed (psql exit $rc); its error, password redacted:" >&2
    printf '%s\n' "${err//"$pw"/<redacted>}" >&2
    return 1
  fi

  env_set LAKE_CATALOG_STAGING_LISTER_DSN \
    "postgresql://$CATALOG_LISTER_ROLE:$pw@$CATALOG_CONTAINER:5432/lake_catalog_skeleton"
}

# The Gmail attachment links table and the linker's catalog role (system_3
# #11557; security c75385 A6, amended in c75393). Created HERE, as ducklake, for
# the same reasons as the lister's tables: the role must own nothing, and
# explorer_ro must be able to read it. The role gets INSERT on that one table
# and nothing else; its writes are INSERT ... ON CONFLICT DO NOTHING, and
# `verify` proves by attempt that this works without SELECT, and that SELECT,
# UPDATE, DELETE and an INSERT into any other table are refused (A6c). The
# columns are the three A6 names and nothing else: no file name, no type, no
# size (A1). Idempotent; grants re-asserted. The password reaches psql on
# stdin, with the same no-log settings and redaction as the blocks above.
bootstrap_gmail_linker_role() {
  local pw
  # `|| true`, as in bootstrap_catalog_role: an env file made before the
  # linker existed has no line for it, and without the guard `set -e` ends
  # `up` here with no message (system_3 #14194, as #12113 was).
  pw="$({ grep '^LAKE_CATALOG_GMAIL_LINKER_PASSWORD=' "$ENV_FILE" 2>/dev/null || true; } | cut -d= -f2-)"
  if [ -z "$pw" ] || [ "$pw" = "pending" ]; then
    pw="$(openssl rand -hex 24)"
    env_set LAKE_CATALOG_GMAIL_LINKER_PASSWORD "$pw"
  fi

  local err rc=0
  err="$(catalog_psql 2>&1 >/dev/null <<SQL
SET log_min_error_statement TO panic;
SET log_statement TO 'none';
SET pg_stat_statements.track_utility TO off;
CREATE TABLE IF NOT EXISTS public.gmail_attachment_links (
  message_id text NOT NULL CHECK (message_id ~ '^[0-9a-f]{1,32}\$'),
  part_id text NOT NULL CHECK (part_id ~ '^[0-9]+(\.[0-9]+)*\$'),
  sha256 text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}\$'),
  PRIMARY KEY (message_id, part_id)
);
GRANT SELECT ON public.gmail_attachment_links TO $CATALOG_RO_ROLE;
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '$CATALOG_GMAIL_LINKER_ROLE') THEN
    CREATE ROLE $CATALOG_GMAIL_LINKER_ROLE LOGIN;
  END IF;
END
\$\$;
ALTER ROLE $CATALOG_GMAIL_LINKER_ROLE WITH PASSWORD '$pw';
REVOKE ALL ON SCHEMA public FROM $CATALOG_GMAIL_LINKER_ROLE;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM $CATALOG_GMAIL_LINKER_ROLE;
GRANT CONNECT ON DATABASE lake_catalog_skeleton TO $CATALOG_GMAIL_LINKER_ROLE;
GRANT USAGE ON SCHEMA public TO $CATALOG_GMAIL_LINKER_ROLE;
GRANT INSERT ON public.gmail_attachment_links TO $CATALOG_GMAIL_LINKER_ROLE;
SQL
)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "refusing: the gmail linker's catalog SQL failed (psql exit $rc); its error, password redacted:" >&2
    printf '%s\n' "${err//"$pw"/<redacted>}" >&2
    return 1
  fi

  env_set LAKE_CATALOG_GMAIL_LINKER_DSN \
    "postgresql://$CATALOG_GMAIL_LINKER_ROLE:$pw@$CATALOG_CONTAINER:5432/lake_catalog_skeleton"
}

# The Gmail key holder's catalog role (system_3 #14169; security c83518
# condition 3 on #12990): it appends rows to the lake's existing tables and
# can do nothing else. A DuckLake append, read off Postgres's own statement
# log on a scratch catalog, SELECTs the metadata tables, INSERTs into
# ducklake_snapshot, ducklake_snapshot_changes, ducklake_data_file and
# ducklake_file_column_stats, and UPDATEs ducklake_table_stats and
# ducklake_table_column_stats. The first append to an empty table INSERTs
# those two stats rows instead (the unit test's real ingest found it). Those
# are its grants. A lake table is created,
# altered or dropped by writing ducklake_table, ducklake_column or
# ducklake_schema, which it can only read; a row is deleted through
# ducklake_delete_file, which it can only read. So the role cannot change the
# lake's shape, and an ingest whose contract grew a column refuses until the
# owner migrates it. The DuckLake tables must exist: `up` runs this after
# ensure-schemas, whose ATTACH as the owner creates them. Idempotent; every
# grant is re-asserted after a REVOKE ALL. The password reaches psql on
# stdin, with the same no-log settings and redaction as the blocks above.
GMAIL_INGEST_INSERT_TABLES="ducklake_snapshot ducklake_snapshot_changes ducklake_data_file ducklake_file_column_stats ducklake_table_stats ducklake_table_column_stats"
GMAIL_INGEST_UPDATE_TABLES="ducklake_table_stats ducklake_table_column_stats"

# Row-level security keeps the role's rows to the Gmail tables (system_3
# #14215, from #14186 c90666). The grants above are per catalog table, so
# without it the role could add a data file to ANY lake table: #14186 grafted
# a staging file onto a curated table that way, and the explorer's read-only
# key then read the grafted row. With it, the four tables below that carry a
# table_id take the role's rows only for the live tables named in
# GMAIL_INGEST_LAKE_TABLES, and ducklake_data_file takes only a path relative
# to its table's own. Reads are unchanged (`read_all`). RLS is not FORCEd, so
# the tables' owner, `ducklake`, is not subject to it.
#
# The list is by name in schema main, resolved live by
# public.gmail_ingest_tables(). A table the holder starts to write (#12989's
# modeling steps) goes here, and its probe follows from the list. A name with
# no live table resolves to nothing, so the role can write nothing for it:
# the tables are the owner's to make.
#
# ducklake_snapshot carries no table_id, but each row carries the counters
# the owner's next commit builds on (schema_version, next_catalog_id,
# next_file_id). A forged snapshot with low counters would make the owner's
# commits collide until someone deleted it by hand (security, c90672 and
# c90692 on #14215), and so would one near 2^63-1, which the owner's next
# commit overflows adding to (c90702). An append makes no catalog entries, so
# the role's snapshot must be exactly the next one: snapshot_id the latest's
# plus one, schema_version and next_catalog_id the latest's, and next_file_id
# no lower than the latest's and at most GMAIL_INGEST_FILE_ID_STEP above it
# (`gmail_ingest_forward`). What stays open is in docs/LAKE_SKELETON.md,
# "What stays open".
GMAIL_INGEST_LAKE_TABLES="asset_inventory ingest_runs"
GMAIL_INGEST_FILE_ID_STEP=10000
GMAIL_INGEST_RLS_TABLES="ducklake_data_file ducklake_file_column_stats ducklake_table_stats ducklake_table_column_stats"

# An append-only role's row-level security, printed for its bootstrap's
# session: `append_role_rls_sql <role> <prefix>`. One transaction, so no
# reader ever sees a table with RLS on and `read_all` not yet re-made. The
# prefix names the role's function (`<prefix>_tables()`) and its policies
# (`<prefix>_insert`, `_update`, `_forward`, `_relative`), so two roles keep
# separate ones: the Gmail holder's (#14169) and the keyed promoter's
# (#14736). Both append to the same tables, GMAIL_INGEST_LAKE_TABLES, through
# the same DuckDBCatalogStore, so the lists above are both roles'. Every
# policy is `TO <role>`; `read_all` and the ENABLE are shared and idempotent.
append_role_rls_sql() {
  local role="$1" prefix="$2"
  local names="" t
  for t in $GMAIL_INGEST_LAKE_TABLES; do names="${names:+$names, }''$t''"; done
  local in_list="table_id IN (SELECT public.${prefix}_tables())"
  cat <<SQL
BEGIN;
CREATE OR REPLACE FUNCTION public.${prefix}_tables() RETURNS SETOF bigint
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp
  AS 'SELECT t.table_id FROM public.ducklake_table t
        JOIN public.ducklake_schema s ON s.schema_id = t.schema_id
       WHERE s.schema_name = ''main'' AND s.end_snapshot IS NULL
         AND t.end_snapshot IS NULL AND t.table_name IN ($names)';
REVOKE ALL ON FUNCTION public.${prefix}_tables() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.${prefix}_tables() TO $role;
SQL
  for t in $GMAIL_INGEST_RLS_TABLES; do
    cat <<SQL
ALTER TABLE public.$t ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS read_all ON public.$t;
CREATE POLICY read_all ON public.$t FOR SELECT USING (true);
DROP POLICY IF EXISTS ${prefix}_insert ON public.$t;
CREATE POLICY ${prefix}_insert ON public.$t FOR INSERT TO $role WITH CHECK ($in_list);
SQL
  done
  for t in $GMAIL_INGEST_UPDATE_TABLES; do
    cat <<SQL
DROP POLICY IF EXISTS ${prefix}_update ON public.$t;
CREATE POLICY ${prefix}_update ON public.$t FOR UPDATE TO $role USING ($in_list) WITH CHECK ($in_list);
SQL
  done
  local latest="FROM public.ducklake_snapshot ORDER BY snapshot_id DESC LIMIT 1"
  local next="snapshot_id = (SELECT snapshot_id + 1 $latest)
    AND schema_version = (SELECT schema_version $latest)
    AND next_catalog_id = (SELECT next_catalog_id $latest)
    AND next_file_id >= (SELECT next_file_id $latest)
    AND next_file_id <= (SELECT next_file_id + $GMAIL_INGEST_FILE_ID_STEP $latest)"
  cat <<SQL
ALTER TABLE public.ducklake_snapshot ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS read_all ON public.ducklake_snapshot;
CREATE POLICY read_all ON public.ducklake_snapshot FOR SELECT USING (true);
DROP POLICY IF EXISTS ${prefix}_insert ON public.ducklake_snapshot;
CREATE POLICY ${prefix}_insert ON public.ducklake_snapshot FOR INSERT TO $role WITH CHECK (true);
DROP POLICY IF EXISTS ${prefix}_forward ON public.ducklake_snapshot;
CREATE POLICY ${prefix}_forward ON public.ducklake_snapshot AS RESTRICTIVE FOR INSERT TO $role
  WITH CHECK ($next);
DROP POLICY IF EXISTS ${prefix}_relative ON public.ducklake_data_file;
CREATE POLICY ${prefix}_relative ON public.ducklake_data_file AS RESTRICTIVE
  FOR INSERT TO $role WITH CHECK (path_is_relative);
COMMIT;
SQL
}

gmail_ingest_rls_sql() {
  append_role_rls_sql "$CATALOG_GMAIL_INGEST_ROLE" gmail_ingest
}

# An append-only catalog role: `bootstrap_append_role <role> <prefix>
# <password var> <dsn var> <label> [extra SQL]`. The grants and the RLS above,
# then any extra SQL (run after the REVOKE ALL, so its grants stand). The
# password reaches psql on stdin, with the same no-log settings and redaction
# as the blocks above.
bootstrap_append_role() {
  local role="$1" prefix="$2" pw_var="$3" dsn_var="$4" label="$5" extra="${6:-}"
  local pw
  # `|| true`, as in bootstrap_catalog_role: the cell's env file has no line
  # for this role before its first `up`, and without the guard `set -e` ends
  # `up` here with no message (system_3 #14194, as #12113 was).
  pw="$({ grep "^$pw_var=" "$ENV_FILE" 2>/dev/null || true; } | cut -d= -f2-)"
  if [ -z "$pw" ] || [ "$pw" = "pending" ]; then
    pw="$(openssl rand -hex 24)"
    env_set "$pw_var" "$pw"
  fi
  local inserts updates t
  inserts="" updates=""
  for t in $GMAIL_INGEST_INSERT_TABLES; do inserts="${inserts:+$inserts, }public.$t"; done
  for t in $GMAIL_INGEST_UPDATE_TABLES; do updates="${updates:+$updates, }public.$t"; done

  local err rc=0
  err="$(catalog_psql 2>&1 >/dev/null <<SQL
SET log_min_error_statement TO panic;
SET log_statement TO 'none';
SET pg_stat_statements.track_utility TO off;
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '$role') THEN
    CREATE ROLE $role LOGIN;
  END IF;
END
\$\$;
ALTER ROLE $role WITH PASSWORD '$pw';
REVOKE ALL ON SCHEMA public FROM $role;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM $role;
GRANT CONNECT ON DATABASE lake_catalog_skeleton TO $role;
GRANT USAGE ON SCHEMA public TO $role;
DO \$\$
DECLARE t text;
BEGIN
  FOR t IN SELECT tablename FROM pg_catalog.pg_tables
           WHERE schemaname = 'public' AND tablename LIKE 'ducklake\_%' LOOP
    EXECUTE format('GRANT SELECT ON public.%I TO $role', t);
  END LOOP;
END
\$\$;
GRANT INSERT ON $inserts TO $role;
GRANT UPDATE ON $updates TO $role;
$extra
$(append_role_rls_sql "$role" "$prefix")
SQL
)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "refusing: the $label's catalog SQL failed (psql exit $rc); its error, password redacted:" >&2
    printf '%s\n' "${err//"$pw"/<redacted>}" >&2
    return 1
  fi

  env_set "$dsn_var" \
    "postgresql://$role:$pw@$CATALOG_CONTAINER:5432/lake_catalog_skeleton"
}

bootstrap_gmail_ingest_role() {
  bootstrap_append_role "$CATALOG_GMAIL_INGEST_ROLE" gmail_ingest \
    LAKE_CATALOG_GMAIL_INGEST_PASSWORD LAKE_CATALOG_GMAIL_INGEST_DSN "gmail holder"
}

# The keyed promoter's catalog role (system_3 #14736, #12389-C3-1; c95642 on
# #12389). Its catalog writes are a DuckLake append to asset_inventory and
# ingest_runs (`add_run`, `add_asset`), the Gmail holder's own, so it is the
# same append-only role with its own policies. That removes the residual
# security accepted in c76709 on #12234 ("can rewrite any DuckLake table's
# metadata"). Outside DuckLake it has lake_promoter_state alone, which the
# owner makes here: one row, the promoter's own account of itself for the
# Upload page (#14739, through explorer_ro) and the /health row (#14740).
# The waiting count is the promoter's own resolution of each upload's
# sensitivity, never staged_uploads.sensitivity, which is the manifest's
# declared value only. last_outcome admits one word (`ok`, `no_key`,
# `partial`, an exception's class name) and never a sentence: explorer_ro
# reads it, so error text, which can quote a manifest value or a row, must
# not fit there (security c95665 on #14736). The CHECK has to be in the
# CREATE: the table is IF NOT EXISTS, so a later one would need an ALTER.
CATALOG_PROMOTER_ROLE="lake_promoter"
promoter_state_sql() {
  cat <<SQL
CREATE TABLE IF NOT EXISTS public.lake_promoter_state (
  id boolean PRIMARY KEY DEFAULT true CHECK (id),
  key_loaded boolean NOT NULL,
  fingerprint_prefix text CHECK (fingerprint_prefix ~ '^[0-9a-f]{4}\$'),
  last_run_at timestamptz,
  last_outcome text CHECK (last_outcome ~ '^[A-Za-z_]{1,64}\$'),
  high_waiting integer CHECK (high_waiting >= 0),
  updated_at timestamptz NOT NULL
);
GRANT SELECT, INSERT, UPDATE ON public.lake_promoter_state TO $CATALOG_PROMOTER_ROLE;
GRANT SELECT ON public.lake_promoter_state TO $CATALOG_RO_ROLE;
SQL
}

# The keyed promoter's reach into the drive (system_3 #14179; security c97265
# on #14179): no table privilege, only EXECUTE on the two owner-defined
# functions that take and file the one upload being promoted. `up` makes the
# drive (bootstrap_drive) before this role, so the schema is there; on a
# catalog with no drive the block grants nothing, and the keyed run then
# refuses every upload as `drive_unreadable`, which fails closed.
promoter_drive_sql() {
  cat <<SQL
DO \$\$
BEGIN
  IF to_regnamespace('drive') IS NOT NULL THEN
    GRANT USAGE ON SCHEMA drive TO $CATALOG_PROMOTER_ROLE;
    GRANT EXECUTE ON FUNCTION drive.take_upload(text, text), drive.file_upload(text, text)
      TO $CATALOG_PROMOTER_ROLE;
  END IF;
END
\$\$;
SQL
}

bootstrap_promoter_role() {
  bootstrap_append_role "$CATALOG_PROMOTER_ROLE" lake_promoter \
    LAKE_CATALOG_PROMOTER_PASSWORD LAKE_CATALOG_PROMOTER_DSN "keyed promoter" \
    "$(promoter_state_sql; promoter_drive_sql)"
}

# The explorer drive's records and its role (system_3 #14178; security c89672
# on #14088, C1.1 and C1.2). scripts/lake/drive.sql makes the schema, its
# tables and the limits that hold in the database (C3.2), as ducklake, in one
# transaction, so no role the explorer holds owns any of it. Then the role:
# created if missing, its password set over psql's stdin with the same no-log
# settings and redaction as the blocks above, and every grant re-asserted
# after a REVOKE ALL, so a run puts back what an earlier one may have widened.
bootstrap_drive() {
  local pw err rc=0
  err="$(catalog_psql -1 2>&1 >/dev/null <"$SRC_DIR/scripts/lake/drive.sql")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "refusing: the drive's schema SQL failed (psql exit $rc):" >&2
    printf '%s\n' "$err" >&2
    return 1
  fi

  pw="$({ grep '^LAKE_CATALOG_DRIVE_PASSWORD=' "$ENV_FILE" 2>/dev/null || true; } | cut -d= -f2-)"
  if [ -z "$pw" ] || [ "$pw" = "pending" ]; then
    pw="$(openssl rand -hex 24)"
    env_set LAKE_CATALOG_DRIVE_PASSWORD "$pw"
  fi

  rc=0
  err="$(catalog_psql 2>&1 >/dev/null <<SQL
SET log_min_error_statement TO panic;
SET log_statement TO 'none';
SET pg_stat_statements.track_utility TO off;
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '$CATALOG_DRIVE_ROLE') THEN
    CREATE ROLE $CATALOG_DRIVE_ROLE LOGIN;
  END IF;
END
\$\$;
ALTER ROLE $CATALOG_DRIVE_ROLE WITH PASSWORD '$pw' NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
REVOKE ALL ON SCHEMA public FROM $CATALOG_DRIVE_ROLE;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM $CATALOG_DRIVE_ROLE;
REVOKE ALL ON SCHEMA drive FROM $CATALOG_DRIVE_ROLE;
REVOKE ALL ON ALL TABLES IN SCHEMA drive FROM $CATALOG_DRIVE_ROLE;
GRANT CONNECT ON DATABASE lake_catalog_skeleton TO $CATALOG_DRIVE_ROLE;
GRANT USAGE ON SCHEMA drive TO $CATALOG_DRIVE_ROLE;
GRANT SELECT, INSERT, UPDATE ON drive.buckets, drive.items TO $CATALOG_DRIVE_ROLE;
GRANT INSERT ON drive.events TO $CATALOG_DRIVE_ROLE;
SQL
)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "refusing: the drive role's catalog SQL failed (psql exit $rc); its error, password redacted:" >&2
    printf '%s\n' "${err//"$pw"/<redacted>}" >&2
    return 1
  fi

  env_set LAKE_CATALOG_DRIVE_DSN \
    "postgresql://$CATALOG_DRIVE_ROLE:$pw@$CATALOG_CONTAINER:5432/lake_catalog_skeleton"
}

# The write-denial proof lives in lake_skeleton_verify.py, not here.
#
# It belongs with the other acceptance checks because that is what it is: the
# claim "the explorer holds a read-only key" is exactly as strong as the
# attempt to write with it. Putting it there also keeps it on the stack's own
# client image — an earlier draft of this ran `amazon/aws-cli` via `docker run`,
# which adds a ~400MB pull to the bootstrap of a deliberately disposable
# skeleton, over a link the standing constraints call slow and lossy.
#
# Run it with: scripts/lake-skeleton.sh verify

# Layer-1 (LUKS) claim, per data directory (#4273-B1, #4525 from #4301 F7).
#
# Resolved FROM THE PATH — `findmnt -T`, which answers "what device is this
# directory actually on" — not from the hardcoded three-name ceremony list in
# scripts/luks-layer1/postcheck.sh, which answers a different question ("are
# scratch_crypt/lake_crypt/data_crypt mapped"). Those coincide for the real
# lake but never for this skeleton, whose root is deliberately plain scratch
# (§11.0): the postcheck list has no entry for it at all, so asking it here
# would silently report nothing rather than the true answer.
#
# Two things #4301 F7 found and this now does:
#   * one directory is not the lake. garage/data, garage/meta and catalog are
#     three separate compose bind mounts and can sit on three different
#     volumes; a verdict resolved from $ROOT alone would call all three
#     encrypted the day only the root is. layer1_check_all resolves each.
#   * `lsblk -no TYPE <dev>` names the device itself, so LUKS beneath LVM
#     (a `lvm` LV on a `crypt` PV — the real lake's ceremony shape) read as
#     NOT ENGAGED. `lsblk -s` walks the dependency chain upward; dm-crypt
#     anywhere in it is an engaged layer 1 for the bytes on top.
#
# layer1_check prints one PASS/FAIL/SKIP line and returns 0 (engaged), 1
# (resolution failed) or 2 (resolved but no dm-crypt in the chain) — SKIP, not
# FAIL, because an unencrypted scratch volume is not a bug in this script, but
# the caller must still keep it out of a green verdict (mirrors check 5's
# SKIP-is-never-green rule in lake_verify_at_rest.py).
layer1_check() {
  local target="$1" source chain
  source="$(findmnt -T "$target" -no SOURCE 2>/dev/null || true)"
  if [ -z "$source" ]; then
    echo "  [FAIL] layer 1: cannot resolve the device backing $target"
    return 1
  fi
  # The device and everything beneath it, top-down (e.g. "lvm crypt part disk").
  chain="$(lsblk -sno TYPE "$source" 2>/dev/null | tr '\n' ' ' | sed 's/ *$//' || true)"
  chain="${chain:-unknown}"
  case " $chain " in
    *" crypt "*)
      echo "  [PASS] layer 1: $target is backed by $source [$chain] — dm-crypt engaged in the chain"
      return 0
      ;;
  esac
  echo "  [SKIP] layer 1: $target is backed by $source [$chain], no dm-crypt in the chain — NOT ENGAGED." \
       "Layer 2 over an unlocked, unencrypted volume is a weaker claim than it appears (#4273)."
  return 2
}

# The directories the lake's bytes actually land in — the compose file's three
# data bind mounts. Kept as one list so the check and the compose file are
# read together when either changes. garage/data is DATA_DIR, which since
# #12472 may be outside ROOT.
LAYER1_DATA_DIRS=(garage/data garage/meta catalog)

# Resolve layer 1 for every data directory; return the WORST result: 1 if any
# directory failed to resolve or does not exist, else 2 if any is not
# encrypted, else 0. Three PASS lines are the claim; anything less is not.
# $1 ROOT; $2 the data directory, default $1/garage/data.
layer1_check_all() {
  local root="$1" data="${2:-$1/garage/data}" rel dir rc worst=0 engaged=0
  for rel in "${LAYER1_DATA_DIRS[@]}"; do
    dir="$root/$rel"
    [ "$rel" = "garage/data" ] && dir="$data"
    if [ ! -d "$dir" ]; then
      echo "  [FAIL] layer 1: $dir does not exist — the stack has not been bootstrapped, nothing to resolve"
      worst=1
      continue
    fi
    rc=0
    layer1_check "$dir" || rc=$?
    case "$rc" in
      0) engaged=$((engaged + 1)) ;;
      1) worst=1 ;;
      2) [ "$worst" -eq 0 ] && worst=2 ;;
    esac
  done
  echo "  layer 1: $engaged of ${#LAYER1_DATA_DIRS[@]} data directories on dm-crypt"
  return "$worst"
}

# The explorer does not read $ENV_FILE. docker-compose.yml's explorer-api
# takes its lake credentials from the deploy checkout's .env, and nothing
# carried a rebuild's fresh ones across. After the 2026-10-25 rebuild the
# explorer authenticated with the previous set for three days, and it logged
# the stale catalog password on every attempt (system_3 #9074).
DEPLOY_ENV_FILE="${ASPIRANT_DEPLOY_ENV_FILE:-$SRC_DIR/.env}"

# <deploy .env key>=<skeleton env key>
EXPLORER_ENV_MAP=(
  "EXPLORER_S3_ACCESS_KEY=EXPLORER_S3_ACCESS_KEY"
  "EXPLORER_S3_SECRET_KEY=EXPLORER_S3_SECRET_KEY"
  "LAKE_CATALOG_DSN=LAKE_CATALOG_RO_DSN"
  "LAKE_S3_LANDING_BUCKET=LAKE_S3_LANDING_BUCKET"
  "LAKE_S3_RAW_BUCKET=LAKE_S3_RAW_BUCKET"
  "LAKE_S3_STAGING_LAYER_BUCKET=LAKE_S3_STAGING_LAYER_BUCKET"
  "LAKE_S3_INTERMEDIATE_BUCKET=LAKE_S3_INTERMEDIATE_BUCKET"
  "LAKE_S3_CURATED_BUCKET=LAKE_S3_CURATED_BUCKET"
  "EXPLORER_S3_STAGING_ACCESS_KEY=EXPLORER_S3_STAGING_ACCESS_KEY"
  "EXPLORER_S3_STAGING_SECRET_KEY=EXPLORER_S3_STAGING_SECRET_KEY"
  "LAKE_DRIVE_DSN=LAKE_CATALOG_DRIVE_DSN"
)

env_get() {
  { grep "^$2=" "$1" 2>/dev/null || true; } | tail -n 1 | cut -d= -f2-
}

# Reports per key and never prints a value. Returns 1 on any drift.
explorer_env_check() {
  local pair dkey skey want got rc=0
  for pair in "${EXPLORER_ENV_MAP[@]}"; do
    dkey="${pair%%=*}"
    skey="${pair#*=}"
    want="$(env_get "$ENV_FILE" "$skey")"
    got="$(env_get "$DEPLOY_ENV_FILE" "$dkey")"
    if [ -z "$want" ] || [ "$want" = "pending" ]; then
      echo "  [FAIL] $skey is not issued in $ENV_FILE"
      rc=1
    elif [ "$got" = "$want" ]; then
      echo "  [ok]   $dkey matches $skey"
    elif [ -z "$got" ]; then
      echo "  [FAIL] $dkey is missing from $DEPLOY_ENV_FILE"
      rc=1
    else
      echo "  [FAIL] $dkey in $DEPLOY_ENV_FILE differs from $skey"
      rc=1
    fi
  done
  return "$rc"
}

# Copies every EXPLORER_ENV_MAP entry or none. The backup goes under $ROOT, on the scratch volume
# beside the skeleton env, rather than as an untracked secret in the checkout.
explorer_env_sync() {
  local pair dkey skey value backup
  if [ ! -f "$DEPLOY_ENV_FILE" ]; then
    echo "refusing: $DEPLOY_ENV_FILE does not exist" >&2
    return 1
  fi
  for pair in "${EXPLORER_ENV_MAP[@]}"; do
    skey="${pair#*=}"
    value="$(env_get "$ENV_FILE" "$skey")"
    if [ -z "$value" ] || [ "$value" = "pending" ]; then
      echo "refusing: $skey is not issued in $ENV_FILE; run 'up' first" >&2
      return 1
    fi
    # Checked here as well as in env_set, so a refusal comes before any write.
    case "$value" in
      *'|'* | *'&'* | *'\'*)
        echo "refusing: $skey contains | & or \\, which env_set cannot write safely" >&2
        return 1
        ;;
    esac
  done
  # The backup holds every service's secrets, not just the mapped ones. Create it
  # 600 from the start, rather than cp-then-chmod (which leaves it at the
  # source's mode in between). It exists only while the sync is in flight
  # (system_3 #11381, security c69938 on #11368): a standing copy is a second
  # home for every served secret, and after a rotation it holds the old values.
  # It is deleted once the check below passes, and kept only to recover from a
  # sync that failed part way.
  backup="$ROOT/deploy-env.bak-$(date -u +%Y%m%dT%H%M%SZ)"
  rm -f "$ROOT"/deploy-env.bak-*
  install -m 600 "$DEPLOY_ENV_FILE" "$backup"
  local skeleton_env="$ENV_FILE"
  for pair in "${EXPLORER_ENV_MAP[@]}"; do
    dkey="${pair%%=*}"
    skey="${pair#*=}"
    value="$(env_get "$skeleton_env" "$skey")"
    if ! ENV_FILE="$DEPLOY_ENV_FILE" env_set "$dkey" "$value"; then
      echo "sync failed at $dkey; the previous $DEPLOY_ENV_FILE is at $backup (mode 600)." >&2
      echo "Restore it with: install -m 600 $backup $DEPLOY_ENV_FILE" >&2
      return 1
    fi
  done
  # The deploy .env was found at 644 (security review, #9074 c55779).
  chmod 600 "$DEPLOY_ENV_FILE"
  if ! explorer_env_check > /dev/null; then
    echo "sync wrote $DEPLOY_ENV_FILE but its check fails; the previous copy is kept at $backup" >&2
    return 1
  fi
  rm -f -- "$backup"
  echo "explorer credentials copied into $DEPLOY_ENV_FILE; the check passes and the backup is deleted"
  echo "next: recreate explorer-api (explorer-decrypt-up if it decrypts; see docs/LAKE_SKELETON.md)"
}

# --- destroy's guard (system_3 #12471, child 2 of #11565) -------------------
#
# `destroy` used to `sudo rm -rf "$ROOT"` unconditionally. Written for a
# throwaway skeleton, it would now delete the lake's real data. It refuses
# unless BOTH hold:
#
# 1. The path is the skeleton's own. ROOT is resolved first (a symlink cannot
#    point the delete elsewhere), must be at least two levels deep (never `/`
#    or a mount root such as /scratch or /lake), must not be on /data, and
#    may hold nothing but what this script creates. A directory holding
#    anything else is not the skeleton's, whatever the confirmation says.
# 2. The data is disposable: the skeleton is empty (nothing in garage/data or
#    catalog), or it carries the fixtures-only marker, or the operator names
#    the resolved path in LAKE_SKELETON_DESTROY_REAL_DATA. The variable must
#    equal the path exactly; "1" or "yes" is refused, so a habit cannot stand
#    in for reading what is about to be deleted.
#
# The marker is written by `up` only when ROOT did not exist before it, and
# removed before any verb that can bring real data runs (see
# drop_fixtures_marker_for_verb). Its absence fails closed: a skeleton that
# predates it, such as the one holding real data today, needs the
# confirmation.
FIXTURES_MARKER=".fixtures-only"
DESTROY_CONFIRM_VAR="LAKE_SKELETON_DESTROY_REAL_DATA"

# Prints the resolved ROOT on stdout and returns 0 when destroy may delete it;
# prints why on stderr and returns 1 when it may not.
#
# 3. (system_3 #12472) Garage's blocks are inside ROOT. destroy deletes ROOT
#    and nothing else, so with the blocks in a DATA_DIR outside it, such as
#    /data/lake-skeleton/garage-data, it refuses: its /data stop then holds
#    for every path it could delete.
destroy_check() {
  local root entry name depth data
  root="$(realpath -m -- "$ROOT")" || { echo "refusing: cannot resolve $ROOT" >&2; return 1; }
  case "$root" in
    /data|/data/*)
      echo "refusing: $root is on the real lake's volume (§11.0)" >&2
      return 1
      ;;
  esac
  data="$(realpath -m -- "$DATA_DIR")" || { echo "refusing: cannot resolve $DATA_DIR" >&2; return 1; }
  if [ "$data" != "${root%/}/garage/data" ]; then
    echo "refusing: Garage's blocks are in $data, outside $root. destroy never" \
         "deletes a directory outside ROOT, so nothing was stopped or deleted (system_3 #12472)." >&2
    return 1
  fi
  depth="$(printf '%s' "$root" | tr -cd '/' | wc -c)"
  if [ "$root" = "/" ] || [ "$depth" -lt 2 ]; then
    echo "refusing: $root is not a skeleton directory (too near the filesystem root)" >&2
    return 1
  fi
  if [ ! -e "$root" ]; then
    printf '%s\n' "$root"
    return 0
  fi
  if [ ! -d "$root" ]; then
    echo "refusing: $root is not a directory" >&2
    return 1
  fi
  for entry in "$root"/* "$root"/.[!.]* "$root"/..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    name="${entry##*/}"
    case "$name" in
      catalog|config|garage|promote-spool|lake-skeleton.env|deploy-env.bak-*|"$FIXTURES_MARKER"|"$MOVE_MARKER"|"$LAYERS_MARKER"|"$LAYERS_RUN_DIR") ;;
      *)
        echo "refusing: $root holds '$name', which lake-skeleton.sh did not create;" \
             "this is not the skeleton's own directory, so nothing is deleted" >&2
        return 1
        ;;
    esac
  done
  if ! skeleton_holds_data "$root"; then
    printf '%s\n' "$root"
    return 0
  fi
  if [ -f "$root/$FIXTURES_MARKER" ]; then
    printf '%s\n' "$root"
    return 0
  fi
  if [ "${!DESTROY_CONFIRM_VAR:-}" = "$root" ]; then
    printf '%s\n' "$root"
    return 0
  fi
  echo "refusing: $root may hold real data (it holds data and no fixtures-only marker)." >&2
  echo "Nothing was stopped or deleted. To delete it anyway, rerun with" >&2
  echo "  $DESTROY_CONFIRM_VAR=$root" >&2
  echo "after making sure a copy exists (system_3 #11565)." >&2
  return 1
}

# Whether garage/data or catalog holds anything. A directory that cannot be
# listed counts as holding data: the check fails closed.
skeleton_holds_data() {
  local root="$1" dir found
  for dir in "$root/garage/data" "$root/catalog"; do
    [ -e "$dir" ] || continue
    found="$(find "$dir" -mindepth 1 -print -quit 2>/dev/null)" || return 0
    [ -n "$found" ] && return 0
  done
  return 1
}

# `up` on a ROOT that does not exist yet: the skeleton it creates holds only
# what this script puts there, until a real-data verb runs.
mark_fixtures_only_if_fresh() {
  local was_fresh="$1"
  if [ "$was_fresh" = "1" ]; then
    printf 'Written by lake-skeleton.sh up on a fresh root; removed by any verb that can bring real data (system_3 #12471).\n' \
      > "$ROOT/$FIXTURES_MARKER"
  fi
}

# Every verb not known to write only fixtures or nothing drops the marker
# BEFORE it runs, so a verb that fails half-way still leaves it dropped, and
# a verb added later drops it without an edit here.
drop_fixtures_marker_for_verb() {
  case "${1:-}" in
    ""|up|seed|verify|verify-at-rest|status|down|destroy|backup) ;;
    *) rm -f -- "$ROOT/$FIXTURES_MARKER" ;;
  esac
}

# --- move (system_3 #12472, step 3 of #11565) -------------------------------
#
# Moves the lake from its old tree to this run's ROOT and DATA_DIR. Run by
# hand, only in a stop window the operator has approved on #11565; nothing
# schedules it. In order:
#   1. refuses unless the old tree is a skeleton, the targets pass
#      data_dir_check, and each target is missing or empty;
#   2. takes the promotion lock, so no promotion run is half-way, and the
#      */5 fires skip until it ends;
#   3. stops the stack and checks that none of its containers still runs;
#   4. puts the in-progress marker in the new ROOT, which every other verb
#      refuses while it is there;
#   5. copies with rsync -aHAX --numeric-ids: the old tree but garage/data
#      to ROOT, and garage/data to DATA_DIR;
#   6. compares the old tree with the copy three ways: file count, byte
#      total, and a sha256 manifest of every file (with every symlink's
#      target). Any difference stops it here, with the stack down, the
#      marker in place, and the old tree as it was;
#   7. only on a match: points the copied env file at the new paths, removes
#      the marker, and starts garage and catalog.
# The old tree is never changed or deleted. LAKE_SKELETON_MOVE_FROM names
# another source (the tests use it); the default is $OLD_ROOT.

# A sorted manifest of a tree: "<sha256>  ./<path>" per regular file and
# "link ./<path> -> <target>" per symlink, paths relative to $1, with $2 put
# in front of every path. The move marker is left out. sudo, because Garage
# and Postgres write as their own users.
# Fails (pipefail) when any find or sha256sum does, so a tree that cannot be
# read can never produce a manifest that matches.
tree_manifest() {
  local dir="$1" prefix="${2:-}"
  (
    cd -- "$dir" &&
      { sudo find . -type f ! -path "./$MOVE_MARKER" -print0 | sort -z | sudo xargs -0r sha256sum; } &&
      { sudo find . -type l -printf 'link %p -> %l\n' | sort; }
  ) | sed "s#\./#./$prefix#" | LC_ALL=C sort -k2
}

# The byte total of the regular files under $1, the marker left out.
tree_bytes() {
  sudo find "$1" -type f ! -path "$1/$MOVE_MARKER" -printf '%s\n' | awk '{ t += $1 } END { print t + 0 }'
}

# 0 when $1 does not exist or is an empty directory, 1 when it holds
# something, 2 when this user cannot read enough of it to tell (system_3
# #13118). An unreadable target is never "missing" or "empty": `[ -e ]` is
# false for a path behind a directory this user cannot search, and a `find`
# that cannot open the directory prints nothing. Read that way, a target
# that holds data passes as empty, the copy lands on top of it, and only the
# compare in step 6 notices, after the stack is down. Not sudo: the move's
# refusals all come before any sudo or docker call.
missing_or_empty() {
  local err first
  if [ ! -e "$1" ]; then
    err="$(LC_ALL=C stat -- "$1" 2>&1 >/dev/null)" || true
    case "$err" in
      *"No such file or directory"*) return 0 ;;
    esac
    return 2
  fi
  [ -d "$1" ] || return 1
  first="$(find "$1" -mindepth 1 -print -quit)" || return 2
  [ -z "$first" ]
}

# Called as `move_lake || exit 1`, where bash ignores set -e, so every step
# that can fail checks its own status: a failed copy or env rewrite must never
# fall through to the start.
move_lake() {
  local from root data split=0 lock target rc running data_manifest
  local old_manifest new_manifest old_bytes new_bytes data_bytes old_files new_files
  from="$(realpath -m -- "${LAKE_SKELETON_MOVE_FROM:-$OLD_ROOT}")"
  root="$(realpath -m -- "$ROOT")"
  data="$(realpath -m -- "$DATA_DIR")"
  [ "$data" = "$root/garage/data" ] || split=1

  # 1. Refusals. Nothing is stopped or written before these pass.
  if [ ! -d "$from" ] || [ ! -f "$from/lake-skeleton.env" ] || [ ! -d "$from/garage/data" ]; then
    echo "refusing: $from is not a lake skeleton (no lake-skeleton.env or garage/data); nothing to move" >&2
    return 1
  fi
  case "$root/" in "$from"/*)
    echo "refusing: the new ROOT $root is the old tree $from or inside it" >&2; return 1 ;;
  esac
  case "$from/" in "$root"/*)
    echo "refusing: the old tree $from is inside the new ROOT $root" >&2; return 1 ;;
  esac
  case "$data/" in "$from"/*)
    echo "refusing: the new data directory $data is inside the old tree $from" >&2; return 1 ;;
  esac
  data_dir_check "$root" "$data" || return 1
  for target in "$root" "$data"; do
    rc=0
    missing_or_empty "$target" || rc=$?
    case "$rc" in
      0) ;;
      1)
        echo "refusing: $target already holds something; the move copies only into" \
             "a missing or empty directory, so nothing was stopped or copied" >&2
        return 1
        ;;
      *)
        echo "refusing: $target cannot be read, so it cannot be shown missing or empty;" \
             "nothing was stopped or copied" >&2
        return 1
        ;;
    esac
  done

  # 2. The promotion lock, as `promote` takes it.
  lock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/$PROMOTE_LOCK_NAME"
  exec 9>"$lock"
  if ! flock -w 600 9; then
    echo "refusing: $lock has been held for 10 minutes; a promotion run is still going" >&2
    return 1
  fi

  # 2b. The catalog lock (#14737), so a keyed run in flight ends before the
  # stop. `down` below stops the catalog, which ends the lock's session. With
  # the catalog not running, no promotion can commit, so there is no lock to
  # take: the one case this verb goes on without it.
  if catalog_running; then
    catalog_lock_take || return 1
  else
    echo "the catalog is not running, so no promotion can commit; no catalog lock to take"
  fi

  # 3. Stop the stack as it runs now, from the old tree's env file.
  echo "stopping the stack ($PROJECT)"
  LAKE_SKELETON_ROOT="$from" LAKE_SKELETON_DATA_DIR="$from/garage/data" \
    docker compose -p "$PROJECT" -f "$COMPOSE_FILE" --env-file "$from/lake-skeleton.env" down ||
    { echo "refusing: the stack did not stop; nothing was copied" >&2; return 1; }
  running="$(docker ps -q --filter "label=com.docker.compose.project=$PROJECT")" ||
    { echo "refusing: cannot list $PROJECT's containers; nothing was copied" >&2; return 1; }
  if [ -n "$running" ]; then
    echo "refusing: containers of $PROJECT still run after down; nothing was copied" >&2
    return 1
  fi

  # 4-5. Mark, then copy.
  sudo mkdir -p -- "$root" "$data" && sudo touch -- "$root/$MOVE_MARKER" ||
    { echo "refusing: cannot create $root and $data; nothing was copied, the stack is down" >&2; return 1; }
  echo "copying $from -> $root"
  if [ "$split" = "1" ]; then
    sudo rsync -aHAX --numeric-ids --exclude=/garage/data/ --exclude="/$MOVE_MARKER" -- "$from/" "$root/" ||
      { echo "refusing to start: the copy to $root failed; the stack is down, $from is as it was" >&2; return 1; }
    echo "copying $from/garage/data -> $data"
    sudo rsync -aHAX --numeric-ids -- "$from/garage/data/" "$data/" ||
      { echo "refusing to start: the copy to $data failed; the stack is down, $from is as it was" >&2; return 1; }
  else
    sudo rsync -aHAX --numeric-ids --exclude="/$MOVE_MARKER" -- "$from/" "$root/" ||
      { echo "refusing to start: the copy to $root failed; the stack is down, $from is as it was" >&2; return 1; }
  fi

  # 6. Compare.
  old_manifest="$(tree_manifest "$from")" && old_bytes="$(tree_bytes "$from")" &&
    new_manifest="$(tree_manifest "$root")" && new_bytes="$(tree_bytes "$root")" ||
    { echo "refusing to start: a tree could not be read for the compare; the stack is down" >&2; return 1; }
  if [ "$split" = "1" ]; then
    data_manifest="$(tree_manifest "$data" "garage/data/")" && data_bytes="$(tree_bytes "$data")" ||
      { echo "refusing to start: $data could not be read for the compare; the stack is down" >&2; return 1; }
    new_manifest="$(printf '%s\n%s\n' "$new_manifest" "$data_manifest" | grep -v '^$' | LC_ALL=C sort -k2)"
    new_bytes=$(( new_bytes + data_bytes ))
  fi
  old_files="$(printf '%s\n' "$old_manifest" | grep -vc '^link ' || true)"
  new_files="$(printf '%s\n' "$new_manifest" | grep -vc '^link ' || true)"
  echo "files: $old_files in the old tree, $new_files in the copy"
  echo "bytes: $old_bytes in the old tree, $new_bytes in the copy"
  if [ "$old_files" != "$new_files" ] || [ "$old_bytes" != "$new_bytes" ] || [ "$old_manifest" != "$new_manifest" ]; then
    echo "refusing to start: the copy differs from the old tree. The first differences:" >&2
    diff <(printf '%s\n' "$old_manifest") <(printf '%s\n' "$new_manifest") | head -n 20 >&2 || true
    echo "The stack is down, $from is as it was, and $root/$MOVE_MARKER blocks every verb" \
         "on the copy. To run the old tree again: LAKE_SKELETON_ROOT=$from $0 up" >&2
    return 1
  fi
  echo "sha256 manifest: every file matches"

  # 7. Point the copy at its new paths, unmark, start.
  env_set LAKE_SKELETON_ROOT "$root" && env_set LAKE_SKELETON_DATA_DIR "$data" ||
    { echo "refusing to start: cannot point $ENV_FILE at the new paths; the marker stays" >&2; return 1; }
  sudo rm -f -- "$root/$MOVE_MARKER" ||
    { echo "refusing to start: cannot remove $root/$MOVE_MARKER" >&2; return 1; }
  compose up -d garage catalog || { echo "the copy matched, but the stack did not start" >&2; return 1; }
  wait_healthy catalog || return 1
  wait_healthy garage || return 1
  echo "moved: the lake runs from $root, its blocks in $data. $from was left in place."
  echo "next: 'lake-skeleton.sh verify-at-rest', 'lake-skeleton.sh verify', and one Explorer page load."
}

# --- move-layers (system_3 #12991-A2) ----------------------------------------
#
# Moves a lake from the single-bucket layout into one bucket per layer. Run by
# hand, in a stop window the operator has approved; nothing schedules it.
# scripts/lake/move_layers.py does the moving; this verb fences it:
#   1. refuses unless the env file is in the old layout (LAKE_S3_BUCKET, no
#      raw bucket), or a marker says an earlier run did not finish;
#   2. takes the promotion lock, so no promotion is half-way and the */5
#      fires skip;
#   3. writes the marker, holding the old bucket names. From here every other
#      lake verb refuses (layout_check), the cron's list-staged included;
#   4. starts garage and the catalog, and creates the five buckets and their
#      grants with bootstrap_garage, which leaves the bucket names out of the
#      env file;
#   5. refuses while a lake writer runs: the duckdb client, the promoter, the
#      lister, the gmail linker, or explorer-api, which writes landing.
#      Checked after the marker, so a cron fire that started before it is
#      seen here;
#   6. runs move_layers.py: plan, copy, check every copy's sha256, then commit
#      the catalog in order. A mismatch stops before the catalog changes;
#   7. revokes every key's grant on the old buckets and proves none is left,
#      writes the five names into the env file, syncs the explorer's copy,
#      and moves the marker into the run directory as the record of the old
#      names, for the later removal verb;
#   8. runs `up` and `verify`.
# Each step is safe to run again, and a second run resumes from the move list.
# The old buckets are only read, and are kept.
#
# Called as `move_layers || exit 1`, where bash ignores set -e, so every step
# that can fail checks its own status.
LAKE_WRITER_SERVICES=(duckdb promoter-normal staging-lister gmail-linker)

# Prints the lake writers that run now, space separated; returns 2 when docker
# cannot be asked.
lake_writers_running() {
  local svc ids found=()
  for svc in "${LAKE_WRITER_SERVICES[@]}"; do
    ids="$(docker ps -q --filter "label=com.docker.compose.project=$PROJECT" \
                        --filter "label=com.docker.compose.service=$svc")" || return 2
    [ -z "$ids" ] || found+=("$svc")
  done
  # explorer-api is in the deploy's own compose project, whatever it is named.
  ids="$(docker ps -q --filter "label=com.docker.compose.service=explorer-api")" || return 2
  [ -z "$ids" ] || found+=("explorer-api")
  printf '%s' "${found[*]}"
}

# After the move, the old buckets keep the grants they had: the upload key
# would still write the old upload bucket, and the runner and read-only keys
# would still reach the old lake (security, #13785 on system_3 #12991). Once
# every copy is checked and the catalog committed, no key needs them; a
# resumed run reads only the new copies. So every key the bootstrap issues
# loses read, write and owner on each old bucket, and `bucket info` must then
# list no key at all on it. The buckets themselves are kept, for the removal
# verb after #12991-V1. Measured on Garage v2.3.0 (2026-12-09): a deny on a
# grant the key never held returns 0, so a non-zero deny is a real failure,
# and `bucket info` lists only keys that still hold a permission.
old_buckets_revoke() {
  local b k info left
  for b in "$@"; do
    for k in "$KEY_NAME" "$RO_KEY_NAME" "$STAGING_KEY_NAME" "$LISTER_KEY_NAME"; do
      garage_cli bucket deny --read --write --owner "$b" --key "$k" >/dev/null ||
        { echo "refusing: cannot revoke $k on the old bucket $b" >&2; return 1; }
    done
    info="$(garage_cli bucket info "$b" 2>/dev/null)" ||
      { echo "refusing: cannot read the grants on the old bucket $b" >&2; return 1; }
    if ! grep -qx '==== KEYS FOR THIS BUCKET ====' <<<"$info"; then
      echo "refusing: 'garage bucket info $b' printed no key section, so its grants cannot be shown empty" >&2
      return 1
    fi
    left="$(sed -n '/^==== KEYS FOR THIS BUCKET ====$/,$p' <<<"$info" | sed '1,2d' | grep -v '^[[:space:]]*$' || true)"
    if [ -n "$left" ]; then
      echo "refusing: a key still holds a grant on the old bucket $b:" >&2
      printf '  %s\n' "$left" >&2
      echo "Deny it with 'garage bucket deny --read --write --owner $b --key <key>'," \
           "then run ${OLD_BUCKETS_RERUN:-move-layers} again." >&2
      return 1
    fi
    echo "old bucket $b: no key holds a grant on it"
  done
}

move_layers() {
  local marker="$ROOT/$LAYERS_MARKER" run_dir="$ROOT/$LAYERS_RUN_DIR"
  local old_bucket old_landing lock running created=0 rc b

  # 1. Refusals. Nothing is started or written before these pass.
  if [ ! -f "$ENV_FILE" ]; then
    echo "refusing: $ENV_FILE does not exist; there is no lake to move" >&2
    return 1
  fi
  if [ -f "$marker" ]; then
    old_bucket="$(env_file_value "$marker" MOVE_OLD_BUCKET)"
    old_landing="$(env_file_value "$marker" MOVE_OLD_LANDING_BUCKET)"
    if [ -z "$old_bucket" ] || [ -z "$old_landing" ]; then
      echo "refusing: $marker does not name both old buckets; it was not written by this verb" >&2
      return 1
    fi
    echo "resuming the move recorded in $marker"
  else
    old_bucket="$(env_file_value "$ENV_FILE" LAKE_S3_BUCKET)"
    old_landing="$(env_file_value "$ENV_FILE" LAKE_S3_STAGING_BUCKET)"
    if [ -z "$old_bucket" ] || [ -n "$(env_file_value "$ENV_FILE" LAKE_S3_RAW_BUCKET)" ]; then
      echo "refusing: $ENV_FILE is not in the single-bucket layout (it names no" \
           "LAKE_S3_BUCKET, or already names a raw bucket); there is nothing to move" >&2
      return 1
    fi
    if [ -z "$old_landing" ]; then
      echo "refusing: $ENV_FILE names no LAKE_S3_STAGING_BUCKET, so the waiting uploads" \
           "cannot be found; nothing was moved" >&2
      return 1
    fi
  fi
  if [ "$old_bucket" = "$old_landing" ]; then
    echo "refusing: the old lake bucket and the old upload bucket are both '$old_bucket'" >&2
    return 1
  fi
  for b in "$LANDING_BUCKET" "${LAYER_BUCKETS[@]}"; do
    if [ "$b" = "$old_bucket" ] || [ "$b" = "$old_landing" ]; then
      echo "refusing: '$b' is an old bucket and is also named for a new layer;" \
           "the move copies out of the old buckets, never into them" >&2
      return 1
    fi
  done

  # 2. The promotion lock, as `promote` and `move` take it.
  lock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/$PROMOTE_LOCK_NAME"
  exec 9>"$lock"
  if ! flock -w 600 9; then
    echo "refusing: $lock has been held for 10 minutes; a promotion run is still going" >&2
    return 1
  fi

  # 3. The marker, before anything is started.
  if [ ! -f "$marker" ]; then
    mkdir -p -- "$run_dir" &&
      printf 'MOVE_OLD_BUCKET=%s\nMOVE_OLD_LANDING_BUCKET=%s\n' "$old_bucket" "$old_landing" > "$marker" ||
      { echo "refusing: cannot write $marker; nothing was moved" >&2; return 1; }
    created=1
  fi

  # 4. Garage and the catalog, the buckets and the grants.
  if ! { compose up -d garage catalog && wait_healthy catalog && wait_healthy garage &&
         bootstrap_garage; }; then
    echo "refusing: the stack did not start, or the buckets and grants could not be made;" \
         "nothing was copied. Run move-layers again." >&2
    return 1
  fi

  # 4b. The catalog lock (#14737), held to the end of this verb: the keyed
  # promoter cannot see the flock above, and must not commit mid-copy. A
  # refusal here is before any copy, so the marker this run wrote goes too.
  if ! catalog_lock_take; then
    [ "$created" = "1" ] && rm -f -- "$marker"
    return 1
  fi

  # 5. No writer may run while the lake is copied.
  rc=0
  running="$(lake_writers_running)" || rc=$?
  if [ "$rc" != "0" ] || [ -n "$running" ]; then
    if [ "$rc" != "0" ]; then
      echo "refusing: cannot list the running containers; nothing was copied" >&2
    else
      echo "refusing: these lake writers run: $running. Stop them, then run move-layers" \
           "again; nothing was copied" >&2
    fi
    # A marker this run wrote, before any copy, is taken back, so a refusal
    # here leaves the lake as it was.
    [ "$created" = "1" ] && rm -f -- "$marker"
    return 1
  fi

  # 6. The move. Its output names every step it commits.
  echo "moving: '$old_bucket' and '$old_landing' -> '$LANDING_BUCKET', '$RAW_BUCKET'," \
       "'$STAGING_LAYER_BUCKET', '$INTERMEDIATE_BUCKET', '$CURATED_BUCKET'"
  if ! LAKE_S3_LANDING_BUCKET="$LANDING_BUCKET" LAKE_S3_RAW_BUCKET="$RAW_BUCKET" \
       LAKE_S3_STAGING_LAYER_BUCKET="$STAGING_LAYER_BUCKET" \
       LAKE_S3_INTERMEDIATE_BUCKET="$INTERMEDIATE_BUCKET" LAKE_S3_CURATED_BUCKET="$CURATED_BUCKET" \
       compose --profile client run --rm \
         -e MOVE_OLD_BUCKET="$old_bucket" -e MOVE_OLD_LANDING_BUCKET="$old_landing" \
         -v "$run_dir:/move" \
         duckdb /work/lake/move_layers.py run --run-dir /move; then
    echo "the move stopped; $marker stays, so every other lake verb refuses." \
         "The env file still names the old buckets. Run move-layers again to resume." >&2
    return 1
  fi

  # 7. No key keeps a grant on the old buckets. Then the switch: the env
  # file names the layer buckets from here on.
  old_buckets_revoke "$old_bucket" "$old_landing" || return 1
  layout_env_write ||
    { echo "the lake is moved, but $ENV_FILE could not be written; run move-layers again" >&2; return 1; }
  if [ -f "$DEPLOY_ENV_FILE" ]; then
    explorer_env_sync ||
      { echo "the lake is moved, but the explorer's env sync failed; run move-layers again" >&2; return 1; }
  else
    echo "no $DEPLOY_ENV_FILE here; the explorer's env sync is skipped"
  fi
  mv -f -- "$marker" "$run_dir/moved-from.env" ||
    { echo "the lake is moved, but $marker could not be moved into $run_dir" >&2; return 1; }
  echo "moved: the env file names the layer buckets; the old names are kept in $run_dir/moved-from.env"
  echo "the old buckets '$old_bucket' and '$old_landing' are left in place"

  # 8. Start and verify.
  move_layers_start || return 1
  echo "next: start explorer-api again (the lake crons resume on their own), then deploy the explorer (#12991-A3)"
}

# `up`, then `verify`, each as its own run of this script, on the moved lake.
move_layers_start() {
  bash "${BASH_SOURCE[0]}" up && bash "${BASH_SOURCE[0]}" verify
}

# --- restore-rows (system_3 #12526) ------------------------------------------
#
# Puts a dataset's catalog rows back from an older catalog snapshot, with
# their raw files, after the layer move. Written for DS-2026-0001: a fixture
# reseed on 2026-11-02 dropped its six rows (#10513), and move-layers then
# moved only what live rows name, so its six files stayed in the old bucket,
# which no key may read since old_buckets_revoke. Run by hand:
#   lake-skeleton.sh restore-rows DS-2026-0001 10
# In order:
#   1. refuses unless the arguments have their shapes, the env file names the
#      layer buckets, and move-layers' record names the old bucket;
#   2. takes the promotion lock, starts Garage and the catalog, and refuses
#      while a lake writer runs;
#   3. grants the lake key READ on the old bucket, and from that moment an
#      EXIT trap takes it back, so a failure or Ctrl-C does not leave it;
#   4. runs scripts/lake/restore_rows.py in the client (plan, copy, check,
#      one catalog transaction; see its docstring), which needs no key;
#   5. takes the grant back with old_buckets_revoke, which proves no key
#      holds one, then says to run verify-at-rest.
# Nothing is deleted. Each step is safe to run again.
RESTORE_RUN_DIR="restore-rows"

restore_rows_revoke() {
  [ -n "${restore_granted_bucket:-}" ] || return 0
  if OLD_BUCKETS_RERUN="restore-rows" old_buckets_revoke "$restore_granted_bucket"; then
    restore_granted_bucket=""
    return 0
  fi
  echo "WARNING: the lake key may still read the old bucket $restore_granted_bucket;" \
       "deny it by hand with 'garage bucket deny --read --write --owner" \
       "$restore_granted_bucket --key $KEY_NAME'" >&2
  return 1
}

restore_rows() {
  local dataset="${1:-}" version="${2:-}" moved="$ROOT/$LAYERS_RUN_DIR/moved-from.env"
  local old_bucket lock running rc b run_dir

  # 1. Refusals. Nothing is started, granted or written before these pass.
  if ! [[ "$dataset" =~ ^DS-[0-9]{4}-[0-9]{4}$ ]] || ! [[ "$version" =~ ^[1-9][0-9]*$ ]]; then
    echo "usage: lake-skeleton.sh restore-rows DATASET VERSION   (e.g. DS-2026-0001 10)" >&2
    return 1
  fi
  if [ ! -f "$ENV_FILE" ]; then
    echo "refusing: $ENV_FILE does not exist; there is no lake to restore into" >&2
    return 1
  fi
  if [ -z "$(env_file_value "$ENV_FILE" LAKE_S3_RAW_BUCKET)" ]; then
    echo "refusing: $ENV_FILE names no raw bucket; this verb restores into the layer" \
         "layout only, after move-layers" >&2
    return 1
  fi
  if [ ! -f "$moved" ]; then
    echo "refusing: $moved does not exist, so the old bucket is not known;" \
         "this verb is for a lake that move-layers has moved" >&2
    return 1
  fi
  old_bucket="$(env_file_value "$moved" MOVE_OLD_BUCKET)"
  if [ -z "$old_bucket" ]; then
    echo "refusing: $moved names no MOVE_OLD_BUCKET" >&2
    return 1
  fi
  for b in "$LANDING_BUCKET" "${LAYER_BUCKETS[@]}"; do
    if [ "$b" = "$old_bucket" ]; then
      echo "refusing: the old bucket '$old_bucket' is also named for a layer" >&2
      return 1
    fi
  done

  # 2. The promotion lock, as `promote` and `move-layers` take it; then the
  # stack; then no writer may run.
  lock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/$PROMOTE_LOCK_NAME"
  exec 9>"$lock"
  if ! flock -w 600 9; then
    echo "refusing: $lock has been held for 10 minutes; a promotion run is still going" >&2
    return 1
  fi
  if ! { compose up -d garage catalog && wait_healthy catalog && wait_healthy garage &&
         bootstrap_garage; }; then
    echo "refusing: the stack did not start, or the buckets and grants could not be made;" \
         "nothing was granted or copied" >&2
    return 1
  fi
  # The catalog lock (#14737), held to the end of this verb: the keyed
  # promoter cannot see the flock above, and must not commit mid-restore.
  catalog_lock_take || return 1
  rc=0
  running="$(lake_writers_running)" || rc=$?
  if [ "$rc" != "0" ] || [ -n "$running" ]; then
    if [ "$rc" != "0" ]; then
      echo "refusing: cannot list the running containers; nothing was granted or copied" >&2
    else
      echo "refusing: these lake writers run: $running. Stop them, then run restore-rows" \
           "again; nothing was granted or copied" >&2
    fi
    return 1
  fi

  # 3. The grant, for this run only. The trap is set before the grant, so
  # even a grant that half-applied is taken back.
  run_dir="$ROOT/$RESTORE_RUN_DIR/$dataset-v$version"
  mkdir -p -- "$run_dir" || { echo "refusing: cannot make $run_dir" >&2; return 1; }
  restore_granted_bucket="$old_bucket"
  trap 'restore_rows_revoke; _cleanup_kek_file' EXIT
  trap 'restore_rows_revoke; _cleanup_kek_file; exit 130' INT TERM
  if ! garage_cli bucket allow --read "$old_bucket" --key "$KEY_NAME" >/dev/null; then
    echo "refusing: cannot grant $KEY_NAME read on $old_bucket; nothing was copied" >&2
    restore_rows_revoke
    return 1
  fi
  echo "granted: $KEY_NAME may read the old bucket '$old_bucket' until this run ends"

  # 4. The restore. Its output names every step and the row counts.
  rc=0
  compose --profile client run --rm \
    -e RESTORE_OLD_BUCKET="$old_bucket" -v "$run_dir:/restore" \
    duckdb /work/lake/restore_rows.py run --dataset "$dataset" --version "$version" \
      --run-dir /restore || rc=$?

  # 5. The grant back, proven gone, whatever the restore did.
  if ! restore_rows_revoke; then
    return 1
  fi
  trap '_cleanup_kek_file' EXIT
  trap '_cleanup_kek_file; exit 130' INT TERM
  if [ "$rc" != "0" ]; then
    echo "the restore stopped (exit $rc); its output says what is unchanged." \
         "Run restore-rows again to resume." >&2
    return 1
  fi
  echo "next: 'lake-skeleton.sh verify-at-rest'"
}

# --- remove-old-buckets (system_3 #13808) -------------------------------------
#
# Deletes the two old lake buckets, once move-layers has moved a lake and
# every waiting upload it left behind is accounted for. The old upload
# bucket can still hold a `sensitivity=high` upload as plaintext (move-layers
# copies it out and keeps the original), so it is removed first. Run by hand:
#   lake-skeleton.sh remove-old-buckets
# In order:
#   1. refuses unless move-layers' record ($ROOT/move-layers/moved-from.env)
#      names both old buckets, and neither is also a current layer bucket;
#   2. takes the promotion lock, starts garage and the catalog, and refuses
#      while a lake writer runs, as move-layers and restore-rows do;
#   3. refuses if `garage key list` names a key $REMOVER_KEY_NAME already, or
#      cannot be read: a previous run may have died before its trap ran;
#   4. creates that key, read and write on the two old buckets only, no
#      standing key ever touched, its secret in one 0600 file in a scratch
#      directory. From this moment an EXIT trap deletes the key by its id,
#      which takes every grant of it with it;
#   5. runs scripts/lake/remove_old_buckets.py in the client, which checks
#      every object in both old buckets against move-layers' and every
#      restore-rows run's record, and deletes nothing if either bucket holds
#      one the record does not clear. Only once both check clean does it
#      delete every object, the old upload bucket first;
#   6. the key deleted, proven gone (`garage key list` names no
#      $REMOVER_KEY_NAME), and `bucket info` on each old bucket lists no key;
#   7. the old upload bucket's unfinished uploads cleared, then the bucket
#      itself deleted and proven gone (`bucket info` fails and `bucket list`
#      does not name it); then the old lake bucket the same way;
#   8. $ROOT/move-layers/removed.env written, so a second run says so and
#      does nothing.
# There is no override for step 5's refusal: an operator who wants such an
# object gone deletes it by name, as a separate act.
REMOVER_KEY_NAME="lake-skeleton-remover"

# remover_keys_listed: the ids of every key named $REMOVER_KEY_NAME, one a
# line, from `garage key list`; 2 when the list cannot be read, so a failed
# list is never read as "no such key". By the list, not `key info NAME`:
# measured on Garage v2.3.0 (2027-01-01), key names are not unique (a second
# `key create` with a name in use succeeds), and `key info NAME` fails with
# "2 matching keys" once two share it, which would read as no key at all.
remover_keys_listed() {
  local list
  list="$(garage_cli key list 2>/dev/null)" || return 2
  grep -q '^ID[[:space:]]' <<<"$list" || return 2
  awk -v n="$REMOVER_KEY_NAME" '$1 ~ /^GK/ && $3 == n {print $1}' <<<"$list"
}

# Deletes the throwaway key by its id, then proves no key of that name is
# left (security c101180 conditions 2 and 4). Returns 1, and says so, when
# the delete fails or the list cannot show the key gone.
remove_old_buckets_revoke() {
  local left rc=0
  [ -n "${remover_key_id:-}" ] || return 0
  if garage_cli key delete --yes "$remover_key_id" >/dev/null 2>&1; then
    left="$(remover_keys_listed)" || rc=$?
    if [ "$rc" = "0" ] && [ -z "$left" ]; then
      remover_key_id=""
      return 0
    fi
  fi
  echo "WARNING: the throwaway key $REMOVER_KEY_NAME ($remover_key_id) may still exist;" \
       "delete it by hand with 'garage key delete --yes $remover_key_id', and check" \
       "'garage key list' names no $REMOVER_KEY_NAME" >&2
  return 1
}

# bucket_gone_check NAME: 0 only when Garage shows no trace of it at all
# (system_3 #13808 acceptance: "gone" means `bucket info` fails AND
# `bucket list` does not name it; an empty bucket that still exists is not
# gone).
bucket_gone_check() {
  local b="$1"
  if garage_cli bucket info "$b" >/dev/null 2>&1; then
    echo "refusing: $b still exists ('garage bucket info' succeeded)" >&2
    return 1
  fi
  if garage_cli bucket list 2>/dev/null | grep -qw -- "$b"; then
    echo "refusing: $b is still named in 'garage bucket list'" >&2
    return 1
  fi
  return 0
}

# remove_old_buckets_end SCRATCH: the scratch directory and the key gone,
# and the traps put back to the script's own. The traps are reset before
# every return once they are set: they close over $scratch, a local that
# stops existing once remove_old_buckets returns, and under `set -u` a trap
# left pointing at it would read an unbound variable.
remove_old_buckets_end() {
  local ok=0
  rm -rf -- "$1"
  remove_old_buckets_revoke || ok=1
  trap '_cleanup_kek_file' EXIT
  trap '_cleanup_kek_file; exit 130' INT TERM
  return "$ok"
}

remove_old_buckets() {
  local moved="$ROOT/$LAYERS_RUN_DIR/moved-from.env" removed="$ROOT/$LAYERS_RUN_DIR/removed.env"
  local old_bucket old_upload lock running rc b scratch created secret stale

  # 1. Refusals. Nothing is started, created or granted before these pass.
  if [ -f "$removed" ]; then
    echo "already removed: $removed says so" \
         "($(env_file_value "$removed" REMOVED_AT 2>/dev/null))" >&2
    return 0
  fi
  if [ ! -f "$moved" ]; then
    echo "refusing: $moved does not exist, so the old buckets are not known;" \
         "this verb is for a lake that move-layers has moved" >&2
    return 1
  fi
  old_bucket="$(env_file_value "$moved" MOVE_OLD_BUCKET)"
  old_upload="$(env_file_value "$moved" MOVE_OLD_LANDING_BUCKET)"
  if [ -z "$old_bucket" ] || [ -z "$old_upload" ]; then
    echo "refusing: $moved does not name both old buckets" >&2
    return 1
  fi
  for b in "$LANDING_BUCKET" "${LAYER_BUCKETS[@]}"; do
    if [ "$b" = "$old_bucket" ] || [ "$b" = "$old_upload" ]; then
      echo "refusing: '$b' is an old bucket and is also named for a current layer" >&2
      return 1
    fi
  done

  # 2. The promotion lock, then the stack, then the catalog lock, then no
  # writer may run, as restore-rows takes them.
  lock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/$PROMOTE_LOCK_NAME"
  exec 9>"$lock"
  if ! flock -w 600 9; then
    echo "refusing: $lock has been held for 10 minutes; a promotion run is still going" >&2
    return 1
  fi
  if ! { compose up -d garage catalog && wait_healthy catalog && wait_healthy garage &&
         bootstrap_garage; }; then
    echo "refusing: the stack did not start; nothing was created or deleted" >&2
    return 1
  fi
  catalog_lock_take || return 1
  rc=0
  running="$(lake_writers_running)" || rc=$?
  if [ "$rc" != "0" ] || [ -n "$running" ]; then
    if [ "$rc" != "0" ]; then
      echo "refusing: cannot list the running containers; nothing was created or deleted" >&2
    else
      echo "refusing: these lake writers run: $running. Stop them, then run remove-old-buckets" \
           "again; nothing was created or deleted" >&2
    fi
    return 1
  fi

  # 3. Refuse a stale remover key first (security c101180 condition 2): the
  # trap below cannot fire on SIGKILL, an OOM kill or a host crash.
  rc=0
  stale="$(remover_keys_listed)" || rc=$?
  if [ "$rc" != "0" ]; then
    echo "refusing: cannot read 'garage key list', so a stale $REMOVER_KEY_NAME cannot be" \
         "ruled out; nothing was created or granted" >&2
    return 1
  fi
  if [ -n "$stale" ]; then
    echo "refusing: a key named $REMOVER_KEY_NAME already exists; a previous run may have died" \
         "before its trap ran. Delete each by its id, then run remove-old-buckets again:" >&2
    printf '  garage key delete --yes %s\n' $stale >&2
    echo "Nothing was created or granted." >&2
    return 1
  fi

  # 4. The throwaway key, into a scratch directory the trap deletes. Its id
  # and secret are read once, from `key create`'s own output: the id names
  # this key and no other even if a second key took the name meanwhile. The
  # secret goes straight to one 0600 file and the variables are blanked
  # (security c101180 condition 1, as restore-test's capture). The trap is
  # set before the key exists, so it deletes even a half-granted key.
  scratch="$ROOT/$LAYERS_RUN_DIR/remove-scratch"
  rm -rf -- "$scratch"
  if ! ( umask 077; mkdir -p -- "$scratch" ); then
    echo "refusing: cannot make $scratch; nothing was created or granted" >&2
    return 1
  fi
  remover_key_id=""
  trap 'rm -rf -- "$scratch"; remove_old_buckets_revoke; _cleanup_kek_file' EXIT
  trap 'rm -rf -- "$scratch"; remove_old_buckets_revoke; _cleanup_kek_file; exit 130' INT TERM
  rc=0
  created="$(garage_cli key create "$REMOVER_KEY_NAME" 2>/dev/null)" || rc=$?
  remover_key_id="$(awk '/^Key ID:/ {print $3}' <<<"$created")"
  secret="$(awk '/^Secret key:/ {print $3}' <<<"$created")"
  created=""
  if [ "$rc" != "0" ] || [ -z "$remover_key_id" ] || [ -z "$secret" ]; then
    secret=""
    if [ -z "$remover_key_id" ]; then
      # A create that printed no id may still have made the key: find it by
      # name, now that no stale one can share it.
      remover_key_id="$(remover_keys_listed 2>/dev/null | head -n 1)"
    fi
    echo "refusing: cannot create $REMOVER_KEY_NAME or read its id and secret;" \
         "nothing was granted or deleted" >&2
    remove_old_buckets_end "$scratch"
    return 1
  fi
  # The redirect is inside the subshell: opened outside it, the file would
  # be made under the caller's umask, not 077.
  ( umask 077
    { printf 'LAKE_S3_ENDPOINT=garage:3900\nLAKE_S3_REGION=garage\n'
      printf 'AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\n' "$remover_key_id" "$secret"
    } >"$scratch/creds"
  )
  rc=$?
  secret=""
  if [ "$rc" != "0" ]; then
    echo "refusing: cannot write $scratch/creds; nothing was granted or deleted" >&2
    remove_old_buckets_end "$scratch"
    return 1
  fi

  # Read and write only, never --owner (security c101180 condition 3): the
  # key only has to delete objects, not the buckets themselves. Granted to
  # the id, not the name.
  if ! garage_cli bucket allow --read --write "$old_upload" --key "$remover_key_id" >/dev/null ||
     ! garage_cli bucket allow --read --write "$old_bucket" --key "$remover_key_id" >/dev/null; then
    echo "refusing: cannot grant $REMOVER_KEY_NAME on the old buckets; nothing was deleted" >&2
    remove_old_buckets_end "$scratch"
    return 1
  fi
  echo "granted: $REMOVER_KEY_NAME may read and write the old buckets '$old_upload' and" \
       "'$old_bucket' until this run ends"

  # 5. The check, then the delete, in the client. The secret reaches it as
  # the one 0600 file, mounted read-only and read in-process, never through
  # the container's environment or an argv (as lake_restore_compare.py's
  # CREDS_PATH); the container is --rm.
  rc=0
  compose --profile client run --rm \
    -v "$scratch/creds:/secrets/creds:ro" \
    -v "$ROOT/$LAYERS_RUN_DIR:/records/$LAYERS_RUN_DIR:ro" \
    -v "$ROOT/$RESTORE_RUN_DIR:/records/$RESTORE_RUN_DIR:ro" \
    duckdb /work/lake/remove_old_buckets.py run \
      --old-bucket "$old_bucket" --old-upload-bucket "$old_upload" --run-dir /records \
      || rc=$?

  # 6. The key deleted by its id and proven gone, whatever the script did;
  # then `bucket info` on each old bucket must list no key at all, the
  # standing keys' grants re-denied first (move-layers took them; a deny on a
  # grant not held returns 0 on v2.3.0).
  remove_old_buckets_end "$scratch" || return 1
  OLD_BUCKETS_RERUN=remove-old-buckets old_buckets_revoke "$old_upload" "$old_bucket" || return 1
  if [ "$rc" != "0" ]; then
    echo "the check or the delete stopped (exit $rc); its output says what is unchanged." \
         "Run remove-old-buckets again to resume." >&2
    return 1
  fi

  # 7. The upload bucket first (security c87640 on #13785), then the lake
  # bucket, each proven gone before the next starts.
  for b in "$old_upload" "$old_bucket"; do
    if ! garage_cli bucket cleanup-incomplete-uploads --older-than 1s "$b" >/dev/null; then
      echo "refusing: cannot clear unfinished uploads in $b; it is not deleted" >&2
      return 1
    fi
    if ! garage_cli bucket delete --yes "$b" >/dev/null; then
      echo "refusing: cannot delete $b" >&2
      return 1
    fi
    bucket_gone_check "$b" || return 1
    echo "removed: $b is gone"
  done

  printf 'REMOVED_OLD_BUCKET=%s\nREMOVED_OLD_LANDING_BUCKET=%s\nREMOVED_AT=%s\n' \
    "$old_bucket" "$old_upload" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$removed" ||
    { echo "both buckets are gone, but $removed could not be written" >&2; return 1; }
  echo "done: '$old_upload' and '$old_bucket' no longer exist; recorded in $removed"
}

# path_within A B: 0 if A is B or lies under it, after resolving both.
path_within() {
  local a b
  a="$(realpath -m -- "$1")"
  b="$(realpath -m -- "$2")"
  [ "$b" = / ] && return 0
  case "$a/" in "$b"/*) return 0 ;; esac
  return 1
}

# name_check VERB [SUBVERB]: what a copy of the skeleton (LAKE_SKELETON_NAME
# set to anything but the default) may not do (system_3 #14078; security c87876
# and aspirant_engineer c87881, c89576 on #13793). It runs before every other
# check, the lock and the KEK, so a refusal has touched nothing.
#   * The name goes into container names and DSN hosts, so it must be a plain
#     lowercase name.
#   * A copy needs its own LAKE_SKELETON_ROOT. The default root is the live
#     lake's, and so is the default data dir: a copy's Postgres and Garage
#     would open the live data. A root or data dir that is the live one, lies
#     inside it, or contains it is refused (`destroy` deletes ROOT).
#   * Verbs that act on the live deploy, not on $PROJECT, are refused:
#       explorer-env sync    writes DEPLOY_ENV_FILE, by default the deploy's .env
#       explorer-decrypt-up  runs `docker compose --profile explorer` in the deploy
#       lake-key-load        hands the key to the deploy's explorer-api
#       move-layers          calls explorer_env_sync
#       backup               the live backup password, repositories and lock
#       move                 its default source is the live lake's old root
#       gmail-holder-up      the deploy's Gmail holder: its mounts are the
#                            deploy's, not the copy's (system_3 #15267)
#     The rotations act through the catalog container and $ENV_FILE, so they
#     follow the name. restore-rows refuses by itself under a copy, because
#     lake_writers_running sees the deploy's explorer-api.
name_check() {
  local verb="${1:-}" sub="${2:-}"
  if ! [[ "$SKELETON_NAME" =~ ^[a-z][a-z0-9-]{0,30}$ ]]; then
    echo "refusing: LAKE_SKELETON_NAME=$SKELETON_NAME is not a name; use" \
         "lowercase letters, digits and '-', starting with a letter, at most 31" >&2
    return 1
  fi
  [ "$NAME_IS_DEFAULT" = 1 ] && return 0
  if [ "$ROOT_IS_DEFAULT" = 1 ]; then
    echo "refusing: LAKE_SKELETON_NAME=$SKELETON_NAME names a copy, but" \
         "LAKE_SKELETON_ROOT is unset, so the root would be the live lake's ($LIVE_ROOT)" >&2
    return 1
  fi
  if path_within "$ROOT" "$LIVE_ROOT" || path_within "$LIVE_ROOT" "$ROOT"; then
    echo "refusing: a copy's LAKE_SKELETON_ROOT=$ROOT is, holds or lies in the" \
         "live lake's root ($LIVE_ROOT)" >&2
    return 1
  fi
  if path_within "$DATA_DIR" "$LIVE_DATA_DIR" || path_within "$LIVE_DATA_DIR" "$DATA_DIR"; then
    echo "refusing: a copy's data dir $DATA_DIR is, holds or lies in the live" \
         "lake's Garage data ($LIVE_DATA_DIR)" >&2
    return 1
  fi
  case "$verb $sub" in
    "explorer-env sync"|"explorer-decrypt-up "*|"lake-key-load "*|"move-layers "*|"backup "*|"restore-test "*|"move "*|"gmail-holder-up "*)
      echo "refusing: '$verb${sub:+ $sub}' acts on the live deploy, not on" \
           "$PROJECT; a copy (LAKE_SKELETON_NAME=$SKELETON_NAME) may not run it" >&2
      return 1
      ;;
  esac
  return 0
}

# Test-mode escape hatch: source this file with ASPIRANT_LAKE_SKELETON_LIB=1 to
# get the pure helpers without dispatching a verb. Mirrors the same hatch in
# auto-pull.sh so the two test suites read alike.
if [ "${ASPIRANT_LAKE_SKELETON_LIB:-0}" = "1" ]; then
  return 0 2>/dev/null || true
fi

# A copy's limits first (name_check above), then placement: a misplaced run
# stops before it takes the lock or the KEK.
name_check "${1:-}" "${2:-}" || exit 1
case "${1:-}" in
  ""|move) ;;
  *) placement_check || exit 1 ;;
esac
case "${1:-}" in
  ""|move|move-layers|status|down|destroy) ;;
  *) layout_check || exit 1 ;;
esac

# The promotion lock (system_3 #12233; security c80736 C1 and C4 on #12233).
# One promotion run at a time, whichever mode. Taken here, ABOVE
# `stage_real_kek`, so a keyed run that waits for a cron fire to end waits with
# no key staged to tmpfs. Held on fd 9 for the rest of this shell, and the
# `docker compose` child inherits it, so it is not released while the run is
# still going. On the runtime tmpfs, so a reboot leaves no stale lock.
#   --normal-only  clears every KEK variable first, so nothing is staged even
#                  if the cron's environment carried a key. A fire that finds
#                  the lock held prints one line and exits 0: the run holding
#                  it is doing the work.
#   keyed          waits up to 10 minutes, then refuses.
promote_normal_only=0
if [ "${1:-}" = "promote" ]; then
  for arg in "${@:2}"; do
    if [ "$arg" = "--normal-only" ]; then
      promote_normal_only=1
    fi
  done
  if [ "$promote_normal_only" = "1" ]; then
    unset LAKE_KEK_HEX LAKE_KEK_FILE LAKE_KEK_FILE_HOST
  fi
  promote_lock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/$PROMOTE_LOCK_NAME"
  exec 9>"$promote_lock"
  if [ "$promote_normal_only" = "1" ]; then
    if ! flock -n 9; then
      echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) promote --normal-only: skipped;" \
           "another promotion run holds the lock"
      exit 0
    fi
  elif ! flock -w 600 9; then
    echo "refusing: $promote_lock has been held for 10 minutes, so another" \
         "promotion run is still going. Run this verb again when it ends." >&2
    exit 1
  fi
fi

# --- the lake KEK, typed once at a terminal (system_3 #12965, #14103) ---------
#
# `explorer-decrypt-up` and `lake-key-load` read the key the same way, so they
# share these. The key lives in _decrypt_hex: a shell variable, never exported,
# never in an argv, a file or a here-string, and unset on every way out by the
# traps key_read_checked sets.

_decrypt_unset() { _decrypt_hex=""; unset _decrypt_hex; }

# fingerprint_preflight <verb>: the ceremony fingerprint, from this shell
# only, never the env file: a value there would reach every service that reads
# LAKE_KEK_FINGERPRINT, the client's seed included (system_3 #15332). Sets and
# exports fpr, lower-cased, or refuses.
fingerprint_preflight() {
  local verb="$1"
  fpr="${LAKE_KEK_FINGERPRINT:-}"
  fpr="${fpr,,}"
  if ! [[ "$fpr" =~ ^[0-9a-f]{16}$ ]]; then
    echo "refusing: LAKE_KEK_FINGERPRINT is not set to the ceremony fingerprint" \
         "(sha256(KEK)[:16], 16 hex characters). Run:" \
         "LAKE_KEK_FINGERPRINT=<fingerprint> $0 $verb" >&2
    exit 1
  fi
  export LAKE_KEK_FINGERPRINT="$fpr"
}

# key_preflight <verb>: what is refused before the key is asked for. Sets fpr
# to the ceremony fingerprint, lower-cased.
key_preflight() {
  local verb="$1" var tool
  for var in LAKE_KEK_HEX LAKE_KEK_FILE LAKE_KEK_FILE_HOST; do
    if [ -n "${!var+set}" ]; then
      echo "refusing: $var is set. This verb reads the key itself, at the" \
           "terminal; it takes none from the environment. Unset it and run:" \
           "LAKE_KEK_FINGERPRINT=<fingerprint> $0 $verb" >&2
      exit 1
    fi
  done
  fingerprint_preflight "$verb"
  for tool in xxd sha256sum flock; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      echo "refusing: $tool is not installed; it checks the key against the" \
           "fingerprint before any holder is touched" >&2
      exit 1
    fi
  done
  if [ ! -t 0 ]; then
    echo "refusing: stdin is not a terminal. Type the key when asked; it is" \
         "never taken from a pipe or a file." >&2
    exit 1
  fi
}

# key_read_checked: reads the key into _decrypt_hex and checks it against fpr.
# Returns only with a key whose fingerprint is fpr; any other key exits 1
# with the key already unset.
key_read_checked() {
  # The key is held from here: no tracing, and unset on every way out.
  set +x
  _decrypt_hex=""
  trap '_decrypt_unset' EXIT
  trap '_decrypt_unset; exit 130' INT TERM
  printf 'KEK (64 hex characters, grouped as written down; not echoed): ' >&2
  IFS= read -rs _decrypt_hex || true
  echo >&2
  # The ceremony writes the key down as 16 groups of 4 (KEK_CEREMONY.md):
  # the spaces between them go, and nothing else is forgiven.
  _decrypt_hex="${_decrypt_hex//[[:space:]]/}"
  if ! [[ "$_decrypt_hex" =~ ^[0-9a-fA-F]{64}$ ]]; then
    _decrypt_unset
    echo "refusing: the key is not 64 hex characters" >&2
    exit 1
  fi
  # printf is a builtin: the key goes down the pipe, never into an argv.
  local got
  got="$(printf '%s' "$_decrypt_hex" | xxd -r -p | sha256sum | cut -c1-16)"
  if [ "$got" != "$fpr" ]; then
    _decrypt_unset
    echo "refusing: that key's fingerprint is $got, not $fpr. Nothing was changed." >&2
    exit 1
  fi
}

# --- the key's holders (system_3 #14103) --------------------------------------
#
# Every service that holds the lake KEK in memory, in the order lake-key-load
# serves them after a restart. Each name has two functions, its dashes made
# underscores:
#   holder_<name>_state    prints "<state> <fingerprint prefix>", where state
#                          is off, awaiting_key or loaded; nothing if the
#                          holder does not answer
#   holder_<name>_deliver  pipes _decrypt_hex into the holder's stdin; its exit
#                          code is the holder's
# A holder that is added (the Gmail pull's, #14104; the promoter, #12389)
# adds its name here and its two functions below.
KEY_HOLDERS=(explorer-api gmail-holder)

# explorer_api_lock: takes explorer-api's writer lock on fd 8 and sets
# lock_file, or returns 1 while the host-side unit that brings an exited
# decrypt-on explorer-api back with decrypt off holds it (system_3 #12203,
# security c75726 condition 3 on #12202). One writer of explorer-api at a time.
explorer_api_lock() {
  lock_file="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/explorer-api-decrypt.lock"
  exec 8>"$lock_file"
  if ! flock -n 8; then
    return 1
  fi
}

holder_explorer_api_state() {
  (cd "$deploy_dir" && docker compose --profile explorer exec -T explorer-api \
    python -c 'import json,urllib.request; d=json.load(urllib.request.urlopen("http://localhost:8000/health"))["decrypt"]; print(d.get("state",""), d.get("fingerprint_prefix",""))' \
    2>/dev/null) || true
}

holder_explorer_api_deliver() {
  local accept_rc=0
  printf '%s' "$_decrypt_hex" |
    (cd "$deploy_dir" && docker compose --profile explorer exec -T explorer-api accept_key) ||
    accept_rc=$?
  return "$accept_rc"
}

# The Gmail key holder (system_3 #14171). Both ends exec its own program as the
# container's user, so the socket's SO_PEERCRED check sees the holder's uid.
# `state` prints "awaiting_key" or "loaded <4 hex>", and nothing when the
# holder is not running, which lake-key-load names and skips. `accept` reads
# the key on stdin, at most 65 bytes, and exits 0 only on `loaded`. It is in
# the lake project, so it goes through this script's own `compose`.
GMAIL_HOLDER_PROGRAM=/work/scripts/gmail/gmail_key_holder.py

holder_gmail_holder_state() {
  compose --profile gmail-holder exec -T gmail-holder python "$GMAIL_HOLDER_PROGRAM" state \
    2>/dev/null || true
}

holder_gmail_holder_deliver() {
  local accept_rc=0
  printf '%s' "$_decrypt_hex" |
    compose --profile gmail-holder exec -T gmail-holder python "$GMAIL_HOLDER_PROGRAM" accept ||
    accept_rc=$?
  return "$accept_rc"
}

# --- the Gmail key holder's network (system_3 #14171) -------------------------
#
# c83518 condition 4 on #12990: no route from the holder to explorer-api.
# explorer-api is on `lake` and `explorer_api` and has no auth of its own, so
# the holder is on its own bridge, `gmail_holder`, with garage and catalog.
# This check proves it by attempt (security c97148 on #14171):
#   1. static: the rendered gmail-holder service is on gmail_holder only, with
#      no network_mode and no published port;
#   2. explorer-api is found, by its compose service label (or by name, from
#      LAKE_VERIFY_EXPLORER_CONTAINER), with at least one IP and no published
#      port. Found nowhere, or with no IP, is a FAIL, never a pass;
#   3. a throwaway probe, the holder's image on gmail_holder, must reach
#      garage:3900 and catalog:5432 (the positive control), and then must
#      fail to reach :8000 on every one of explorer-api's IPs.
# The probe is a new container, never an exec into the holder, which may hold
# the key. It runs no key and mounts nothing. Returns 1 on any failure.
holder_network_check() {
  local rc=0 rendered verdict explorers explorer ips ports net
  echo "=== the Gmail key holder's network (system_3 #14171) ==="
  rendered="$(compose --profile gmail-holder config --no-interpolate --format json 2>/dev/null || true)"
  verdict="$(printf '%s' "$rendered" | python3 -c '
import json, sys
try:
    svc = json.load(sys.stdin)["services"]["gmail-holder"]
except (ValueError, KeyError):
    print("bad: the compose file has no gmail-holder service")
    sys.exit()
nets = sorted((svc.get("networks") or {}).keys())
if svc.get("network_mode") or nets != ["gmail_holder"] or svc.get("ports"):
    print("bad: network_mode %r, networks %r, ports %r" % (svc.get("network_mode"), nets, svc.get("ports")))
else:
    print("ok")
')"
  if [ "$verdict" = "ok" ]; then
    echo "  [PASS] gmail-holder is on gmail_holder only, with no published port"
  else
    echo "  [FAIL] gmail-holder's networks: $verdict"
    rc=1
  fi

  # explorer-api is in the deploy's own compose project, whatever it is named,
  # so every running explorer-api container is probed, on every IP it has.
  explorers="${LAKE_VERIFY_EXPLORER_CONTAINER:-}"
  if [ -z "$explorers" ]; then
    explorers="$(docker ps -q --filter label=com.docker.compose.service=explorer-api || true)"
  fi
  ips=""
  ports=""
  for explorer in $explorers; do
    ips="$ips $(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$explorer" 2>/dev/null || true)"
    ports="$ports $(docker inspect -f '{{range $p, $b := .NetworkSettings.Ports}}{{if $b}}{{$p}} {{end}}{{end}}' "$explorer" 2>/dev/null || true)"
  done
  ips="$(printf '%s' "$ips" | tr -s ' ' | sed 's/^ //; s/ $//')"
  ports="$(printf '%s' "$ports" | tr -s ' ' | sed 's/^ //; s/ $//')"
  if [ -z "$ips" ]; then
    echo "  [FAIL] explorer-api: no running container with an IP was found, so the" \
         "holder's lack of a route to it cannot be shown (a check with nothing to try is not a pass)"
    return 1
  fi
  if [ -n "$ports" ]; then
    echo "  [FAIL] explorer-api publishes a host port ($ports): the bridge gateway would be a route to it"
    rc=1
  else
    echo "  [PASS] explorer-api publishes no host port"
  fi

  net="${PROJECT}_gmail_holder"
  if ! docker network inspect "$net" >/dev/null 2>&1; then
    echo "  [FAIL] the network $net does not exist; run '$0 up' first"
    return 1
  fi
  if ! compose --progress quiet --profile gmail-holder build -q gmail-holder >/dev/null; then
    echo "  [FAIL] the holder image could not be built, so the probe did not run"
    return 1
  fi
  # shellcheck disable=SC2086  # one argument per IP
  if docker run --rm --pull never --network "$net" --cap-drop ALL --read-only \
      --security-opt no-new-privileges:true --entrypoint python \
      "$GMAIL_HOLDER_IMAGE" -c '
import socket, sys
def reach(host, port):
    try:
        with socket.create_connection((host, port), timeout=3):
            return True
    except OSError:
        return False
ok = True
for host, port in (("garage", 3900), ("catalog", 5432)):
    if reach(host, port):
        print("  [PASS] the probe reaches %s:%d (positive control)" % (host, port))
    else:
        print("  [FAIL] the probe cannot reach %s:%d, so a refusal below would prove nothing" % (host, port))
        ok = False
if ok:
    for ip in sys.argv[1:]:
        if reach(ip, 8000):
            print("  [FAIL] the probe reaches explorer-api at %s:8000" % ip)
            ok = False
        else:
            print("  [PASS] no route to explorer-api at %s:8000" % ip)
sys.exit(0 if ok else 1)
' $ips; then
    :
  else
    rc=1
  fi
  return "$rc"
}

# --- backup (system_3 #14250, B1 of #12473) ---------------------------------
#
# One restic snapshot of the lake, in every target that
# lake_backup_targets lists (below). Run nightly by cron (#14252) and by
# hand. In order, and a failed step stops the run and is named:
#   1. the catalog: pg_dump -Fc inside the catalog container, into a 0700
#      staging directory under ROOT (on /lake, LUKS), its exit code checked;
#   2. Garage's metadata: `garage meta snapshot`, then a copy of the newest
#      snapshot into the staging directory. Garage writes it as root, so it
#      is copied, not moved; the copy has the same path every night, which
#      lets restic find each night's parent snapshot and skip unchanged files.
#      Garage keeps its own two newest snapshots and deletes older ones;
#   3. per target: `restic backup` of the staging directory and DATA_DIR as
#      one snapshot, then `restic forget --prune` to the retention below.
#      Every target is tried. Any that fails fails the run and is named.
# The catalog is dumped first and the blocks are read last. Lake objects are
# only added, so every object the dump names is in the metadata snapshot, and
# every block that snapshot names is on disk before restic reads DATA_DIR.
# The staging directory is emptied when the run ends, and at the start of the
# next run if a kill left it behind.
#
# The password (security c91076, path c91081 on system_3 #14250):
# $LAKE_BACKUP_PASSWORD_FILE, default /lake/lake-backup/lake-backup.pass, mode
# 0600, made on the first run from 32 random bytes. It lives outside ROOT, so
# `destroy` never takes the key with the lake it is the backup of, and off
# /data, so losing /data does not take the key with the first repository. The
# operator makes /lake/lake-backup once (`backup` prints the command and stops
# while it is missing; there is no fallback), and an override under ROOT or
# /data is refused. The value reaches restic only as RESTIC_PASSWORD_FILE, a
# path: never an argv, an environment value or the output. When a target
# already holds a repository, a missing password file is refused, not made: a
# new password cannot open an old repository. The operator keeps an offline
# copy, apart from the KEK; the SSD is useless off the box without it.
LAKE_BACKUP_KEEP_DAILY=14
LAKE_BACKUP_KEEP_WEEKLY=8
LAKE_BACKUP_KEEP_MONTHLY=12
LAKE_BACKUP_HOST="lake-skeleton"
LAKE_BACKUP_TAG="lake-nightly"
LAKE_BACKUP_STAGE_NAME="backup-stage"

# The targets. Two restic repositories, both encrypted with the one password:
#
#   data  $LAKE_BACKUP_DATA_REPO, default /data/aspirant/backups/lake. On the
#         mirrored data volume, beside the aspirant_db dumps. Always used: a
#         run that cannot write it fails.
#   ssd   $LAKE_BACKUP_SSD_MOUNT/lake-restic, mount point default
#         /mnt/lake-backup. The SSD that is taken off the box. Used only when
#         `findmnt` shows a filesystem mounted at exactly that point, so an
#         unplugged SSD never sends the backup into the bare mount directory
#         on the root disk. Otherwise skipped, with one line naming it.
#
# Both share one box with the lake until the SSD is rotated off it. A copy
# that never leaves the box does not survive the box (system_3 #3356).
# Defined here, not in a file of their own: the tests that cut a guard out of
# a copy of this script run that copy from another directory.
LAKE_BACKUP_DATA_REPO="${LAKE_BACKUP_DATA_REPO:-/data/aspirant/backups/lake}"
LAKE_BACKUP_SSD_MOUNT="${LAKE_BACKUP_SSD_MOUNT:-/mnt/lake-backup}"

# Prints one "<name> <repository>" line per target to use now, on stdout, and
# one "skipped: ..." line per target left out, on stderr. Never fails: a
# missing target is reported by the caller's own write to it.
lake_backup_targets() {
  printf 'data %s\n' "$LAKE_BACKUP_DATA_REPO"
  if findmnt -rn --mountpoint "$LAKE_BACKUP_SSD_MOUNT" >/dev/null 2>&1; then
    printf 'ssd %s\n' "$LAKE_BACKUP_SSD_MOUNT/lake-restic"
  else
    echo "skipped: $LAKE_BACKUP_SSD_MOUNT not mounted (the ssd target)" >&2
  fi
}

# $1 the password file, then each target repository. Returns 0 when the file
# is ready to use, making it when no repository exists yet.
backup_password_ready() {
  local pass="$1" repo mode dir resolved
  shift
  resolved="$(realpath -m -- "$pass")"
  case "$resolved/" in
    "$(realpath -m -- "$ROOT")"/*)
      echo "refusing: LAKE_BACKUP_PASSWORD_FILE=$pass is under ROOT ($ROOT);" \
           "destroy would delete the key with the lake it backs up" >&2
      return 1
      ;;
    /data/*)
      echo "refusing: LAKE_BACKUP_PASSWORD_FILE=$pass is under /data, the first" \
           "repository's disk; losing /data would take the key with it" >&2
      return 1
      ;;
  esac
  dir="$(dirname -- "$resolved")"
  if [ ! -d "$dir" ]; then
    echo "refusing: $dir does not exist. Make it once, then run backup again:" \
         "sudo install -d -o $(id -un) -g $(id -gn) -m 700 $dir" >&2
    return 1
  fi
  if [ -e "$pass" ]; then
    mode="$(stat -c %a -- "$pass")"
    if [ "$mode" != "600" ]; then
      echo "refusing: $pass is mode $mode; the backup password must be 600" >&2
      return 1
    fi
    if [ ! -s "$pass" ]; then
      echo "refusing: $pass is empty" >&2
      return 1
    fi
    return 0
  fi
  for repo in "$@"; do
    if [ -e "$repo/config" ]; then
      echo "refusing: $repo holds a restic repository, but its password file" \
           "$pass is missing. Restore it from the operator's offline copy;" \
           "a new password cannot open that repository." >&2
      return 1
    fi
  done
  # The value goes from /dev/urandom through a pipe into a file beside the
  # target, then is renamed into place: never an argv, never printed.
  if ! (umask 077 && head -c 32 /dev/urandom | base64 -w0 > "$pass.new") ||
     ! mv -- "$pass.new" "$pass"; then
    rm -f -- "$pass.new"
    echo "backup failed at: making the password file $pass" >&2
    return 1
  fi
  echo "made the backup password file $pass (0600). Keep an offline copy of it:" \
       "every backup, the SSD's included, is unreadable without it."
}

# restic against repository $1 with the password file, the rest as arguments.
backup_restic() {
  local repo="$1"
  shift
  RESTIC_PASSWORD_FILE="$LAKE_BACKUP_PASSWORD_FILE" restic -r "$repo" "$@"
}

# $1 a target's name, $2 its repository. Initialises it on first use, then
# takes the snapshot and applies the retention.
backup_to_target() {
  local name="$1" repo="$2" stage="$3"
  if [ ! -e "$repo/config" ]; then
    if [ -n "$(find "$repo" -mindepth 1 -print -quit 2>/dev/null)" ]; then
      echo "backup failed at: $name: $repo is not empty and holds no restic" \
           "repository; refusing to initialise over it" >&2
      return 1
    fi
    backup_restic "$repo" init --quiet ||
      { echo "backup failed at: $name: restic init $repo" >&2; return 1; }
    echo "$name: initialised a restic repository at $repo"
  fi
  backup_restic "$repo" backup --quiet --host "$LAKE_BACKUP_HOST" \
    --tag "$LAKE_BACKUP_TAG" -- "$stage" "$DATA_DIR" ||
    { echo "backup failed at: $name: restic backup into $repo" >&2; return 1; }
  backup_restic "$repo" forget --quiet --prune --host "$LAKE_BACKUP_HOST" \
    --tag "$LAKE_BACKUP_TAG" --keep-daily "$LAKE_BACKUP_KEEP_DAILY" \
    --keep-weekly "$LAKE_BACKUP_KEEP_WEEKLY" \
    --keep-monthly "$LAKE_BACKUP_KEEP_MONTHLY" ||
    { echo "backup failed at: $name: restic forget --prune in $repo" >&2; return 1; }
  echo "$name: snapshot saved in $repo"
}

# Steps 1 and 2 into $1, the empty staging directory.
backup_stage() {
  local stage="$1" snaps newest
  if ! docker exec "$CATALOG_CONTAINER" \
       pg_dump -Fc -U ducklake -d lake_catalog_skeleton > "$stage/catalog.dump"; then
    echo "backup failed at: catalog dump (pg_dump in $CATALOG_CONTAINER)" >&2
    return 1
  fi
  if [ ! -s "$stage/catalog.dump" ]; then
    echo "backup failed at: catalog dump (pg_dump wrote nothing)" >&2
    return 1
  fi
  garage_cli meta snapshot >/dev/null ||
    { echo "backup failed at: garage meta snapshot" >&2; return 1; }
  snaps="$ROOT/garage/meta/snapshots"
  newest="$(find "$snaps" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null |
            LC_ALL=C sort | tail -n 1)"
  if [ -z "$newest" ]; then
    echo "backup failed at: garage meta snapshot (none in $snaps)" >&2
    return 1
  fi
  cp -R -- "$snaps/$newest" "$stage/garage-meta" ||
    { echo "backup failed at: copying $snaps/$newest" >&2; return 1; }
  # Garage v2.3.0 writes one file, <snapshot>/db.lmdb, before the command
  # returns, and names the directory to the second. Two snapshots in one
  # second leave an empty directory (seen on a throwaway Garage, 2026-12-14).
  # A metadata copy without the file would be a backup that cannot restore.
  if [ ! -s "$stage/garage-meta/db.lmdb" ]; then
    echo "backup failed at: garage meta snapshot ($snaps/$newest holds no db.lmdb)" >&2
    return 1
  fi
}

backup_lake() {
  local lock name repo i failed=0 used=0
  local -a repos=() names=()
  # No trace of this verb (security c91076 condition 1), and every file it
  # makes is this user's alone: the dump, the metadata copy, the password.
  set +x
  umask 077
  LAKE_BACKUP_PASSWORD_FILE="${LAKE_BACKUP_PASSWORD_FILE:-/lake/lake-backup/lake-backup.pass}"
  lock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/lake-backup.lock"
  exec 7>"$lock"
  if ! flock -n 7; then
    echo "refusing: $lock is held; another backup run is still going" >&2
    return 1
  fi
  while read -r name repo; do
    names+=("$name")
    repos+=("$repo")
  done < <(lake_backup_targets)
  backup_password_ready "$LAKE_BACKUP_PASSWORD_FILE" "${repos[@]}" || return 1
  # Global, for the traps: emptied on EXIT, INT and TERM (security c91076
  # condition 5). _cleanup_kek_file keeps stage_real_kek's own EXIT trap.
  backup_stage_dir="$ROOT/$LAKE_BACKUP_STAGE_NAME"
  trap 'rm -rf -- "$backup_stage_dir"; _cleanup_kek_file' EXIT
  trap 'rm -rf -- "$backup_stage_dir"; _cleanup_kek_file; exit 130' INT TERM
  rm -rf -- "$backup_stage_dir"
  mkdir -m 700 -- "$backup_stage_dir" ||
    { echo "backup failed at: making $backup_stage_dir" >&2; return 1; }
  backup_stage "$backup_stage_dir" || return 1
  for i in "${!repos[@]}"; do
    used=$((used + 1))
    backup_to_target "${names[$i]}" "${repos[$i]}" "$backup_stage_dir" ||
      failed=$((failed + 1))
  done
  rm -rf -- "$backup_stage_dir"
  if [ "$failed" -gt 0 ]; then
    echo "backup: FAILED in $failed of $used target(s)" >&2
    return 1
  fi
  echo "backup: ok in $used target(s)"
}

# --- restore-test (system_3 #14251) -------------------------------------------
#
# Restores the newest snapshot of one backup target into a throwaway Garage and
# a throwaway Postgres, in a scratch directory on dm-crypt, and compares them
# with the live lake: the object count, and the sha256 of every object the
# catalog names (report 1114 §2, accepted by the operator, c77395 on #11565).
# The live lake is only read. One verdict line, then the exit code:
#   0  PASS
#   1  FAIL: a check failed, or a restore step did
#   2  REFUSED: a precondition failed and nothing was restored
#
# How the restore is put together (proven on a throwaway Garage v2.3.0,
# c98122 on #14251). `garage meta snapshot` writes one LMDB file and none of
# node_key, cluster_layout or the config. So the throwaway Garage starts with
# that file as meta/db.lmdb/data.mdb, the restored blocks as its data
# directory and a fresh config. It gets a new node id and no layout, and after
# `layout assign` and `apply` it serves the restored buckets and objects. A
# listing alone proves nothing: with no blocks at all Garage still lists every
# object, and only a read fails. So every object is read and hashed.
#
# The three comparison runs (scripts/lake_restore_compare.py) never share a
# network: `restored` runs on this run's internal network, `live` on the live
# lake's network with the explorer's read-only key and the explorer_ro role,
# and `compare` with none. The throwaway Garage publishes no port, and its
# config has no [admin] section, so it has no admin API. Its restored
# metadata holds every live key's secret, so the `restored` run uses only a
# key made here, with --read (security c98129 on #14251, condition 4).
LAKE_RESTORE_SCRATCH_NAME="restore-test"

restore_refuse() {
  echo "restore-test: REFUSED - $*"
  return 2
}

restore_fail() {
  echo "restore-test: FAIL - $*"
  return 1
}

# The image a compose service is pinned to, read from the compose file, so the
# throwaway stack runs exactly what the live one runs. $1 a pattern in the tag.
restore_pinned_image() {
  sed -n "s/^    image: \(.*$1.*\)$/\1/p" "$COMPOSE_FILE" | head -n 1
}

# Every catalog role the bootstrap creates (CATALOG_*_ROLE). The catalog's RLS
# policies name them, so pg_restore needs them to exist. Taken from the
# variables, so a role added later is picked up here too.
restore_catalog_roles() {
  local v
  for v in $(compgen -v CATALOG_ | grep -E '^CATALOG_[A-Z_]+_ROLE$'); do
    printf '%s\n' "${!v}"
  done | sort -u
}

# Emptied by the traps: the throwaway containers, their network and the
# scratch directory. Globals, for the traps.
restore_cleanup() {
  if [ -n "${restore_run:-}" ]; then
    docker rm -f "$restore_run-garage" "$restore_run-pg" >/dev/null 2>&1 || true
    docker network rm "$restore_run" >/dev/null 2>&1 || true
  fi
  [ -z "${restore_scratch:-}" ] || rm -rf -- "$restore_scratch"
}

# The newest snapshot's JSON line from `restic snapshots latest --json`, and
# fields of it, without a JSON tool on the host (the script needs none
# elsewhere). The paths are the backup's own two: ROOT/backup-stage and
# DATA_DIR, so no quote or comma is in them.
restore_json_field() {  # $1 the json, $2 the field
  printf '%s' "$1" | grep -oE "\"$2\":\"[^\"]*\"" | head -n 1 | cut -d'"' -f4
}
restore_json_paths() {  # $1 the json: one path per line
  printf '%s' "$1" | grep -oE '"paths":\[[^]]*\]' | head -n 1 |
    sed -e 's/^"paths":\[//' -e 's/\]$//' | tr ',' '\n' | sed -e 's/^"//' -e 's/"$//'
}

# One lake-client run. $1 the network, $2 the credentials file (or ""), then
# the script's arguments. The file is mounted read-only and read in-process:
# no credential is in the container's environment, which `docker inspect`
# and /proc/<pid>/environ show (security c98129 on #14251, condition 1).
# Never root: the image runs as this user, with HOME=/tmp so the DuckDB
# extensions are read from the host cache, offline (as compose does).
restore_compare_run() {
  local net="$1" creds="$2" ext_dir="${LAKE_DUCKDB_EXT_DIR:-$HOME/.duckdb/extensions}"
  shift 2
  # Not sourced from tests/unit_python.sh's lake_duckdb_ext_dir() (layering:
  # scripts/ does not depend on tests/) — same refusal, inlined (#15432).
  if [ ! -d "$ext_dir" ]; then
    echo "restore_compare_run: $ext_dir does not exist; refusing the -v mount that would let docker create it as root (system_3 #15432)" >&2
    return 1
  fi
  docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp \
    --network "$net" ${creds:+-v "$creds:/secrets/creds:ro"} \
    -e PYTHONPATH=/work:/work/kek:/work/lake \
    -v "$SRC_DIR/scripts:/work:ro" -v "$restore_scratch/out:/out" \
    -v "$ext_dir:/tmp/.duckdb/extensions:ro" \
    --entrypoint python "$restore_image" /work/lake_restore_compare.py "$@"
}

# The lake client image, built as verify-at-rest builds it (compose, from
# Dockerfile-LakeDuckDB, offline), under the skeleton's own tag. Prints its
# name.
restore_client_image() {
  local tag="local"
  [ "$NAME_IS_DEFAULT" = 1 ] || tag="copy-$SKELETON_NAME"
  compose --profile client build -q duckdb >/dev/null || return 1
  echo "aspirant-lake-duckdb:$tag"
}

restore_test() {
  local target="${1:-data}" repo lock need avail snap snap_id snap_time p
  local stage_path="" data_path="" dump lmdb blocks
  local key_out key_id key_secret pg_pw ro_key ro_secret ro_dsn
  local garage_image catalog_image live_net i ready rc restore_image
  set +x
  umask 077
  LAKE_BACKUP_PASSWORD_FILE="${LAKE_BACKUP_PASSWORD_FILE:-/lake/lake-backup/lake-backup.pass}"
  restore_run=""
  restore_scratch=""

  # 1. Refusals. Nothing is written before every one has passed.
  case "$target" in
    data) repo="$LAKE_BACKUP_DATA_REPO" ;;
    ssd)
      findmnt -rn --mountpoint "$LAKE_BACKUP_SSD_MOUNT" >/dev/null 2>&1 ||
        { restore_refuse "$LAKE_BACKUP_SSD_MOUNT is not mounted (the ssd target)"; return; }
      repo="$LAKE_BACKUP_SSD_MOUNT/lake-restic"
      ;;
    *) restore_refuse "unknown target '$target'; use data or ssd"; return ;;
  esac
  # The backup's lock: no `forget --prune` can remove the snapshot while it is
  # being restored, and no two restore tests share the scratch directory.
  lock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/lake-backup.lock"
  exec 7>"$lock"
  flock -n 7 || { restore_refuse "$lock is held; a backup or restore test is still going"; return; }
  [ -e "$repo/config" ] || { restore_refuse "$repo holds no restic repository"; return; }
  if [ ! -s "$LAKE_BACKUP_PASSWORD_FILE" ]; then
    restore_refuse "the backup password file $LAKE_BACKUP_PASSWORD_FILE is missing or empty"
    return
  fi
  [ "$(stat -c %a -- "$LAKE_BACKUP_PASSWORD_FILE")" = 600 ] ||
    { restore_refuse "$LAKE_BACKUP_PASSWORD_FILE is not mode 600"; return; }
  [ -d "$ROOT" ] || { restore_refuse "$ROOT does not exist"; return; }
  layer1_check "$ROOT" >/dev/null ||
    { restore_refuse "$ROOT is not on dm-crypt; the restore would leave the lake's bytes on an unencrypted disk"; return; }
  for i in "$GARAGE_CONTAINER" "$CATALOG_CONTAINER"; do
    [ "$(docker inspect -f '{{.State.Running}}' "$i" 2>/dev/null)" = true ] ||
      { restore_refuse "the live lake is not up ($i is not running); there is nothing to compare with"; return; }
  done
  ro_key="$(env_get "$ENV_FILE" EXPLORER_S3_ACCESS_KEY)"
  ro_secret="$(env_get "$ENV_FILE" EXPLORER_S3_SECRET_KEY)"
  ro_dsn="$(env_get "$ENV_FILE" LAKE_CATALOG_RO_DSN)"
  for i in ro_key ro_secret ro_dsn; do
    case "${!i}" in
      ""|pending) restore_refuse "$ENV_FILE has no read-only credential set (EXPLORER_S3_*, LAKE_CATALOG_RO_DSN)"; return ;;
    esac
  done
  snap="$(backup_restic "$repo" snapshots latest --host "$LAKE_BACKUP_HOST" \
            --tag "$LAKE_BACKUP_TAG" --json 2>/dev/null)"
  snap_id="$(restore_json_field "$snap" short_id)"
  [ -n "$snap_id" ] || { restore_refuse "$repo has no $LAKE_BACKUP_TAG snapshot to restore"; return; }
  snap_time="$(restore_json_field "$snap" time)"
  need="$(backup_restic "$repo" stats latest --host "$LAKE_BACKUP_HOST" \
            --tag "$LAKE_BACKUP_TAG" --mode restore-size --json 2>/dev/null |
          grep -oE '"total_size":[0-9]+' | cut -d: -f2)"
  [ -n "$need" ] || { restore_refuse "could not read the snapshot's size"; return; }
  avail="$(df -B1 --output=avail -- "$ROOT" | tail -n 1 | tr -d ' ')"
  if [ "$avail" -lt $((need + need / 10 + 1073741824)) ]; then
    restore_refuse "$ROOT has $avail bytes free; the snapshot restores to $need, plus 10% and 1 GiB of room"
    return
  fi

  # 2. Scratch, emptied whatever the outcome. A run killed past the traps
  # leaves it, and destroy_check refuses the unknown entry rather than delete
  # the lake around it; the next run empties it first.
  restore_scratch="$ROOT/$LAKE_RESTORE_SCRATCH_NAME"
  restore_run="lake-restore-test-$(openssl rand -hex 4)"
  trap 'restore_cleanup; _cleanup_kek_file' EXIT
  trap 'restore_cleanup; _cleanup_kek_file; exit 130' INT TERM
  rm -rf -- "$restore_scratch"
  mkdir -m 700 -- "$restore_scratch" "$restore_scratch/out" ||
    { restore_fail "making $restore_scratch"; return; }
  echo "restore-test: snapshot $snap_id ($snap_time) from $target, into $restore_scratch"

  # 3. Restore. The password reaches restic only as RESTIC_PASSWORD_FILE.
  if ! backup_restic "$repo" restore "$snap_id" --target "$restore_scratch/files" \
         >"$restore_scratch/restic.log" 2>&1; then
    tail -n 5 "$restore_scratch/restic.log" >&2
    restore_fail "snapshot $snap_id: restic restore"
    return
  fi
  while IFS= read -r p; do
    case "$p" in
      */"$LAKE_BACKUP_STAGE_NAME") stage_path="$p" ;;
      ?*) data_path="$p" ;;
    esac
  done < <(restore_json_paths "$snap")
  dump="$restore_scratch/files$stage_path/catalog.dump"
  lmdb="$restore_scratch/files$stage_path/garage-meta/db.lmdb"
  blocks="$restore_scratch/files$data_path"
  if [ -z "$stage_path" ] || [ ! -s "$dump" ]; then
    restore_fail "snapshot $snap_id holds no catalog dump"
    return
  fi
  if [ ! -s "$lmdb" ]; then
    restore_fail "snapshot $snap_id holds no Garage metadata snapshot (db.lmdb)"
    return
  fi
  if [ -z "$data_path" ] || [ ! -d "$blocks" ]; then
    restore_fail "snapshot $snap_id holds no Garage data directory"
    return
  fi

  # 4. The throwaway stack, on a network with no way out.
  garage_image="$(restore_pinned_image garage:)"
  catalog_image="$(restore_pinned_image lake-catalog-postgres:)"
  docker network create --internal "$restore_run" >/dev/null ||
    { restore_fail "creating the network $restore_run"; return; }
  mkdir -p "$restore_scratch/garage/meta/db.lmdb" "$restore_scratch/pg"
  mv -- "$lmdb" "$restore_scratch/garage/meta/db.lmdb/data.mdb"
  cat >"$restore_scratch/garage.toml" <<EOF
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
  docker run -d --user "$(id -u):$(id -g)" --name "$restore_run-garage" \
    --network "$restore_run" --network-alias garage \
    -e GARAGE_CONFIG_FILE=/etc/garage/garage.toml \
    -v "$restore_scratch/garage.toml:/etc/garage/garage.toml:ro" \
    -v "$restore_scratch/garage/meta:/var/lib/garage/meta" \
    -v "$blocks:/var/lib/garage/data" \
    "$garage_image" >/dev/null || { restore_fail "starting the throwaway Garage"; return; }
  # Its password from a file, so it is in no container's environment either.
  pg_pw="$(openssl rand -hex 24)"
  ( umask 077; printf '%s\n' "$pg_pw" >"$restore_scratch/pg.pw" )
  docker run -d --user "$(id -u):$(id -g)" --name "$restore_run-pg" \
    --network "$restore_run" --network-alias "$CATALOG_CONTAINER" \
    -e POSTGRES_USER=ducklake -e POSTGRES_DB=lake_catalog_skeleton \
    -e POSTGRES_PASSWORD_FILE=/run/restore-test/pg.pw \
    -v "$restore_scratch/pg.pw:/run/restore-test/pg.pw:ro" \
    -v "$restore_scratch/pg:/var/lib/postgresql/data" \
    "$catalog_image" >/dev/null || { restore_fail "starting the throwaway Postgres"; return; }

  restore_garage() { docker exec -e GARAGE_CONFIG_FILE=/etc/garage/garage.toml "$restore_run-garage" /garage "$@"; }
  ready=0
  for i in $(seq 1 60); do
    restore_garage status >/dev/null 2>&1 && { ready=1; break; }
    sleep 1
  done
  [ "$ready" = 1 ] || { restore_fail "the throwaway Garage did not start on the restored metadata"; return; }
  i="$(restore_garage node id -q 2>/dev/null | cut -d@ -f1)"
  restore_garage layout assign -z dc1 -c 1G "$i" >/dev/null 2>&1 &&
    restore_garage layout apply --version 1 >/dev/null 2>&1 ||
    { restore_fail "the throwaway Garage's layout"; return; }
  # A key of its own, read-only: the restored metadata holds the live keys
  # too, and none of them is used.
  # Read back as bootstrap_garage reads its keys; the secret is never printed.
  restore_garage key create restore-test-read >/dev/null 2>&1
  key_out="$(restore_garage key info restore-test-read --show-secret 2>/dev/null)"
  key_id="$(printf '%s\n' "$key_out" | awk '/Key ID:/ {print $3}')"
  key_secret="$(printf '%s\n' "$key_out" | awk '/Secret key:/ {print $3}')"
  key_out=""
  [ -n "$key_id" ] && [ -n "$key_secret" ] || { restore_fail "a read key on the throwaway Garage"; return; }
  for i in "${LAYER_BUCKETS[@]}"; do
    restore_garage bucket allow --read "$i" --key restore-test-read >/dev/null 2>&1 ||
      { restore_fail "the restored metadata has no bucket $i"; return; }
  done

  ready=0
  for i in $(seq 1 60); do
    docker exec "$restore_run-pg" pg_isready -h 127.0.0.1 -U ducklake -d lake_catalog_skeleton \
      >/dev/null 2>&1 && { ready=1; break; }
    sleep 1
  done
  [ "$ready" = 1 ] || { restore_fail "the throwaway Postgres did not start"; return; }
  for i in $(restore_catalog_roles); do
    docker exec "$restore_run-pg" psql -q -v ON_ERROR_STOP=1 -U ducklake -d lake_catalog_skeleton \
      -c "CREATE ROLE \"$i\" NOLOGIN" >/dev/null 2>&1 ||
      { restore_fail "creating the catalog role $i in the throwaway Postgres"; return; }
  done
  if ! docker exec -i "$restore_run-pg" pg_restore --exit-on-error --single-transaction \
         --no-owner --no-acl -U ducklake -d lake_catalog_skeleton \
         <"$dump" >"$restore_scratch/pg_restore.log" 2>&1; then
    tail -n 5 "$restore_scratch/pg_restore.log" >&2
    restore_fail "snapshot $snap_id: the catalog dump does not restore"
    return
  fi

  # 5. Compare. Each credentials file is made closed (umask 077 in the
  # subshell that writes it, condition 2) in the scratch directory, which the
  # traps delete, and is removed as soon as its run ends. Only the read-only
  # pair leaves $ENV_FILE (condition 3). No credential is in an argv.
  ( umask 077
  {
    # The live catalog's name, as an alias on the internal network: the
    # `restored` run is on that network alone, so it resolves to the
    # throwaway, and every DSN host in this script stays $CATALOG_CONTAINER
    # (tests/lake_skeleton_unit.sh, system_3 #14078).
    printf 'LAKE_CATALOG_DSN=%s\n' "postgresql://ducklake:$pg_pw@$CATALOG_CONTAINER:5432/lake_catalog_skeleton"
    printf 'LAKE_S3_ENDPOINT=garage:3900\nLAKE_S3_REGION=garage\n'
    printf 'AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\n' "$key_id" "$key_secret"
    restore_bucket_env
  } >"$restore_scratch/restored.creds"
  {
    printf 'LAKE_CATALOG_DSN=%s\n' "$ro_dsn"
    # The live services' own endpoint (docker-compose.lake-skeleton.yml): the
    # Garage service on the project's network.
    printf 'LAKE_S3_ENDPOINT=garage:3900\nLAKE_S3_REGION=garage\n'
    printf 'AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\n' "$ro_key" "$ro_secret"
    restore_bucket_env
  } >"$restore_scratch/live.creds"
  )
  key_secret="" pg_pw="" ro_secret="" ro_dsn=""
  live_net="${PROJECT}_lake"
  restore_image="$(restore_client_image)" ||
    { restore_fail "the lake client image could not be built from Dockerfile-LakeDuckDB"; return; }
  restore_compare_run "$restore_run" "$restore_scratch/restored.creds" \
    restored --out /out/restored.json || { restore_fail "reading the restored lake"; return; }
  rm -f -- "$restore_scratch/restored.creds"
  restore_compare_run "$live_net" "$restore_scratch/live.creds" \
    live --restored /out/restored.json --out /out/live.json || { restore_fail "reading the live lake"; return; }
  rm -f -- "$restore_scratch/live.creds"
  rc=0
  restore_compare_run none "" compare --restored /out/restored.json --live /out/live.json \
    --label "$snap_id ($snap_time, $target)" || rc=$?
  [ "$rc" -eq 0 ] || [ "$rc" -eq 1 ] || { restore_fail "the comparison did not run (exit $rc)"; return; }
  return "$rc"
}

restore_bucket_env() {
  printf 'LAKE_S3_LANDING_BUCKET=%s\nLAKE_S3_RAW_BUCKET=%s\nLAKE_S3_STAGING_LAYER_BUCKET=%s\n' \
    "$LANDING_BUCKET" "$RAW_BUCKET" "$STAGING_LAYER_BUCKET"
  printf 'LAKE_S3_INTERMEDIATE_BUCKET=%s\nLAKE_S3_CURATED_BUCKET=%s\n' \
    "$INTERMEDIATE_BUCKET" "$CURATED_BUCKET"
}

# Structural, not per-verb (#10492): every verb below that can reach `compose`
# with a real KEK loaded gets the tmpfs-file guard, so a future verb cannot
# forget it the way `promote` and `verify-at-rest` did. `seed` is the one
# exception — it never takes a real key, and #10354 made that exemption
# deliberate (its synthetic LAKE_KEK_HEX is tests-and-skeleton-only and must
# keep reaching `compose`'s env interpolation unstaged). A no-op when
# LAKE_KEK_HEX is unset.
# `explorer-decrypt-up` and `lake-key-load` are the other exceptions (system_3
# #12965, #14103): they read the key themselves, at the terminal, and pipe it
# into each holder, so they stage no file; they refuse a key in the
# environment before anything runs.
if [ "${1:-}" != "seed" ] && [ "${1:-}" != "explorer-decrypt-up" ] &&
   [ "${1:-}" != "lake-key-load" ]; then
  stage_real_kek
fi

drop_fixtures_marker_for_verb "${1:-}"

case "${1:-}" in
  up)
    root_was_fresh=0
    [ -e "$ROOT" ] || root_was_fresh=1
    seed_config
    mark_fixtures_only_if_fresh "$root_was_fresh"
    compose up -d garage catalog
    wait_healthy catalog
    # Garage reports unhealthy until its layout is applied, so bootstrap runs
    # against a started-but-not-yet-healthy node rather than waiting first.
    sleep 5
    bootstrap_garage
    layout_env_write
    wait_healthy garage
    bootstrap_catalog_role
    bootstrap_staging_lister_role
    bootstrap_gmail_linker_role
    bootstrap_drive
    # The intermediate and curated schemas, each with its own bucket as its
    # data path (scripts/lake/layout.py). Refuses, and so stops `up`, if one
    # already holds tables under another path.
    compose --profile client run --rm duckdb /work/lake/layout.py ensure-schemas
    # The contract tables, as the owner (#14736): the append-only roles below
    # cannot create or alter a table, so they must exist before either runs.
    compose --profile client run --rm duckdb /work/lake/layout.py ensure-tables
    # After ensure-schemas: its ATTACH as the owner is what creates the
    # DuckLake tables this role is granted on.
    bootstrap_gmail_ingest_role
    # The same, for the keyed promoter's role, which also makes its state
    # table (#14736). Nothing runs as it until its service exists (#14738).
    bootstrap_promoter_role
    echo "lake skeleton up on $ROOT, blocks in $DATA_DIR (credentials in $ENV_FILE)"
    echo "buckets: landing '$LANDING_BUCKET', raw '$RAW_BUCKET', staging '$STAGING_LAYER_BUCKET'," \
         "intermediate '$INTERMEDIATE_BUCKET', curated '$CURATED_BUCKET'"
    echo "explorer read-only credentials issued: '$RO_KEY_NAME' (read on the four layer buckets) + catalog role '$CATALOG_RO_ROLE'"
    echo "explorer write-only upload key issued: '$STAGING_KEY_NAME' on bucket '$LANDING_BUCKET'"
    echo "landing lister issued: '$LISTER_KEY_NAME' (read on landing) + catalog role '$CATALOG_LISTER_ROLE'"
    echo "gmail linker issued: catalog role '$CATALOG_GMAIL_LINKER_ROLE' (INSERT on gmail_attachment_links only)"
    echo "gmail key holder issued: '$GMAIL_HOLDER_KEY_NAME' (write on raw, read-write on staging) + catalog role '$CATALOG_GMAIL_INGEST_ROLE' (append only)"
    echo "keyed promoter issued: '$PROMOTER_KEY_NAME' (read-write on landing, write on raw, read-write on staging) + catalog role '$CATALOG_PROMOTER_ROLE' (append only, and its state row)"
    echo "explorer drive issued: schema 'drive' + catalog role '$CATALOG_DRIVE_ROLE' (its records only, no DELETE)"
    echo "their read-only-ness is PROVEN by 'verify', not asserted here — run it next"
    if [ "$NAME_IS_DEFAULT" = 1 ]; then
      echo "explorer credentials in $DEPLOY_ENV_FILE:"
      explorer_env_check ||
        echo "  stale: run 'lake-skeleton.sh explorer-env sync', then recreate explorer-api"
    else
      # A copy has no explorer, and DEPLOY_ENV_FILE may be the live deploy's.
      echo "explorer credentials: not checked; a copy ($SKELETON_NAME) has no explorer"
    fi
    echo "next: 'lake-skeleton.sh seed' to generate fixtures, then 'verify'"
    ;;

  seed)
    # NOT safe to re-run once real data can share this catalog (system_3
    # #10513: a 2026-11-02 reseed silently destroyed six real financial
    # records' catalog rows three days after they were loaded, because this
    # comment used to say the opposite). fixtures.py refuses on its own if
    # asset_inventory/ingest_runs hold a non-fixture dataset_id, but that is
    # the backstop, not the premise -- the real fix is giving fixtures their
    # own catalog/bucket so this verb never shares one with real data again.
    #
    # Refuses in a shell that carries a ceremony fingerprint (system_3 #10852,
    # security c67605/c67621 on #10777). seed is the one verb that skips
    # stage_real_kek, so its LAKE_KEK_HEX reaches compose's env interpolation
    # and lands in a container's environment on the unencrypted root disk.
    # That is fine for the synthetic key it is meant for. A fingerprint in the
    # environment means a real-key shell (the synthetic seed never sets one),
    # so a seed from there could put the real KEK on disk and encrypt fixtures
    # under it.
    if [ -n "${LAKE_KEK_FINGERPRINT:-}" ]; then
      echo "refusing: LAKE_KEK_FINGERPRINT is set, so this shell may hold the real KEK," \
           "which seed would hand to docker unstaged. Open a fresh terminal, or run" \
           "'unset LAKE_KEK_HEX LAKE_KEK_FINGERPRINT', then seed again." >&2
      exit 1
    fi
    compose --profile client run --rm duckdb /work/fixtures.py
    ;;

  ingest)
    # The real-data ingest runner (#4271 / #4238-B1). Separate verb, separate
    # script: `seed` writes obviously-synthetic fixtures; this one writes the
    # operator's actual bytes. Neither is safe to re-run carelessly once both
    # can share one catalog -- see `seed`'s own comment above.
    #
    # The manifest's own directory is mounted read-only at /source, so relative
    # record paths inside the manifest resolve exactly as they do on the host.
    # Read-only is not a formality: an ingest that could write to the source
    # tree could damage the only copy of the data it is reading.
    manifest="${2:-}"
    if [ -z "$manifest" ] || [ ! -f "$manifest" ]; then
      echo "usage: lake-skeleton.sh ingest <manifest.json> [--dry-run]" >&2
      exit 1
    fi
    shift 2
    manifest_dir="$(cd "$(dirname "$manifest")" && pwd)"
    # Exported rather than prefixed onto the call: `compose` is a shell
    # function here, and a prefix assignment on a function is not reliably
    # exported to the docker process that has to interpolate it.
    export LAKE_INGEST_SOURCE="$manifest_dir"
    compose --profile client run --rm duckdb \
      /work/ingest.py "/source/$(basename "$manifest")" "$@"
    ;;

  promote)
    # The staging promotion runner (#9546-A2). A separate verb from `ingest`:
    # it takes no manifest path, because it reads what it promotes from the
    # staging bucket itself rather than from a host-mounted source tree.
    #
    # Two modes (system_3 #12233, design c80735 on #12233):
    #   promote --normal-only  what cron runs every 5 minutes. No key: it runs
    #                          in `promoter-normal`, which has no KEK mount and
    #                          no KEK variable, and the runner calls no loader.
    #                          Every `high` upload stays staged and untouched.
    #   promote                the keyed run, in `duckdb`, as before.
    # The promotion lock is already held here: it is taken above
    # `stage_real_kek`, see there.
    shift
    # The image and the code change together (security c97160 condition 2 on
    # system_3 #14737): auto-pull moves scripts/ within 5 minutes of a merge,
    # but `compose run` builds only when the image is absent, so a runner that
    # imports a new dependency would fail every 5 minutes on the old image.
    # The build is cached and quick when nothing changed. `promoter-normal`
    # and `duckdb` share the image, so one build serves both modes. A build
    # that fails stops here: nothing runs on the image from before.
    if ! compose --progress quiet --profile client build -q promoter-normal >/dev/null; then
      echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) promote: refused; the lake client image did not" \
           "build, so nothing ran on the image from before" >&2
      exit 1
    fi
    if [ "$promote_normal_only" = "1" ]; then
      # `--progress quiet`: the cron log keeps the runner's one line per run,
      # not compose's container-state lines every 5 minutes.
      compose --progress quiet --profile client run --rm promoter-normal /work/promote.py "$@"
    else
      compose --profile client run --rm duckdb /work/promote.py "$@"
    fi
    ;;

  link-gmail)
    # The Gmail attachment linker (system_3 #11557; security c75385 A6 as
    # amended in c75393): one run's links.json into gmail_attachment_links.
    # Its own service, holding only the linker's catalog role. Run by
    # scripts/gmail/gmail_pull_and_ingest.sh after a fully successful ingest,
    # never before. Only the file itself is mounted, read-only, at
    # /source/links.json; never its run directory, which holds the export and
    # the attachment blobs (security c75631 on #12146).
    links="${2:-}"
    if [ -z "$links" ] || [ ! -f "$links" ]; then
      echo "usage: lake-skeleton.sh link-gmail <links.json>" >&2
      exit 1
    fi
    export GMAIL_LINK_FILE="$(cd "$(dirname "$links")" && pwd)/$(basename "$links")"
    compose --profile client run --rm gmail-linker /work/lake_gmail_link.py /source/links.json
    ;;

  list-staged)
    # The staging lister (system_3 #11615): what waits in staging, mirrored
    # into the catalog's staged_uploads. Its own service, holding only its own
    # key and catalog role; cron runs it every 5 minutes. Its output carries
    # counts and upload ids only.
    compose --profile client run --rm staging-lister /work/list_staged.py
    ;;

  verify)
    verify_rc=0
    compose --profile client run --rm duckdb /work/verify.py || verify_rc=$?
    echo
    holder_network_check || verify_rc=1
    exit "$verify_rc"
    ;;

  gmail-holder-up)
    # Build and start the Gmail key holder (system_3 #14171). It then awaits
    # the key: run lake-key-load. Refuses first, changing nothing, when what
    # the holder mounts or needs is missing: a missing bind source would be
    # created by dockerd as an empty root-owned directory.
    #
    # The fingerprint comes from this shell, as for explorer-decrypt-up and
    # lake-key-load (system_3 #15332). compose interpolates it into the
    # holder's container config; restart: unless-stopped keeps it there, and
    # only this verb recreates the holder.
    fingerprint_preflight gmail-holder-up
    secrets="${GMAIL_SECRETS_DIR:-$HOME/secrets}"
    staging="${GMAIL_STAGING_DIR:-/data/gmail}"
    for path in "$secrets/gmail" "$staging"; do
      if [ ! -d "$path" ]; then
        echo "refusing: $path does not exist; the holder mounts it. Nothing was started." >&2
        exit 1
      fi
    done
    if [ ! -f "$secrets/gmail-oauth-client.json" ]; then
      echo "refusing: $secrets/gmail-oauth-client.json does not exist; the holder mounts it." \
           "Nothing was started." >&2
      exit 1
    fi
    for var in LAKE_S3_GMAIL_HOLDER_ACCESS_KEY LAKE_S3_GMAIL_HOLDER_SECRET_KEY \
               LAKE_CATALOG_GMAIL_INGEST_DSN LAKE_CATALOG_GMAIL_LINKER_DSN; do
      value="$(env_get "$ENV_FILE" "$var")"
      if [ -z "$value" ] || [ "$value" = "pending" ]; then
        echo "refusing: $var is not set in $ENV_FILE (run '$0 up' first). Nothing was started." >&2
        exit 1
      fi
    done
    compose --profile gmail-holder build -q gmail-holder
    # garage and catalog join gmail_holder: if they were started before that
    # network existed in this file, this recreates them (a short lake restart).
    GMAIL_HOLDER_UID="$(id -u)" GMAIL_HOLDER_GID="$(id -g)" \
      compose --profile gmail-holder up -d gmail-holder
    tries=0
    state=""
    until state="$(holder_gmail_holder_state)"; [ "${state%% *}" = "awaiting_key" ] || [ "${state%% *}" = "loaded" ]; do
      tries=$((tries + 1))
      if [ "$tries" -gt 30 ]; then
        echo "the holder did not report a state within 60 s; its log (ids and counts only):" >&2
        compose --profile gmail-holder logs --tail 20 gmail-holder >&2 || true
        exit 1
      fi
      sleep 2
    done
    echo "gmail-holder: ${state}. Load the key with: LAKE_KEK_FINGERPRINT=<fingerprint> $0 lake-key-load"
    ;;

  verify-at-rest)
    # One combined verdict over both layers (#4273-B1): layer 1 (LUKS) is
    # checked HERE, on the host, as this user — cryptsetup/findmnt/lsblk see
    # the block device and dm-crypt state the client container cannot; layer 2
    # (the catalog + object-store claims) runs INSIDE the client container,
    # via the #4299 checker, against LAKE_CATALOG_DSN and Garage. One script
    # cannot make both claims — see #4273-B1's task body — so this verb runs
    # both and combines their exit codes rather than picking one.
    echo "=== layer 1 (LUKS) ==="
    layer1_rc=0
    layer1_check_all "$ROOT" "$DATA_DIR" || layer1_rc=$?
    echo
    echo "=== layer 2 (catalog + object store, #4299) ==="
    layer2_rc=0
    # Build the client image as its own step (#4475, was a pinned-digest pull
    # per #4525/#4301 F6): the duckdb service builds locally from
    # Dockerfile-LakeDuckDB, so `compose run` would build it inline and a build
    # failure would surface as "layer 2 failed" with the build noise mixed into
    # the harness's report. Building first makes "the image could not be built"
    # its own sentence, distinct from "the harness ran and said NOT GREEN" —
    # both are NOT GREEN, but only one of them is a finding about the lake.
    if compose --profile client build -q duckdb; then
      compose --profile client run --rm duckdb /work/verify_at_rest.py || layer2_rc=$?
    else
      echo "  [FAIL] layer 2: the client image could not be built from Dockerfile-LakeDuckDB" \
           "— the harness did not run, so nothing about the lake was verified"
      layer2_rc=1
    fi
    echo
    echo "=== combined verdict ==="
    if [ "$layer1_rc" -eq 0 ] && [ "$layer2_rc" -eq 0 ]; then
      echo "  GREEN — layer 1 engaged and layer 2's catalog/object-store checks (0-7, #4299/#4524) are green."
      exit 0
    fi
    [ "$layer1_rc" -ne 0 ] && echo "  layer 1: NOT GREEN (see above)"
    [ "$layer2_rc" -ne 0 ] && echo "  layer 2: NOT GREEN (see above)"
    echo "  NOT GREEN"
    exit 1
    ;;

  explorer-env)
    case "${2:-check}" in
      check) explorer_env_check ;;
      sync) explorer_env_sync ;;
      *)
        echo "usage: lake-skeleton.sh explorer-env [check|sync]" >&2
        exit 1
        ;;
    esac
    ;;

  rotate-explorer-drive)
    # A new explorer_drive password, as rotate-explorer-ro does for explorer_ro
    # (security c89672 on #14088, C1.2). bootstrap_drive re-runs drive.sql,
    # which changes nothing on a current catalog, then sets the password.
    wait_healthy catalog
    env_set LAKE_CATALOG_DRIVE_PASSWORD pending
    bootstrap_drive
    echo "rotated: explorer_drive has a new password, in the catalog and in $ENV_FILE."
    echo "explorer-api cannot open new drive connections until it has it. Now run:"
    echo "  $0 explorer-env sync"
    echo "and recreate explorer-api: explorer-decrypt-up if it decrypts (docs/LAKE_SKELETON.md),"
    echo "otherwise: docker compose --profile explorer up -d --force-recreate explorer-api"
    ;;

  rotate-explorer-ro)
    # A new explorer_ro password, for when the old one may have leaked (system_3
    # #11381; security c69918 on #11368). bootstrap_catalog_role does the work:
    # 'pending' makes it generate a password (openssl's stdout, captured into a
    # variable), ALTER the role over psql's stdin, and write the password and
    # the DSN with env_set. No step puts the value in an argv or on the screen.
    # The catalog must be up first, so a refusal leaves the env file untouched.
    wait_healthy catalog
    env_set LAKE_CATALOG_RO_PASSWORD pending
    bootstrap_catalog_role
    echo "rotated: explorer_ro has a new password, in the catalog and in $ENV_FILE."
    echo "explorer-api cannot open new catalog connections until it has it. Now run:"
    echo "  $0 explorer-env sync"
    echo "and recreate explorer-api: explorer-decrypt-up if it decrypts (docs/LAKE_SKELETON.md),"
    echo "otherwise: docker compose --profile explorer up -d --force-recreate explorer-api"
    ;;

  explorer-decrypt-up)
    # Turn decrypt-on-read on for the deploy's explorer-api and hand it the
    # operator's KEK (system_3 #12965; security c76709 on #12234). The key
    # never sits in a file, an environment variable or an argv:
    #   1. it is typed here, at a terminal, into an unexported variable;
    #   2. it is checked against the ceremony fingerprint on a pipe;
    #   3. explorer-api is recreated with decrypt on and NO key: it comes up
    #      healthy, serving everything but encrypted objects;
    #   4. the key is piped into `accept_key` inside the container, which
    #      hands it over a container-private socket (aspirant-explorer's
    #      app/key_intake.py);
    #   5. it says "delivered" only when /health reads `loaded` with the
    #      fingerprint's first 4 characters.
    # The dispatcher above skips stage_real_kek for this verb, so no key file
    # is staged, and the verb refuses a key in the environment outright.
    # Steps 1 and 2 are key_preflight and key_read_checked, shared with
    # lake-key-load (#14103).
    key_preflight explorer-decrypt-up
    key_read_checked

    # One writer of explorer-api at a time (system_3 #12203, security c75726
    # condition 3 on #12202): the host-side unit that brings an exited
    # decrypt-on container back with decrypt off takes this same lock.
    if ! explorer_api_lock; then
      _decrypt_unset
      echo "refusing: $lock_file is held, so explorer-api is being brought back" \
           "with decrypt off right now. Run this verb again in a few minutes." >&2
      exit 1
    fi

    # Decrypt on, and no key: healthy means up and awaiting the key.
    # EXPLORER_DECRYPT on this one call only, never exported. No
    # EXPLORER_API_RESTART, not even a caller's: the compose default
    # `unless-stopped` applies, so a crash, a daemon restart or a reboot
    # brings explorer-api straight back decrypt-on and awaiting its key,
    # holding none (security c83183 on system_3 #13250).
    deploy_dir="${ASPIRANT_DEPLOY_DIR:-$SRC_DIR}"
    if ! (cd "$deploy_dir" && env -u EXPLORER_API_RESTART EXPLORER_DECRYPT=1 \
          docker compose --profile explorer up -d --wait --wait-timeout 180 \
          --force-recreate --no-deps explorer-api); then
      _decrypt_unset
      echo "explorer-api did not become healthy with decrypt on. Its key was not" \
           "sent. Bring it back with decrypt off: (cd $deploy_dir && docker compose" \
           "--profile explorer up -d --force-recreate explorer-api)" >&2
      exit 1
    fi

    accept_rc=0
    holder_explorer_api_deliver || accept_rc=$?
    _decrypt_unset
    if [ "$accept_rc" -ne 0 ]; then
      echo "explorer-api refused the key (accept_key exit $accept_rc). It is up and" \
           "serves everything but encrypted objects, which get a 503 until a key" \
           "is delivered. Nothing was recreated; run this verb again." >&2
      exit 1
    fi

    # Delivery is confirmed by the service's state, not by the exit code alone.
    health="$(holder_explorer_api_state)"
    if [ "$health" != "loaded ${fpr:0:4}" ]; then
      echo "explorer-api did not confirm the key: /health reads '${health:-nothing}'," \
           "expected 'loaded ${fpr:0:4}'. Run this verb again." >&2
      exit 1
    fi
    echo "delivered: explorer-api decrypts with the key ${fpr:0:4}…; it holds it in"
    echo "memory only. A crash, a daemon restart or a reboot brings explorer-api back"
    echo "awaiting its key: it serves everything but encrypted objects, which get a"
    echo "503. Run 'lake-key-load' to recover. A plain recreate (an 'up', an"
    echo "auto-pull) brings it back with decrypt off; run this verb again for that."
    ;;

  lake-key-load)
    # After a restart, the operator types the KEK once and every holder that is
    # awaiting it gets it (system_3 #14103; security c83518 condition 2 on
    # #12990: one entry, not one per holder). Read and checked as
    # explorer-decrypt-up reads it; then, for each name in KEY_HOLDERS:
    #   awaiting_key           the key is piped in, and "delivered" is said
    #                          only when the holder reads `loaded <prefix>`;
    #   loaded, this key       already loaded; nothing is sent;
    #   loaded, another key    named; nothing is sent, nothing is replaced;
    #   off, or no answer      named and skipped: the holder is not running,
    #                          or runs without the key by design.
    # Nothing is recreated and nothing is retried. Exit 1 if any holder that
    # was awaiting the key did not end up with it, or holds another key.
    key_preflight lake-key-load
    key_read_checked
    deploy_dir="${ASPIRANT_DEPLOY_DIR:-$SRC_DIR}"
    load_failed=0
    load_delivered=0
    for holder in "${KEY_HOLDERS[@]}"; do
      hfn="holder_${holder//-/_}"
      health="$("${hfn}_state")"
      state="${health%% *}"
      prefix="${health#* }"
      case "$state" in
        loaded)
          if [ "$prefix" = "${fpr:0:4}" ]; then
            echo "$holder: already loaded with the key ${fpr:0:4}…; nothing sent"
          else
            echo "$holder: holds another key (${prefix:-no prefix}…), not ${fpr:0:4}…;" \
                 "nothing sent. Restart it to clear that key, then run this verb again." >&2
            load_failed=1
          fi
          continue
          ;;
        awaiting_key) ;;
        off)
          echo "$holder: runs without the key (decrypt off); skipped"
          continue
          ;;
        *)
          echo "$holder: does not answer (not running?); skipped"
          continue
          ;;
      esac

      # explorer-api's host-side unit brings it back decrypt-off under this
      # lock (#12203): no key goes into a container that is being replaced.
      if [ "$holder" = "explorer-api" ]; then
        if ! explorer_api_lock; then
          echo "$holder: $lock_file is held, so it is being brought back with" \
               "decrypt off right now; nothing sent. Run this verb again in a few minutes." >&2
          load_failed=1
          continue
        fi
      fi

      accept_rc=0
      "${hfn}_deliver" || accept_rc=$?
      if [ "$holder" = "explorer-api" ]; then exec 8>&-; fi
      if [ "$accept_rc" -ne 0 ]; then
        echo "$holder: refused the key (exit $accept_rc); it still awaits one." >&2
        load_failed=1
        continue
      fi
      # Delivery is confirmed by the holder's state, not by its exit code alone.
      health="$("${hfn}_state")"
      if [ "$health" != "loaded ${fpr:0:4}" ]; then
        echo "$holder: did not confirm the key: it reads '${health:-nothing}'," \
             "expected 'loaded ${fpr:0:4}'." >&2
        load_failed=1
        continue
      fi
      echo "$holder: delivered, the key ${fpr:0:4}…, held in memory only"
      load_delivered=$((load_delivered + 1))
    done
    _decrypt_unset
    if [ "$load_failed" -ne 0 ]; then
      echo "lake-key-load: not every holder has the key; see above. Run this verb again." >&2
      exit 1
    fi
    echo "lake-key-load: delivered to $load_delivered holder(s); the key is unset here."
    ;;
  status)
    compose ps
    echo
    echo "published host ports (expect none):"
    docker ps --filter "label=com.docker.compose.project=$PROJECT" --format '{{.Names}}: {{.Ports}}'
    echo
    du -sh "$ROOT" 2>/dev/null || echo "$ROOT does not exist"
    case "$(realpath -m -- "$DATA_DIR")/" in
      "$(realpath -m -- "$ROOT")"/*) ;;
      *) du -sh "$DATA_DIR" 2>/dev/null || echo "$DATA_DIR does not exist" ;;
    esac
    ;;

  down)
    compose down
    echo "stack stopped; data retained at $ROOT and $DATA_DIR"
    ;;

  move)
    move_lake || exit 1
    ;;

  backup)
    backup_lake || exit 1
    ;;

  restore-test)
    restore_test "${2:-data}"
    exit $?
    ;;

  move-layers)
    move_layers || exit 1
    ;;

  restore-rows)
    restore_rows "${@:2}" || exit 1
    ;;

  remove-old-buckets)
    remove_old_buckets || exit 1
    ;;

  destroy)
    # The guard runs before anything is stopped: a refusal changes nothing.
    destroy_root="$(destroy_check)" || exit 1
    compose down -v --remove-orphans || true
    # Postgres and Garage write as root/postgres inside the containers, so the
    # scratch tree is not owned by the invoking user. The resolved path, so
    # the checked directory is the deleted one.
    sudo rm -rf -- "$destroy_root"
    echo "destroyed: containers, volumes, and $destroy_root"
    ;;

  *)
    sed -n '3,58p' "${BASH_SOURCE[0]}"
    exit 1
    ;;
esac
