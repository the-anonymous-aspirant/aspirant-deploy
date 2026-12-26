#!/usr/bin/env bash
#
# The lake's split placement and `lake-skeleton.sh move` (system_3 #12472,
# step 1 of #11565): Garage's blocks in LAKE_SKELETON_DATA_DIR, everything
# else under LAKE_SKELETON_ROOT, the guards every verb runs first, and a move
# that starts the stack only on a copy proven equal to the old tree.
#
# Temporary directories only. No real docker and no real sudo: the fake docker
# records its calls and answers `ps` with nothing and `inspect` with
# "healthy"; the fake sudo runs its command only when every absolute path in
# it is inside this test's directory, and refuses anything else. A fake rsync
# in front of the real one can corrupt or drop a copied file, so the compare's
# refusal is tested on a planted mismatch.
#
# Usage: ./tests/lake_skeleton_move_unit.sh

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

TMPDIR_TEST="$(mktemp -d)"
# chmod first: the unreadable-target cases make directories this user cannot
# open, and rm -rf cannot clear those.
trap 'chmod -R u+rwx "$TMPDIR_TEST" 2>/dev/null; rm -rf "$TMPDIR_TEST"' EXIT
TMPDIR_TEST="$(realpath "$TMPDIR_TEST")"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "[PASS] $1"; }
bad() { FAIL=$((FAIL + 1)); echo "[FAIL] $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$2', got '$3')"; fi; }

FAKE_BIN="$TMPDIR_TEST/bin"
CALLS="$TMPDIR_TEST/calls.log"
mkdir -p "$FAKE_BIN" "$TMPDIR_TEST/run"
REAL_RSYNC="$(command -v rsync)"
cat > "$FAKE_BIN/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $* [ROOT=${LAKE_SKELETON_ROOT:-} DATA=${LAKE_SKELETON_DATA_DIR:-}]" >> "$FAKE_CALLS"
case "${1:-}" in
  inspect) echo healthy ;;
  # The catalog lock (#14737): `ps` names the catalog only when the test says
  # it runs; the lock's psql answers each try with FAKE_LOCK_ANSWER (t or f).
  ps) case "$*" in *name=^lake-skeleton-catalog\$*) [ -n "${FAKE_CATALOG_UP:-}" ] && echo c4741 ;; esac ;;
  exec) case "$*" in *PGAPPNAME=lake-promote-lock*psql*)
          while IFS= read -r line; do
            case "$line" in *pg_try_advisory_lock*)
              echo "lock-try" >> "$FAKE_CALLS"; echo "${FAKE_LOCK_ANSWER:-t}" ;; esac
          done
          echo "lock-session-ended" >> "$FAKE_CALLS" ;;
        esac ;;
esac
exit 0
EOF
cat > "$FAKE_BIN/sudo" <<'EOF'
#!/usr/bin/env bash
echo "sudo $*" >> "$FAKE_CALLS"
for a in "$@"; do
  case "$a" in
    /*) case "$a" in "$FAKE_SAFE_PREFIX"/*) ;; *)
          echo "fake sudo: refusing '$*': $a is outside the test directory" >&2
          exit 97 ;;
        esac ;;
  esac
done
exec "$@"
EOF
cat > "$FAKE_BIN/rsync" <<EOF
#!/usr/bin/env bash
"$REAL_RSYNC" "\$@" || exit \$?
dest="\${!#}"
case "\$dest" in
  */garage-data/|*/garage/data/)
    blob="\$(find "\$dest" -type f -name '*blob*' | sort | head -n 1)"
    [ -n "\${FAKE_CORRUPT:-}" ] && [ -n "\$blob" ] && printf 'x' >> "\$blob"
    [ -n "\${FAKE_DROP:-}" ] && [ -n "\$blob" ] && rm -f -- "\$blob"
    ;;
esac
exit 0
EOF
chmod +x "$FAKE_BIN/docker" "$FAKE_BIN/sudo" "$FAKE_BIN/rsync"

