#!/usr/bin/env bash
#
# Drive the phase-0 lake skeleton (DATA_LAKE_DESIGN.md §11.1).
#
#   lake-skeleton.sh up        bring the stack up and bootstrap bucket + key
#   lake-skeleton.sh seed      generate the obviously-synthetic fixture set
#   lake-skeleton.sh ingest M  load REAL records from source manifest M (#4271)
#   lake-skeleton.sh promote   promote verified staged uploads into bronze (#9546-A2)
#   lake-skeleton.sh promote --normal-only
#                              the same for uploads that need no key, loading
#                              none (system_3 #12233; run every 5 minutes by cron)
#   lake-skeleton.sh list-staged
#                              mirror what waits in staging into the catalog
#                              (system_3 #11615; run every 5 minutes by cron)
#   lake-skeleton.sh verify    run the acceptance checks (bucket + catalog)
#   lake-skeleton.sh verify-at-rest
#                              prove data on disk is envelope-encrypted (#4273)
#   lake-skeleton.sh explorer-env [check|sync]
#                              compare (or copy) the explorer's credentials
#                              into the deploy .env (system_3 #9074)
#   lake-skeleton.sh rotate-explorer-ro
#                              give explorer_ro a new password (#11381)
#   lake-skeleton.sh explorer-decrypt-up
#                              recreate explorer-api with decrypt-on-read (#10777)
#   lake-skeleton.sh status    show containers, published ports, and disk use
#   lake-skeleton.sh down      stop the stack, keep the scratch data
#   lake-skeleton.sh destroy   stop the stack and delete every byte it owns,
#                              unless it may hold real data (system_3 #12471)
#
# `destroy` was the point, not an afterthought: under §11.0 this stack ran
# before encryption existed, so its safety rested on being genuinely
# disposable. It is no longer disposable: since 2026-10-30 it holds the
# operator's real records, the only copy on one unmirrored disk (#11565). So
# `destroy` now clears only a skeleton that is empty or provably fixture-only,
# and anything else only on an explicit, path-naming confirmation. See
# destroy_check below.
#
# All state lives under $LAKE_SKELETON_ROOT (default /scratch/lake-skeleton) —
# the scratch spindle, never /data, which is reserved for the real lake.

set -euo pipefail

ROOT="${LAKE_SKELETON_ROOT:-/scratch/lake-skeleton}"
PROJECT="aspirant-lake-skeleton"
BUCKET="${LAKE_S3_BUCKET:-lake-skeleton-bronze}"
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

# The upload staging bucket and the explorer's WRITE-ONLY key on it (system_3
# #4121-B, #9601).
#
# Uploads need a key that can write, and Garage grants per key per BUCKET with
# no prefix ACL: a write key on bronze could overwrite any sealed blob. So the
# fence is a separate bucket. The explorer can write only there, and the ingest
# runner stays the only writer to bronze (#4121 c55765 F2, operator c57337).
#
# Write-only, not read-write: sensitivity=high uploads wait in staging,
# unwrapped, until the operator-attended promotion run (#4121-E). A key that
# cannot read staging cannot hand them back out of a compromised explorer-api.
# Measured on Garage v2.3.0 (2026-11-02): such a key can create, upload,
# complete and abort a multipart upload, and is denied ListParts, so resume
# keeps its own part ledger (#9547 c59028).
STAGING_BUCKET="${LAKE_S3_STAGING_BUCKET:-lake-skeleton-staging}"
STAGING_KEY_NAME="lake-skeleton-explorer-staging-wo"

# The staging lister's key and catalog role (system_3 #11615; security c71659
# on #11611, c71693 on #11615). An unattended job lists staging every few
# minutes into two catalog tables, so the explorer can show what is waiting.
# It gets a key of its own, READ on staging only: Garage has no list-only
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

ENV_FILE="$ROOT/lake-skeleton.env"

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE_FILE="$SRC_DIR/docker-compose.lake-skeleton.yml"