# An old tree as the lake holds it today: an env file from before #12472
# (its ROOT, no DATA_DIR), blocks, metadata and a catalog.
make_old() {
  local old="$1"
  rm -rf "$old"
  mkdir -p "$old"/{config,garage/meta/db,garage/data/48/29,catalog/pgdata/base,promote-spool}
  echo 'replication_factor = 1' > "$old/config/garage.toml"
  printf 'LAKE_SKELETON_ROOT=%s\nLAKE_S3_BUCKET=lake-skeleton-bronze\nLAKE_CATALOG_PASSWORD=pw\n' "$old" > "$old/lake-skeleton.env"
  chmod 600 "$old/lake-skeleton.env"
  echo 'a sealed blob' > "$old/garage/data/48/29/4829blob"
  echo 'another sealed blob' > "$old/garage/data/48/29/4830blob"
  echo 'lmdb page' > "$old/garage/meta/db/data.mdb"
  echo '16' > "$old/catalog/pgdata/PG_VERSION"
  head -c 4096 /dev/zero > "$old/catalog/pgdata/base/1259"
  ln -s base/1259 "$old/catalog/pgdata/rel-link"
}

# Runs the script with the fakes. $1: verb; the rest VAR=value pairs. Sets RC.
run() {
  local verb="$1"
  shift
  : > "$CALLS"
  RC=0
  env -u LAKE_SKELETON_ROOT -u LAKE_SKELETON_DATA_DIR "$@" \
    FAKE_CALLS="$CALLS" FAKE_SAFE_PREFIX="$TMPDIR_TEST" XDG_RUNTIME_DIR="$TMPDIR_TEST/run" \
    ASPIRANT_DEPLOY_ENV_FILE="$TMPDIR_TEST/deploy.env" PATH="$FAKE_BIN:$PATH" \
    bash ./scripts/lake-skeleton.sh "$verb" >"$TMPDIR_TEST/out.log" 2>&1 || RC=$?
}

# Every regular file's sha256 and path, relative to $1.
sums() { (cd "$1" && find . -type f -print0 | sort -z | xargs -0r sha256sum); }

OLD="$TMPDIR_TEST/scratch/lake-skeleton"
NEW="$TMPDIR_TEST/lake/lake-skeleton"
DATA="$TMPDIR_TEST/data/lake-skeleton/garage-data"

# --- 1. The split move ---------------------------------------------------------
make_old "$OLD"
before="$(sums "$OLD")"
run move LAKE_SKELETON_MOVE_FROM="$OLD" LAKE_SKELETON_ROOT="$NEW" LAKE_SKELETON_DATA_DIR="$DATA"
if [ "$RC" -eq 0 ]; then ok "split move: exit 0"; else bad "split move: rc=$RC"; cat "$TMPDIR_TEST/out.log"; fi
check "split move: the blocks are in DATA_DIR" "a sealed blob" "$(cat "$DATA/48/29/4829blob" 2>/dev/null)"
check "split move: ROOT has no garage/data" "absent" "$([ -e "$NEW/garage/data" ] && echo present || echo absent)"
check "split move: metadata and catalog are under ROOT" "lmdb page 16" \
  "$(cat "$NEW/garage/meta/db/data.mdb" "$NEW/catalog/pgdata/PG_VERSION" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"
check "split move: the symlink is copied as a symlink" "base/1259" "$(readlink "$NEW/catalog/pgdata/rel-link" 2>/dev/null)"
check "split move: the old tree is unchanged" "$before" "$(sums "$OLD")"
check "split move: the env file names the new ROOT" "LAKE_SKELETON_ROOT=$NEW" "$(grep '^LAKE_SKELETON_ROOT=' "$NEW/lake-skeleton.env")"
check "split move: the env file names the DATA_DIR" "LAKE_SKELETON_DATA_DIR=$DATA" "$(grep '^LAKE_SKELETON_DATA_DIR=' "$NEW/lake-skeleton.env")"
check "split move: the env file keeps its other keys" "LAKE_CATALOG_PASSWORD=pw" "$(grep '^LAKE_CATALOG_PASSWORD=' "$NEW/lake-skeleton.env")"
check "split move: the env file stays mode 600" "600" "$(stat -c %a "$NEW/lake-skeleton.env")"
check "split move: the marker is gone" "absent" "$([ -e "$NEW/.move-in-progress" ] && echo present || echo absent)"
down_line="$(grep -n ' down' "$CALLS" | head -n 1 | cut -d: -f1 || true)"
up_line="$(grep -n ' up -d garage catalog' "$CALLS" | head -n 1 | cut -d: -f1 || true)"
copy_line="$(grep -n '^sudo rsync' "$CALLS" | head -n 1 | cut -d: -f1 || true)"
if [ -n "$down_line" ] && [ -n "$copy_line" ] && [ -n "$up_line" ] && [ "$down_line" -lt "$copy_line" ] && [ "$copy_line" -lt "$up_line" ]; then
  ok "split move: stops, then copies, then starts"
else
  bad "split move: call order: $(tr '\n' ';' < "$CALLS")"
fi
if grep -q "down \[ROOT=$OLD DATA=$OLD/garage/data\]" "$CALLS"; then ok "split move: stops the stack from the old tree's paths"; else bad "split move: down: $(grep ' down' "$CALLS")"; fi
if grep -q "env-file $OLD/lake-skeleton.env down" "$CALLS"; then ok "split move: stops with the old env file"; else bad "split move: down's env file: $(grep ' down' "$CALLS")"; fi
if grep -q "up -d garage catalog \[ROOT=$NEW DATA=$DATA\]" "$CALLS"; then ok "split move: starts with both new paths"; else bad "split move: up: $(grep ' up -d' "$CALLS")"; fi
if grep -q 'sha256 manifest: every file matches' "$TMPDIR_TEST/out.log"; then ok "split move: reports the manifest match"; else bad "split move: no manifest line"; fi

# After the move, a verb on the new placement passes the guards.
run status LAKE_SKELETON_ROOT="$NEW" LAKE_SKELETON_DATA_DIR="$DATA"
if [ "$RC" -eq 0 ] && grep -q '^docker compose .* ps \[ROOT='"$NEW"' DATA='"$DATA"'\]' "$CALLS"; then
  ok "after the move: status runs on the new paths"
else
  bad "after the move: status rc=$RC $(cat "$TMPDIR_TEST/out.log")"
fi

# --- 2. The one-tree move (no DATA_DIR) ---------------------------------------
rm -rf "$TMPDIR_TEST/lake" "$TMPDIR_TEST/data"
make_old "$OLD"
run move LAKE_SKELETON_MOVE_FROM="$OLD" LAKE_SKELETON_ROOT="$NEW"
# move rewrote the env file's two keys, so it is compared apart from the rest.
if [ "$RC" -eq 0 ] && [ "$(sums "$OLD" | grep -v lake-skeleton.env)" = "$(sums "$NEW" | grep -v lake-skeleton.env)" ] \
   && grep -q "^LAKE_SKELETON_DATA_DIR=$NEW/garage/data$" "$NEW/lake-skeleton.env"; then
  ok "one-tree move: the copy holds the same files, the blocks in ROOT/garage/data"
else
  bad "one-tree move: rc=$RC $(cat "$TMPDIR_TEST/out.log")"
fi

# --- 3. A planted mismatch stops it before the start ---------------------------
for plant in FAKE_CORRUPT FAKE_DROP; do
  rm -rf "$TMPDIR_TEST/lake" "$TMPDIR_TEST/data"
  make_old "$OLD"
  before="$(sums "$OLD")"
  run move "$plant=1" LAKE_SKELETON_MOVE_FROM="$OLD" LAKE_SKELETON_ROOT="$NEW" LAKE_SKELETON_DATA_DIR="$DATA"
  if [ "$RC" -ne 0 ]; then ok "$plant: refused"; else bad "$plant: exit 0 on a differing copy"; fi
  if grep -q ' up -d' "$CALLS"; then bad "$plant: started the stack: $(grep ' up -d' "$CALLS")"; else ok "$plant: the stack was not started"; fi
  check "$plant: the marker stays" "present" "$([ -e "$NEW/.move-in-progress" ] && echo present || echo absent)"
  check "$plant: the env file still names the old ROOT" "LAKE_SKELETON_ROOT=$OLD" "$(grep '^LAKE_SKELETON_ROOT=' "$NEW/lake-skeleton.env")"
  check "$plant: the old tree is unchanged" "$before" "$(sums "$OLD")"
  if grep -q 'refusing to start: the copy differs' "$TMPDIR_TEST/out.log"; then ok "$plant: says the copy differs"; else bad "$plant: $(cat "$TMPDIR_TEST/out.log")"; fi
  # Every other verb refuses the half-moved ROOT.
  run status LAKE_SKELETON_ROOT="$NEW" LAKE_SKELETON_DATA_DIR="$DATA"
  if [ "$RC" -ne 0 ] && ! grep -q '^docker' "$CALLS" && grep -q 'has not finished' "$TMPDIR_TEST/out.log"; then
    ok "$plant: status refuses the half-moved ROOT before docker"
  else
    bad "$plant: status on the half-moved ROOT: rc=$RC $(tr '\n' ';' < "$CALLS")"
  fi