# Refuse to run against the real lake's volume. This is a structural stop, not
# a warning: the whole re-sequencing in §11.0 is only safe while the skeleton
# cannot touch /data.
case "$ROOT" in
  /data|/data/*)
    echo "refusing: LAKE_SKELETON_ROOT=$ROOT is on the real lake's volume (§11.0)" >&2
    exit 1
    ;;
esac

compose() {
  docker compose -p "$PROJECT" -f "$COMPOSE_FILE" --env-file "$ENV_FILE" "$@"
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
  docker exec -e GARAGE_CONFIG_FILE=/etc/garage/garage.toml lake-skeleton-garage /garage "$@"
}

catalog_psql() {
  docker exec -i lake-skeleton-catalog \
    psql -v ON_ERROR_STOP=1 -U ducklake -d lake_catalog_skeleton "$@"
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
  mkdir -p "$ROOT"/{config,garage/meta,garage/data,catalog,promote-spool}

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
LAKE_S3_BUCKET=$BUCKET
LAKE_CATALOG_PASSWORD=$(openssl rand -hex 24)
# Filled in by 'up' once Garage issues the keys.
LAKE_S3_ACCESS_KEY=pending
LAKE_S3_SECRET_KEY=pending
# The explorer's read-only pair — read by docker-compose.yml's explorer-api.
EXPLORER_S3_ACCESS_KEY=pending
EXPLORER_S3_SECRET_KEY=pending
# The explorer's write-only pair on the staging bucket (#9601).
LAKE_S3_STAGING_BUCKET=$STAGING_BUCKET
EXPLORER_S3_STAGING_ACCESS_KEY=pending
EXPLORER_S3_STAGING_SECRET_KEY=pending
# The staging lister's read-on-staging pair and catalog role (#11615).
LAKE_S3_STAGING_LISTER_ACCESS_KEY=pending
LAKE_S3_STAGING_LISTER_SECRET_KEY=pending
LAKE_CATALOG_STAGING_LISTER_PASSWORD=pending
LAKE_CATALOG_STAGING_LISTER_DSN=pending
# The Gmail attachment linker's catalog role (#11557).
LAKE_CATALOG_GMAIL_LINKER_PASSWORD=pending
LAKE_CATALOG_GMAIL_LINKER_DSN=pending
LAKE_CATALOG_RO_PASSWORD=pending
LAKE_CATALOG_RO_DSN=pending
EOF
    chmod 600 "$ENV_FILE"
  fi
}

wait_healthy() {
  local svc="$1" tries=0
  until [ "$(docker inspect -f '{{.State.Health.Status}}' "lake-skeleton-$svc" 2>/dev/null)" = "healthy" ]; do
    tries=$((tries + 1))
    [ "$tries" -gt 60 ] && { echo "timed out waiting for $svc" >&2; return 1; }
    sleep 2
  done
}

bootstrap_garage() {
  # The staging bucket must never BE bronze. With the two names equal, the
  # grants below would give the explorer's write key bronze and then take it
  # back, safe only by the order of two lines. Refuse instead (security review,
  # #9601 c59052).
  if [ "$STAGING_BUCKET" = "$BUCKET" ]; then
    echo "refusing: LAKE_S3_STAGING_BUCKET equals LAKE_S3_BUCKET ('$BUCKET'); staging must be its own bucket" >&2
    return 1
  fi

  # A fresh Garage node has no layout, and without a layout the S3 API answers
  # nothing. Assigning it is idempotent-by-check rather than by nature: applying
  # a layout twice bumps the version, so only do it when there are no roles yet.
  if ! garage_cli layout show 2>/dev/null | grep -q "$BUCKET" && \
     ! garage_cli status 2>/dev/null | grep -qE '^\s*[0-9a-f]{16}\s+.*\s(dc1)\s'; then
    local node_id
    node_id="$(garage_cli node id -q 2>/dev/null | cut -d@ -f1)"
    if [ -n "$node_id" ] && ! garage_cli layout show 2>/dev/null | grep -q "$node_id"; then
      garage_cli layout assign -z dc1 -c 50G "$node_id" >/dev/null
      garage_cli layout apply --version 1 >/dev/null
    fi
  fi

  garage_cli bucket info "$BUCKET" >/dev/null 2>&1 || garage_cli bucket create "$BUCKET" >/dev/null

  if ! garage_cli key info "$KEY_NAME" >/dev/null 2>&1; then
    garage_cli key create "$KEY_NAME" >/dev/null
    garage_cli bucket allow --read --write "$BUCKET" --key "$KEY_NAME" >/dev/null
  fi

  # The explorer's key: --read, and deliberately no --write.
  #
  # Re-granted on every run even when the key already exists. Creation and
  # permission are separate operations in Garage, so a key that exists proves
  # nothing about what it is allowed to do — and `--read` is idempotent, so
  # asserting it costs nothing and closes the window where a key was created
  # here and widened elsewhere.
  if ! garage_cli key info "$RO_KEY_NAME" >/dev/null 2>&1; then
    garage_cli key create "$RO_KEY_NAME" >/dev/null
  fi
  garage_cli bucket allow --read "$BUCKET" --key "$RO_KEY_NAME" >/dev/null
  garage_cli bucket deny --write "$BUCKET" --key "$RO_KEY_NAME" >/dev/null 2>&1 || true

  # The staging bucket and its write-only explorer key. Grants are re-asserted
  # every run for the same reason as above, in BOTH directions: what it may do
  # (--write on staging) and what it must not (--read on staging, anything on
  # bronze). A deny on a grant the key never held is a no-op, hence `|| true`.
  garage_cli bucket info "$STAGING_BUCKET" >/dev/null 2>&1 ||
    garage_cli bucket create "$STAGING_BUCKET" >/dev/null
  if ! garage_cli key info "$STAGING_KEY_NAME" >/dev/null 2>&1; then
    garage_cli key create "$STAGING_KEY_NAME" >/dev/null
  fi
  garage_cli bucket allow --write "$STAGING_BUCKET" --key "$STAGING_KEY_NAME" >/dev/null
  garage_cli bucket deny --read "$STAGING_BUCKET" --key "$STAGING_KEY_NAME" >/dev/null 2>&1 || true
  garage_cli bucket deny --read --write "$BUCKET" --key "$STAGING_KEY_NAME" >/dev/null 2>&1 || true
  # The ingest runner promotes out of staging (#4121-E), so it reads and deletes
  # there. It already writes bronze; this adds no new reach to bronze.
  garage_cli bucket allow --read --write "$STAGING_BUCKET" --key "$KEY_NAME" >/dev/null

  # The staging lister (#11615): READ on staging, nothing on bronze, no write
  # anywhere. Re-asserted in both directions every run, as above (c71659 1).
  if ! garage_cli key info "$LISTER_KEY_NAME" >/dev/null 2>&1; then
    garage_cli key create "$LISTER_KEY_NAME" >/dev/null
  fi
  garage_cli bucket allow --read "$STAGING_BUCKET" --key "$LISTER_KEY_NAME" >/dev/null
  garage_cli bucket deny --write "$STAGING_BUCKET" --key "$LISTER_KEY_NAME" >/dev/null 2>&1 || true
  garage_cli bucket deny --read --write "$BUCKET" --key "$LISTER_KEY_NAME" >/dev/null 2>&1 || true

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
  env_set LAKE_S3_STAGING_BUCKET "$STAGING_BUCKET"
  env_set EXPLORER_S3_STAGING_ACCESS_KEY "$st_key_id"
  env_set EXPLORER_S3_STAGING_SECRET_KEY "$st_secret"

  local li_key_id li_secret
  li_key_id="$(garage_cli key info "$LISTER_KEY_NAME" --show-secret | awk '/Key ID:/ {print $3}')"
  li_secret="$(garage_cli key info "$LISTER_KEY_NAME" --show-secret | awk '/Secret key:/ {print $3}')"
  env_set LAKE_S3_STAGING_LISTER_ACCESS_KEY "$li_key_id"
  env_set LAKE_S3_STAGING_LISTER_SECRET_KEY "$li_secret"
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
    "postgresql://$CATALOG_RO_ROLE:$pw@lake-skeleton-catalog:5432/lake_catalog_skeleton"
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
    "postgresql://$CATALOG_LISTER_ROLE:$pw@lake-skeleton-catalog:5432/lake_catalog_skeleton"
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
  pw="$(grep '^LAKE_CATALOG_GMAIL_LINKER_PASSWORD=' "$ENV_FILE" 2>/dev/null | cut -d= -f2-)"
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
    "postgresql://$CATALOG_GMAIL_LINKER_ROLE:$pw@lake-skeleton-catalog:5432/lake_catalog_skeleton"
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
# bind mounts under $ROOT. Kept as one list so the check and the compose file
# are read together when either changes.
LAYER1_DATA_DIRS=(garage/data garage/meta catalog)

# Resolve layer 1 for every data directory; return the WORST result: 1 if any
# directory failed to resolve or does not exist, else 2 if any is not
# encrypted, else 0. Three PASS lines are the claim; anything less is not.
layer1_check_all() {
  local root="$1" rel dir rc worst=0 engaged=0
  for rel in "${LAYER1_DATA_DIRS[@]}"; do
    dir="$root/$rel"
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
  "LAKE_S3_STAGING_BUCKET=LAKE_S3_STAGING_BUCKET"
  "EXPLORER_S3_STAGING_ACCESS_KEY=EXPLORER_S3_STAGING_ACCESS_KEY"
  "EXPLORER_S3_STAGING_SECRET_KEY=EXPLORER_S3_STAGING_SECRET_KEY"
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
destroy_check() {
  local root entry name depth
  root="$(realpath -m -- "$ROOT")" || { echo "refusing: cannot resolve $ROOT" >&2; return 1; }
  case "$root" in
    /data|/data/*)
      echo "refusing: $root is on the real lake's volume (§11.0)" >&2
      return 1
      ;;
  esac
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
      catalog|config|garage|promote-spool|lake-skeleton.env|deploy-env.bak-*|"$FIXTURES_MARKER") ;;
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
    ""|up|seed|verify|verify-at-rest|status|down|destroy) ;;
    *) rm -f -- "$ROOT/$FIXTURES_MARKER" ;;
  esac
}

# Test-mode escape hatch: source this file with ASPIRANT_LAKE_SKELETON_LIB=1 to
# get the pure helpers without dispatching a verb. Mirrors the same hatch in
# auto-pull.sh so the two test suites read alike.
if [ "${ASPIRANT_LAKE_SKELETON_LIB:-0}" = "1" ]; then
  return 0 2>/dev/null || true
fi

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
  promote_lock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/lake-promote.lock"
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

# Structural, not per-verb (#10492): every verb below that can reach `compose`
# with a real KEK loaded gets the tmpfs-file guard, so a future verb cannot
# forget it the way `promote` and `verify-at-rest` did. `seed` is the one
# exception — it never takes a real key, and #10354 made that exemption
# deliberate (its synthetic LAKE_KEK_HEX is tests-and-skeleton-only and must
# keep reaching `compose`'s env interpolation unstaged). A no-op when
# LAKE_KEK_HEX is unset.
if [ "${1:-}" != "seed" ]; then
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
    wait_healthy garage
    bootstrap_catalog_role
    bootstrap_staging_lister_role
    bootstrap_gmail_linker_role
    echo "lake skeleton up — bucket '$BUCKET' on $ROOT (credentials in $ENV_FILE)"
    echo "explorer read-only credentials issued: '$RO_KEY_NAME' + catalog role '$CATALOG_RO_ROLE'"
    echo "explorer write-only staging key issued: '$STAGING_KEY_NAME' on bucket '$STAGING_BUCKET'"
    echo "staging lister issued: '$LISTER_KEY_NAME' (read on staging) + catalog role '$CATALOG_LISTER_ROLE'"
    echo "gmail linker issued: catalog role '$CATALOG_GMAIL_LINKER_ROLE' (INSERT on gmail_attachment_links only)"
    echo "their read-only-ness is PROVEN by 'verify', not asserted here — run it next"
    echo "explorer credentials in $DEPLOY_ENV_FILE:"
    explorer_env_check ||
      echo "  stale: run 'lake-skeleton.sh explorer-env sync', then recreate explorer-api"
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
    compose --profile client run --rm duckdb /work/verify.py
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
    layer1_check_all "$ROOT" || layer1_rc=$?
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
    # Turn decrypt-on-read on for the deploy's explorer-api with the operator's
    # KEK (system_3 #10777; security c64754 on #8814). `stage_real_kek`, called
    # above for every verb but `seed`, has already written LAKE_KEK_HEX to a
    # 0600 file on tmpfs, exported its path as LAKE_KEK_FILE_HOST, unset
    # LAKE_KEK_HEX, and set the EXIT trap that deletes the file.
    # docker-compose.yml's explorer-api reads only that path: decrypt on, the
    # file mounted read-only, and no key in the container's environment.
    if [ -z "${LAKE_KEK_FILE_HOST:-}" ]; then
      echo "refusing: no key staged. Run it in a subshell, so the key leaves no trace" \
           "in your terminal: ( read -rs LAKE_KEK_HEX; export LAKE_KEK_HEX;" \
           "export LAKE_KEK_FINGERPRINT=<fingerprint>; $0 explorer-decrypt-up )" >&2
      exit 1
    fi
    # Required, not optional: with the ceremony fingerprint, a mistyped or
    # wrong key is a refusal to boot rather than a key that decrypts nothing.
    if [ -z "${LAKE_KEK_FINGERPRINT:-}" ]; then
      echo "refusing: LAKE_KEK_FINGERPRINT is not set (the ceremony fingerprint," \
           "sha256(KEK)[:16])" >&2
      exit 1
    fi
    export LAKE_KEK_FINGERPRINT
    # One writer of explorer-api at a time (system_3 #12203, security c75726
    # condition 3 on #12202): the host-side unit that brings an exited
    # decrypt-on container back with decrypt off takes this same lock, so it
    # never recreates the container under this verb's start or under the
    # refused-key recovery below. Held until the verb exits. On the runtime
    # tmpfs, beside the staged key, so a reboot leaves no stale lock.
    lock_file="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/explorer-api-decrypt.lock"
    exec 8>"$lock_file"
    if ! flock -n 8; then
      echo "refusing: $lock_file is held, so explorer-api is being brought back" \
           "with decrypt off right now. Run this verb again in a few minutes." >&2
      exit 1
    fi
    # The deploy checkout's own compose run, as the operator's plain `up`, so
    # its project name and override file apply. --wait returns once the
    # service is healthy. uvicorn serves /health only after the startup hook
    # loaded the key, so healthy means the key is in memory and the file may
    # go. A wrong or unreadable key never reaches healthy.
    #
    # EXPLORER_API_RESTART=no on this one call, never exported (#12203): once
    # the key file is deleted dockerd cannot restart this container anyway,
    # so it stays exited, for the host-side unit to recreate with decrypt off
    # (docker-compose.yml, explorer-api's `restart:`). The recovery below
    # runs without it and gets `unless-stopped` back.
    deploy_dir="${ASPIRANT_DEPLOY_DIR:-$SRC_DIR}"
    if ! (cd "$deploy_dir" && EXPLORER_API_RESTART=no docker compose --profile explorer up -d \
          --wait --wait-timeout 180 --force-recreate --no-deps explorer-api); then
      # A refused key must not leave the explorer down (system_3 #12202: a
      # mistyped key stopped it for 18h, and every restart then failed on the
      # deleted key file). Recover here, with decrypt off, under security's
      # c75726 conditions: delete the key first, and recreate with neither
      # LAKE_KEK_FILE_HOST nor LAKE_KEK_FINGERPRINT, so compose interpolates
      # decrypt off and mounts /dev/null. The request still failed: exit 1.
      # Nor EXPLORER_API_RESTART (#12203), should the caller's shell export
      # it: the decrypt-off container restarts as `unless-stopped`.
      echo "explorer-api did not become healthy with the key (a wrong key or" \
           "fingerprint refuses to boot)." >&2
      _cleanup_kek_file
      if (cd "$deploy_dir" && env -u EXPLORER_API_RESTART -u LAKE_KEK_FILE_HOST -u LAKE_KEK_FINGERPRINT \
            docker compose --profile explorer up -d --wait --wait-timeout 180 \
            --force-recreate --no-deps explorer-api); then
        echo "explorer-api is back up with decrypt off. Run this verb again with the right key." >&2
      else
        echo "explorer-api did not come back with decrypt off either. By hand:" \
             "(cd $deploy_dir && docker compose --profile explorer up -d" \
             "--force-recreate explorer-api)" >&2
      fi
      exit 1
    fi
    echo "explorer-api is up with decrypt-on-read. The staged key file is deleted on"
    echo "the host; the mount keeps it readable inside explorer-api until it stops"
    echo "(docs/LAKE_SKELETON.md). A recreate (a plain 'up', an"
    echo "auto-pull) brings explorer-api back with decrypt off: run this verb again."
    echo "A restart (a crash, a daemon restart, a reboot) leaves it stopped, because"
    echo "the key file is gone. scripts/explorer-decrypt-off-recover.sh, if it is in"
    echo "your crontab, brings it back with decrypt off within a few minutes, and adds"
    echo "a line to ~/.local/state/aspirant/explorer-decrypt-off.log. Without it, by hand:"
    echo "(cd $deploy_dir && docker compose --profile explorer up -d --force-recreate explorer-api)."
    ;;

  status)
    compose ps
    echo
    echo "published host ports (expect none):"
    docker ps --filter "label=com.docker.compose.project=$PROJECT" --format '{{.Names}}: {{.Ports}}'
    echo
    du -sh "$ROOT" 2>/dev/null || echo "$ROOT does not exist"
    ;;

  down)
    compose down
    echo "stack stopped; data retained at $ROOT"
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
    sed -n '3,24p' "${BASH_SOURCE[0]}"
    exit 1
    ;;
esac