done
rm -f "$NEW/.move-in-progress"

# --- 4. move's refusals: nothing stopped, nothing copied ------------------------
refused_clean() {
  local label="$1"
  if [ "$RC" -ne 0 ] && [ ! -s "$CALLS" ]; then ok "$label: refused before any docker or sudo call"; else bad "$label: rc=$RC calls=$(tr '\n' ';' < "$CALLS")"; fi
}
make_old "$OLD"
# A ROOT that already holds something (the copy from case 3).
run move LAKE_SKELETON_MOVE_FROM="$OLD" LAKE_SKELETON_ROOT="$NEW" LAKE_SKELETON_DATA_DIR="$TMPDIR_TEST/data/other/garage-data"
refused_clean "move into a ROOT that holds something"
rm -rf "$TMPDIR_TEST/lake" "$TMPDIR_TEST/data"
mkdir -p "$DATA" && echo stray > "$DATA/stray"
run move LAKE_SKELETON_MOVE_FROM="$OLD" LAKE_SKELETON_ROOT="$NEW" LAKE_SKELETON_DATA_DIR="$DATA"
refused_clean "move into a DATA_DIR that holds something"
rm -rf "$TMPDIR_TEST/data"
run move LAKE_SKELETON_MOVE_FROM="$TMPDIR_TEST/nowhere" LAKE_SKELETON_ROOT="$NEW" LAKE_SKELETON_DATA_DIR="$DATA"
refused_clean "move from a tree that is not a skeleton"
run move LAKE_SKELETON_MOVE_FROM="$OLD" LAKE_SKELETON_ROOT="$OLD/inner" LAKE_SKELETON_DATA_DIR="$DATA"
refused_clean "move into the old tree"
run move LAKE_SKELETON_MOVE_FROM="$OLD" LAKE_SKELETON_ROOT="$NEW" LAKE_SKELETON_DATA_DIR="$OLD/garage/data2"
refused_clean "move the blocks into the old tree"
run move LAKE_SKELETON_MOVE_FROM="$OLD" LAKE_SKELETON_ROOT="$NEW" LAKE_SKELETON_DATA_DIR="$NEW/blocks"
refused_clean "move the blocks inside ROOT but not at garage/data"

# A target this user cannot read is never missing or empty (system_3 #13118).
# Two ways it used to pass with data in it: a directory this user cannot open
# (find printed nothing), and a directory behind one this user cannot search
# ([ -e ] was false, so it read as missing).
rm -rf "$TMPDIR_TEST/lake" "$TMPDIR_TEST/data"
mkdir -p "$DATA" && echo stray > "$DATA/stray" && chmod 000 "$DATA"
run move LAKE_SKELETON_MOVE_FROM="$OLD" LAKE_SKELETON_ROOT="$NEW" LAKE_SKELETON_DATA_DIR="$DATA"
chmod 700 "$DATA"
refused_clean "move into a DATA_DIR this user cannot open, that holds something"
if grep -q "$DATA cannot be read" "$TMPDIR_TEST/out.log"; then
  ok "unopenable DATA_DIR: says it cannot be read"
else
  bad "unopenable DATA_DIR: $(cat "$TMPDIR_TEST/out.log")"
fi
# A fresh ROOT, so this case stands on its own even where the one above went
# on to copy into it.
rm -rf "$TMPDIR_TEST/lake"
chmod 000 "$(dirname "$DATA")"
run move LAKE_SKELETON_MOVE_FROM="$OLD" LAKE_SKELETON_ROOT="$NEW" LAKE_SKELETON_DATA_DIR="$DATA"
chmod 700 "$(dirname "$DATA")"
refused_clean "move into a DATA_DIR behind a directory this user cannot search"
if grep -q "$DATA cannot be read" "$TMPDIR_TEST/out.log"; then
  ok "unsearchable parent: says it cannot be read"
else
  bad "unsearchable parent: $(cat "$TMPDIR_TEST/out.log")"
fi
# Control: the check as it was before #13118 reads both of those as missing
# or empty, so the two cases above can tell the fix from its absence.
(
  export ASPIRANT_LAKE_SKELETON_LIB=1
  # shellcheck disable=SC1091
  LAKE_SKELETON_ROOT="$NEW" source ./scripts/lake-skeleton.sh
  before_13118() {
    [ -e "$1" ] || return 0
    [ -d "$1" ] && [ -z "$(find "$1" -mindepth 1 -print -quit 2>/dev/null)" ]
  }
  for lock in "$DATA" "$(dirname "$DATA")"; do
    chmod 000 "$lock"
    was=0; before_13118 "$DATA" || was=$?
    now=0; missing_or_empty "$DATA" 2>/dev/null || now=$?
    chmod 700 "$lock"
    echo "was=$was now=$now"
  done
) > "$TMPDIR_TEST/moe.out" 2>&1
check "control: before #13118 both read as missing or empty (0); now both are unreadable (2)" \
  "was=0 now=2 was=0 now=2 " "$(tr '\n' ' ' < "$TMPDIR_TEST/moe.out")"
rm -rf "$TMPDIR_TEST/data"

# --- 5. data_dir_check ------------------------------------------------------------
(
  export ASPIRANT_LAKE_SKELETON_LIB=1
  # shellcheck disable=SC1091
  LAKE_SKELETON_ROOT="$NEW" source ./scripts/lake-skeleton.sh
  for d in "$NEW/garage/data" /data/lake-skeleton/garage-data /data/lake-skeleton \
           /data / /lake "$NEW" "$TMPDIR_TEST/lake" "$NEW/garage" "$NEW/blocks" "$NEW/garage/data/x"; do
    rc=0; data_dir_check "$NEW" "$d" 2>/dev/null || rc=$?
    echo "$d=$rc"
  done
) > "$TMPDIR_TEST/ddc.out" 2>&1
want="$NEW/garage/data=0 /data/lake-skeleton/garage-data=0 /data/lake-skeleton=0 /data=1 /=1 /lake=1 $NEW=1 $TMPDIR_TEST/lake=1 $NEW/garage=1 $NEW/blocks=1 $NEW/garage/data/x=1 "
check "data_dir_check: ROOT/garage/data and a named directory pass; shallow, ROOT, above or inside ROOT refused" \
  "$want" "$(tr '\n' ' ' < "$TMPDIR_TEST/ddc.out")"
# The depth guard on its own (system_3 #13118). /data, / and /lake above can be
# mount points, and then the mount-point guard refuses them first, so the
# depth guard could be removed with every case still green. A one-level path
# that does not exist is no mount point, sits outside ROOT, and is refused by
# the depth guard alone.
SHALLOW=/lake-skeleton-move-unit-shallow
if [ -e "$SHALLOW" ]; then
  bad "depth guard: $SHALLOW exists on this host, so it cannot isolate the guard"
else
  rc=0
  ( export ASPIRANT_LAKE_SKELETON_LIB=1
    # shellcheck disable=SC1091
    LAKE_SKELETON_ROOT="$NEW" source ./scripts/lake-skeleton.sh
    data_dir_check "$NEW" "$SHALLOW" ) 2>"$TMPDIR_TEST/shallow.err" || rc=$?
  check "data_dir_check: a one-level directory that is no mount point is refused" "1" "$rc"
  if grep -q 'too near the filesystem root' "$TMPDIR_TEST/shallow.err"; then
    ok "data_dir_check: the depth guard is what refuses it"
  else
    bad "data_dir_check: refused for another reason: $(cat "$TMPDIR_TEST/shallow.err")"
  fi
  # Control: a copy of the script with the guard cut accepts the same path.
  sed 's/^  if \[ "\$depth" -lt 2 \]; then$/  if false; then/' scripts/lake-skeleton.sh > "$TMPDIR_TEST/no-depth.sh"
  check "control: the copy has the depth guard cut" "1" "$(grep -c '^  if false; then$' "$TMPDIR_TEST/no-depth.sh" || true)"
  rc=0
  ( export ASPIRANT_LAKE_SKELETON_LIB=1
    # shellcheck disable=SC1090
    LAKE_SKELETON_ROOT="$NEW" source "$TMPDIR_TEST/no-depth.sh"
    data_dir_check "$NEW" "$SHALLOW" ) 2>/dev/null || rc=$?
  check "control: without the depth guard the one-level path passes" "0" "$rc"
fi
# A mount point is refused: / is one on every host, and is too shallow anyway,
# so ask with a fake mountpoint that calls the directory a mount.
mkdir -p "$TMPDIR_TEST/mnt/blocks"
cat > "$FAKE_BIN/mountpoint" <<EOF
#!/usr/bin/env bash
[ "\${!#}" = "$TMPDIR_TEST/mnt/blocks" ]
EOF
chmod +x "$FAKE_BIN/mountpoint"
rc=0
( export ASPIRANT_LAKE_SKELETON_LIB=1 PATH="$FAKE_BIN:$PATH"
  # shellcheck disable=SC1091
  LAKE_SKELETON_ROOT="$NEW" source ./scripts/lake-skeleton.sh
  data_dir_check "$NEW" "$TMPDIR_TEST/mnt/blocks" ) 2>"$TMPDIR_TEST/mnt.err" || rc=$?
check "data_dir_check: a mount point is refused" "1" "$rc"
rm -f "$FAKE_BIN/mountpoint"

# --- 6. not_moved_check -------------------------------------------------------------
(
  export ASPIRANT_LAKE_SKELETON_LIB=1
  # shellcheck disable=SC1091
  LAKE_SKELETON_ROOT="$NEW" source ./scripts/lake-skeleton.sh
  mkdir -p "$TMPDIR_TEST/nm/old" "$TMPDIR_TEST/nm/both-new" "$TMPDIR_TEST/nm/both-old"
  r() { local rc=0; not_moved_check "$@" 2>/dev/null || rc=$?; echo "$rc"; }
  echo "default,new-missing,old-there=$(r "$TMPDIR_TEST/nm/new" "$TMPDIR_TEST/nm/old" 1)"
  echo "default,both-there=$(r "$TMPDIR_TEST/nm/both-new" "$TMPDIR_TEST/nm/both-old" 1)"
  echo "default,neither=$(r "$TMPDIR_TEST/nm/new" "$TMPDIR_TEST/nm/old-gone" 1)"
  echo "named,new-missing,old-there=$(r "$TMPDIR_TEST/nm/new" "$TMPDIR_TEST/nm/old" 0)"
) > "$TMPDIR_TEST/nm.out" 2>&1
check "not_moved_check: refuses only the default ROOT that is missing while the old tree is there" \
  "default,new-missing,old-there=1 default,both-there=0 default,neither=0 named,new-missing,old-there=0 " \
  "$(tr '\n' ' ' < "$TMPDIR_TEST/nm.out")"
# With no ROOT given, the defaults are the split placement.
(
  export ASPIRANT_LAKE_SKELETON_LIB=1
  unset LAKE_SKELETON_ROOT LAKE_SKELETON_DATA_DIR
  # shellcheck disable=SC1091
  source ./scripts/lake-skeleton.sh
  echo "$ROOT $DATA_DIR $ROOT_IS_DEFAULT $OLD_ROOT"
) > "$TMPDIR_TEST/def.out" 2>&1
check "the defaults: ROOT on /lake, the blocks on /data, the old tree on /scratch" \
  "/lake/lake-skeleton /data/lake-skeleton/garage-data 1 /scratch/lake-skeleton" "$(cat "$TMPDIR_TEST/def.out")"
if grep -q '^  \*) placement_check || exit 1 ;;$' scripts/lake-skeleton.sh \
   && [ "$(grep -n 'placement_check || exit 1' scripts/lake-skeleton.sh | cut -d: -f1)" -lt "$(grep -n '^if \[ "\${1:-}" != "seed" \]' scripts/lake-skeleton.sh | cut -d: -f1)" ] \
   && [ "$(grep -n 'placement_check || exit 1' scripts/lake-skeleton.sh | cut -d: -f1)" -lt "$(grep -n '^promote_normal_only=0$' scripts/lake-skeleton.sh | cut -d: -f1)" ]; then
  ok "the dispatcher runs placement_check before the promotion lock and the KEK"
else
  bad "placement_check is not called ahead of the lock and stage_real_kek"
fi

# --- 7. placement_check through the dispatcher ------------------------------------
# An env file naming another DATA_DIR: its stack's blocks are elsewhere.
rm -rf "$TMPDIR_TEST/lake" "$TMPDIR_TEST/data"
mkdir -p "$NEW/garage/meta" "$DATA"
printf 'LAKE_SKELETON_ROOT=%s\nLAKE_SKELETON_DATA_DIR=%s\n' "$NEW" "$DATA" > "$NEW/lake-skeleton.env"
run status LAKE_SKELETON_ROOT="$NEW" LAKE_SKELETON_DATA_DIR="$TMPDIR_TEST/data/other/garage-data"
if [ "$RC" -ne 0 ] && ! grep -q '^docker' "$CALLS" && grep -q 'puts Garage' "$TMPDIR_TEST/out.log"; then
  ok "an env file naming another DATA_DIR: refused before docker"
else
  bad "env DATA mismatch: rc=$RC $(cat "$TMPDIR_TEST/out.log")"
fi
# An env file naming another ROOT (a copy not yet pointed at its new place).
printf 'LAKE_SKELETON_ROOT=%s\n' "$OLD" > "$NEW/lake-skeleton.env"
run status LAKE_SKELETON_ROOT="$NEW"
if [ "$RC" -ne 0 ] && ! grep -q '^docker' "$CALLS" && grep -q "names LAKE_SKELETON_ROOT=$OLD" "$TMPDIR_TEST/out.log"; then
  ok "an env file naming another ROOT: refused before docker"
else
  bad "env ROOT mismatch: rc=$RC $(cat "$TMPDIR_TEST/out.log")"
fi
# An env file from before #12472 (no DATA_DIR) on its own one-tree ROOT runs.
make_old "$OLD"
run status LAKE_SKELETON_ROOT="$OLD"
if [ "$RC" -eq 0 ]; then ok "the old tree, named in LAKE_SKELETON_ROOT, still runs"; else bad "old tree: rc=$RC $(cat "$TMPDIR_TEST/out.log")"; fi
# Metadata with no data directory (a /data that is not mounted).
rm -rf "$TMPDIR_TEST/lake" "$TMPDIR_TEST/data"
mkdir -p "$NEW/garage/meta/db"
echo 'lmdb page' > "$NEW/garage/meta/db/data.mdb"
run status LAKE_SKELETON_ROOT="$NEW" LAKE_SKELETON_DATA_DIR="$DATA"
if [ "$RC" -ne 0 ] && ! grep -q '^docker' "$CALLS" && grep -q 'is its volume mounted' "$TMPDIR_TEST/out.log"; then
  ok "metadata without its data directory: refused before docker"
else
  bad "meta without data: rc=$RC $(cat "$TMPDIR_TEST/out.log")"
fi

# --- 8. The compose file mounts the blocks from DATA_DIR --------------------------
if grep -q '^      - \${LAKE_SKELETON_DATA_DIR:-/data/lake-skeleton/garage-data}:/var/lib/garage/data$' docker-compose.lake-skeleton.yml; then
  ok "compose mounts Garage's data from LAKE_SKELETON_DATA_DIR"
else
  bad "compose does not mount garage data from LAKE_SKELETON_DATA_DIR"
fi
check "compose names no /scratch/lake-skeleton path any more" "0" \
  "$(grep -c '/scratch/lake-skeleton}' docker-compose.lake-skeleton.yml || true)"

# --- 9. The catalog lock (system_3 #14737) ------------------------------------------
# The keyed promoter cannot see the host flock, so the move also takes the
# catalog's advisory lock before it stops the stack, when the catalog runs.
line_of() { grep -n -m1 -- "$1" "$CALLS" | cut -d: -f1; }
rm -rf "$TMPDIR_TEST/lake" "$TMPDIR_TEST/data"
make_old "$OLD"
run move LAKE_SKELETON_MOVE_FROM="$OLD" LAKE_SKELETON_ROOT="$NEW" LAKE_SKELETON_DATA_DIR="$DATA" \
  FAKE_CATALOG_UP=1
lock_at="$(line_of 'PGAPPNAME=lake-promote-lock')"
down_at="$(line_of ' down')"
if [ "$RC" -eq 0 ] && [ -n "$lock_at" ] && [ -n "$down_at" ] && [ "$lock_at" -lt "$down_at" ] &&
   grep -q '^lock-try$' "$CALLS"; then
  ok "catalog up: the move takes the catalog lock before it stops the stack"
else
  bad "catalog up: rc=$RC lock_at=$lock_at down_at=$down_at $(tail -n 3 "$TMPDIR_TEST/out.log")"
fi
check "the lock uses the promoter's key literal" "1" \
  "$(grep -c '^CATALOG_LOCK_KEY=7809641312259567469$' scripts/lake-skeleton.sh)"
# Released on exit: the lock's session ends when the verb's shell does.
sleep 0.5
if grep -q '^lock-session-ended$' "$CALLS"; then
  ok "the lock's session ends with the verb, so the lock is freed"
else
  bad "the lock's session did not end with the verb"
fi
# Held elsewhere past the wait: refused before anything is stopped.
rm -rf "$TMPDIR_TEST/lake" "$TMPDIR_TEST/data"
make_old "$OLD"
run move LAKE_SKELETON_MOVE_FROM="$OLD" LAKE_SKELETON_ROOT="$NEW" LAKE_SKELETON_DATA_DIR="$DATA" \
  FAKE_CATALOG_UP=1 FAKE_LOCK_ANSWER=f CATALOG_LOCK_WAIT_S=0
if [ "$RC" -ne 0 ] && ! grep -q ' down' "$CALLS" && grep -q 'catalog lock has been held' "$TMPDIR_TEST/out.log"; then
  ok "lock held elsewhere: the move refuses and stops nothing"
else
  bad "lock held elsewhere: rc=$RC $(tail -n 3 "$TMPDIR_TEST/out.log")"
fi
# Catalog down: no promotion can commit, so the move goes on without the lock.
rm -rf "$TMPDIR_TEST/lake" "$TMPDIR_TEST/data"
make_old "$OLD"
run move LAKE_SKELETON_MOVE_FROM="$OLD" LAKE_SKELETON_ROOT="$NEW" LAKE_SKELETON_DATA_DIR="$DATA"
if [ "$RC" -eq 0 ] && ! grep -q 'PGAPPNAME=lake-promote-lock' "$CALLS" &&
   grep -q 'the catalog is not running' "$TMPDIR_TEST/out.log"; then
  ok "catalog down: the move says so and goes on with no lock to take"
else
  bad "catalog down: rc=$RC $(tail -n 3 "$TMPDIR_TEST/out.log")"
fi
# Negative control: with the take cut out of a copy of the script, the
# catalog-up check above would see no lock before the stop.
NEG="$TMPDIR_TEST/neg"
mkdir -p "$NEG/scripts"
cp -r scripts/. "$NEG/scripts/"
cp docker-compose.lake-skeleton.yml "$NEG/"
sed -i 's/^    catalog_lock_take || return 1$/    : # negative control/' "$NEG/scripts/lake-skeleton.sh"
rm -rf "$TMPDIR_TEST/lake" "$TMPDIR_TEST/data"
make_old "$OLD"
: > "$CALLS"
env -u LAKE_SKELETON_ROOT -u LAKE_SKELETON_DATA_DIR LAKE_SKELETON_MOVE_FROM="$OLD" \
  LAKE_SKELETON_ROOT="$NEW" LAKE_SKELETON_DATA_DIR="$DATA" FAKE_CATALOG_UP=1 \
  FAKE_CALLS="$CALLS" FAKE_SAFE_PREFIX="$TMPDIR_TEST" XDG_RUNTIME_DIR="$TMPDIR_TEST/run" \
  ASPIRANT_DEPLOY_ENV_FILE="$TMPDIR_TEST/deploy.env" PATH="$FAKE_BIN:$PATH" \
  bash "$NEG/scripts/lake-skeleton.sh" move >"$TMPDIR_TEST/out.log" 2>&1 || true
if ! grep -q 'PGAPPNAME=lake-promote-lock' "$CALLS"; then
  ok "negative control: with the take removed, no lock precedes the stop, so the check above can go red"
else
  bad "negative control: the lock was still taken with the take removed"
fi

echo
echo "lake_skeleton_move_unit: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
