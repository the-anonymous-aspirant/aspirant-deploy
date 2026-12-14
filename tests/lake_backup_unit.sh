#!/usr/bin/env bash
#
# `lake-skeleton.sh backup` (system_3 #14250, B1 of #12473): one restic
# snapshot of the catalog dump, Garage's metadata snapshot and Garage's blocks,
# in every target lake_backup_targets lists.
#
# Temporary directories only, and a real restic: deduplication and retention
# are restic's, so they are tested against it, not a fake. docker is fake: it
# records its calls, answers pg_dump with a fixed archive and `garage meta
# snapshot` by copying this test's metadata into a new snapshot directory.
# findmnt is fake: it reports the SSD mounted only when FAKE_SSD_MOUNTED=1.
# A restic shim in front of the real one records every argv and can fail one
# subcommand, so the password's path to restic is checked, and a failing
# target too.
#
# Usage: ./tests/lake_backup_unit.sh

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

REAL_RESTIC="$(command -v restic || true)"
if [ -z "$REAL_RESTIC" ]; then
  # Not a skip: the suite is the only test of the backup, and CI installs it.
  echo "[FAIL] restic is not installed; this suite needs it (apt-get install restic)"
  exit 1
fi

T="$(mktemp -d)"
trap 'chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT
T="$(realpath "$T")"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "[PASS] $1"; }
bad() { FAIL=$((FAIL + 1)); echo "[FAIL] $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$2', got '$3')"; fi; }
has() { if grep -qF -- "$2" "$3"; then ok "$1"; else bad "$1 (no '$2' in $3)"; sed 's/^/    /' "$3"; fi; }
hasnt() { if grep -qF -- "$2" "$3"; then bad "$1 ('$2' in $3)"; else ok "$1"; fi; }

FAKE_BIN="$T/bin"
mkdir -p "$FAKE_BIN" "$T/run" "$T/cache"
cat > "$FAKE_BIN/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >> "$FAKE_CALLS"
case "$*" in
  *"lake-skeleton-catalog pg_dump"*)
    [ -n "${FAKE_DUMP_FAIL:-}" ] && { echo "pg_dump: connection refused" >&2; exit 1; }
    [ -n "${FAKE_DUMP_EMPTY:-}" ] && exit 0
    printf 'PGDMP fake catalog\n'
    ;;
  *"lake-skeleton-garage /garage meta snapshot"*)
    [ -n "${FAKE_SNAP_FAIL:-}" ] && { echo "garage: rpc error" >&2; exit 1; }
    [ -n "${FAKE_SNAP_SLEEP:-}" ] && sleep "$FAKE_SNAP_SLEEP"
    # As Garage v2.3.0 does: <utc second>Z/db.lmdb, one file, written before
    # the command returns. FAKE_SNAP_EMPTY leaves the directory empty, as two
    # snapshots in one second do.
    d="$FAKE_ROOT/garage/meta/snapshots/$(date -u +%Y-%m-%dT%H:%M:%S.%NZ)"
    mkdir -p "$d"
    [ -n "${FAKE_SNAP_EMPTY:-}" ] || cp "$FAKE_ROOT/garage/meta/db.lmdb/data.mdb" "$d/db.lmdb"
    ;;
  inspect*) echo healthy ;;
esac
exit 0
EOF
cat > "$FAKE_BIN/findmnt" <<'EOF'
#!/usr/bin/env bash
[ "${FAKE_SSD_MOUNTED:-0}" = "1" ] && [ "${*: -1}" = "$FAKE_SSD" ] && exit 0
exit 1
EOF
cat > "$FAKE_BIN/restic" <<EOF
#!/usr/bin/env bash
echo "restic \$* [RESTIC_PASSWORD=\${RESTIC_PASSWORD:-} FILE=\${RESTIC_PASSWORD_FILE:-}]" >> "\$FAKE_CALLS"
for a in "\$@"; do
  [ -n "\${FAKE_RESTIC_FAIL:-}" ] && [ "\$a" = "\$FAKE_RESTIC_FAIL" ] && { echo "restic: injected failure" >&2; exit 1; }
done
exec "$REAL_RESTIC" "\$@"
EOF
chmod +x "$FAKE_BIN/docker" "$FAKE_BIN/findmnt" "$FAKE_BIN/restic"

ROOT_T="$T/root"
export PATH="$FAKE_BIN:$PATH"
export FAKE_CALLS="$T/calls.log"
export FAKE_ROOT="$ROOT_T"
export FAKE_SSD="$T/ssd"
export LAKE_SKELETON_ROOT="$ROOT_T"
export LAKE_BACKUP_DATA_REPO="$T/backups/lake"
export LAKE_BACKUP_SSD_MOUNT="$T/ssd"
export XDG_RUNTIME_DIR="$T/run"
export XDG_CACHE_HOME="$T/cache"
unset LAKE_KEK_HEX LAKE_SKELETON_DATA_DIR LAKE_BACKUP_PASSWORD_FILE RESTIC_PASSWORD RESTIC_PASSWORD_FILE RESTIC_REPOSITORY

# Outside ROOT and off /data, as security c91081 on #14250 requires.
PASSFILE="$T/keys/lake-backup.pass"
mkdir -m 700 "$T/keys"
export LAKE_BACKUP_PASSWORD_FILE="$PASSFILE"
STAGE="$ROOT_T/backup-stage"
DATA="$ROOT_T/garage/data"

# A lake with metadata, two blocks and no env file (layout_check passes).
mkdir -p "$ROOT_T/garage/meta/db.lmdb" "$DATA/ab/cd" "$T/backups" "$T/ssd"
echo 'lmdb pages v1' > "$ROOT_T/garage/meta/db.lmdb/data.mdb"
head -c 300000 /dev/urandom > "$DATA/ab/cd/block-1"
head -c 300000 /dev/urandom > "$DATA/ab/cd/block-2"

run() {
  : > "$FAKE_CALLS"
  local rc=0
  bash scripts/lake-skeleton.sh backup > "$T/out.log" 2>&1 || rc=$?
  echo "$rc"
}
r() { RESTIC_PASSWORD_FILE="$PASSFILE" "$REAL_RESTIC" -r "$1" "${@:2}"; }
snapshot_count() { r "$1" snapshots --json 2>/dev/null | python3 -c 'import json,sys; print(len(json.load(sys.stdin) or []))'; }
raw_bytes() { r "$1" stats --mode raw-data --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["total_size"])'; }

echo "--- 0, 1: the first run makes the password and the repository, and one snapshot holds all three"
check "first run exits 0" 0 "$(run)"
has "the SSD is skipped by name" "skipped: $T/ssd not mounted" "$T/out.log"
has "it says it made the password file" "made the backup password file $PASSFILE" "$T/out.log"
check "the password file is 0600" 600 "$(stat -c %a "$PASSFILE")"
check "the password is 44 base64 characters (32 bytes)" 44 "$(wc -c < "$PASSFILE")"
check "the data repository has one snapshot" 1 "$(snapshot_count "$LAKE_BACKUP_DATA_REPO")"
r "$LAKE_BACKUP_DATA_REPO" ls latest > "$T/ls.txt" 2>/dev/null
has "it holds the catalog dump" "$STAGE/catalog.dump" "$T/ls.txt"
has "it holds Garage's metadata snapshot" "$STAGE/garage-meta/db.lmdb" "$T/ls.txt"
has "it holds Garage's blocks" "$DATA/ab/cd/block-1" "$T/ls.txt"
r "$LAKE_BACKUP_DATA_REPO" snapshots --json > "$T/snaps.json" 2>/dev/null
FIRST_ID="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[0]["id"])' "$T/snaps.json")"
check "tagged and hosted as the retention expects" "lake-skeleton lake-nightly" \
  "$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))[0]; print(s["hostname"], " ".join(s["tags"]))' "$T/snaps.json")"
check "the staging directory is gone after the run" no "$([ -e "$STAGE" ] && echo yes || echo no)"
has "the summary line" "backup: ok in 1 target(s)" "$T/out.log"

echo "--- the password file alone opens a snapshot (security c91076 condition 4)"
env -i PATH="$PATH" HOME="$T" XDG_CACHE_HOME="$T/cache" RESTIC_PASSWORD_FILE="$PASSFILE" \
  "$REAL_RESTIC" -r "$LAKE_BACKUP_DATA_REPO" restore latest --target "$T/restored" > /dev/null 2>&1 &&
  ok "restore latest with only RESTIC_PASSWORD_FILE" || bad "restore latest with only RESTIC_PASSWORD_FILE"
check "the catalog dump is back" "PGDMP fake catalog" "$(cat "$T/restored$STAGE/catalog.dump" 2>/dev/null)"
check "Garage's metadata is back" "lmdb pages v1" "$(cat "$T/restored$STAGE/garage-meta/db.lmdb" 2>/dev/null)"
if cmp -s "$DATA/ab/cd/block-1" "$T/restored$DATA/ab/cd/block-1"; then ok "a block is back, byte for byte"; else bad "a block is back, byte for byte"; fi

echo "--- 3: the password reaches restic only as a file path"
pw="$(cat "$PASSFILE")"
hasnt "no restic argv or RESTIC_PASSWORD carries the password" "$pw" "$FAKE_CALLS"
hasnt "the run's output does not carry it" "$pw" "$T/out.log"
has "restic was given the file" "FILE=$PASSFILE]" "$FAKE_CALLS"
if grep -q 'RESTIC_PASSWORD=[^ ]' "$FAKE_CALLS"; then bad "RESTIC_PASSWORD set in a call"; else ok "RESTIC_PASSWORD empty in every call"; fi

echo "--- 1: an unchanged lake adds no data; one new block adds about its own size"
before="$(raw_bytes "$LAKE_BACKUP_DATA_REPO")"
check "second run exits 0" 0 "$(run)"
after="$(raw_bytes "$LAKE_BACKUP_DATA_REPO")"
# Only tree blobs may differ: the snapshot's metadata copy has a new mtime.
growth=$((after - before))
if [ "$growth" -lt 20000 ]; then ok "an unchanged lake added $growth bytes (trees only)"; else bad "an unchanged lake added $growth bytes"; fi
head -c 400000 /dev/urandom > "$DATA/ab/cd/block-3"
before="$after"
check "third run exits 0" 0 "$(run)"
growth=$(( $(raw_bytes "$LAKE_BACKUP_DATA_REPO") - before ))
if [ "$growth" -ge 400000 ] && [ "$growth" -lt 440000 ]; then
  ok "one 400000-byte block added $growth bytes"
else
  bad "one 400000-byte block added $growth bytes (want 400000..440000)"
fi
# Three runs on one day: --keep-daily keeps that day's newest, and restic
# 0.16 also keeps the oldest snapshot while a rule has buckets left to fill,
# so the first run's stays too. The second run's is the one pruned.
check "three same-day runs keep two" 2 "$(snapshot_count "$LAKE_BACKUP_DATA_REPO")"
check "one of them is the first run's" "$FIRST_ID" \
  "$(r "$LAKE_BACKUP_DATA_REPO" snapshots --json 2>/dev/null | python3 -c 'import json,sys; print(" ".join(s["id"] for s in json.load(sys.stdin)))' | tr ' ' '\n' | grep -x "$FIRST_ID" || true)"

echo "--- 2: a mounted SSD gets its own snapshot"
export FAKE_SSD_MOUNTED=1
check "run with the SSD exits 0" 0 "$(run)"
hasnt "nothing is skipped" "skipped:" "$T/out.log"
has "the SSD repository was made" "ssd: initialised a restic repository at $T/ssd/lake-restic" "$T/out.log"
check "the SSD has one snapshot" 1 "$(snapshot_count "$T/ssd/lake-restic")"
has "the summary counts both" "backup: ok in 2 target(s)" "$T/out.log"
unset FAKE_SSD_MOUNTED

echo "--- 5: each failing step stops the run, is named, and leaves no plaintext dump"
n="$(snapshot_count "$LAKE_BACKUP_DATA_REPO")"
check "a failing pg_dump exits 1" 1 "$(FAKE_DUMP_FAIL=1 run)"
has "it names the catalog dump" "backup failed at: catalog dump (pg_dump in lake-skeleton-catalog)" "$T/out.log"
check "no snapshot was taken without its catalog" "$n" "$(snapshot_count "$LAKE_BACKUP_DATA_REPO")"
hasnt "restic was not called" "restic " "$FAKE_CALLS"
check "the staging directory is gone" no "$([ -e "$STAGE" ] && echo yes || echo no)"
check "an empty dump exits 1" 1 "$(FAKE_DUMP_EMPTY=1 run)"
has "it says pg_dump wrote nothing" "backup failed at: catalog dump (pg_dump wrote nothing)" "$T/out.log"
check "a failing metadata snapshot exits 1" 1 "$(FAKE_SNAP_FAIL=1 run)"
has "it names the snapshot step" "backup failed at: garage meta snapshot" "$T/out.log"
check "the staging directory is gone" no "$([ -e "$STAGE" ] && echo yes || echo no)"
check "an empty metadata snapshot exits 1" 1 "$(FAKE_SNAP_EMPTY=1 run)"
has "it says the snapshot holds no db.lmdb" "holds no db.lmdb)" "$T/out.log"
check "no snapshot was taken without the metadata" "$n" "$(snapshot_count "$LAKE_BACKUP_DATA_REPO")"
export FAKE_SSD_MOUNTED=1
check "a failing restic backup exits 1" 1 "$(FAKE_RESTIC_FAIL=backup run)"
has "it names the data target" "backup failed at: data: restic backup into $LAKE_BACKUP_DATA_REPO" "$T/out.log"
has "and the ssd target, which was still tried" "backup failed at: ssd: restic backup into $T/ssd/lake-restic" "$T/out.log"
has "the summary counts the failures" "backup: FAILED in 2 of 2 target(s)" "$T/out.log"
check "a failing forget exits 1" 1 "$(FAKE_RESTIC_FAIL=forget run)"
has "it names forget" "backup failed at: data: restic forget --prune in $LAKE_BACKUP_DATA_REPO" "$T/out.log"
unset FAKE_SSD_MOUNTED
check "the staging directory is gone" no "$([ -e "$STAGE" ] && echo yes || echo no)"

echo "--- the newest metadata snapshot is the one copied"
mkdir -p "$ROOT_T/garage/meta/snapshots/2000-01-01T00:00:00Z"
echo 'an old snapshot' > "$ROOT_T/garage/meta/snapshots/2000-01-01T00:00:00Z/db.lmdb"
echo 'lmdb pages v2' > "$ROOT_T/garage/meta/db.lmdb/data.mdb"
check "run exits 0" 0 "$(run)"
check "the snapshot holds the newest metadata" "lmdb pages v2" \
  "$(r "$LAKE_BACKUP_DATA_REPO" dump latest "$STAGE/garage-meta/db.lmdb" 2>/dev/null)"

echo "--- a leftover staging directory from a killed run is cleared first"
mkdir -p "$STAGE" && echo stale > "$STAGE/stale-file"
check "run exits 0" 0 "$(run)"
r "$LAKE_BACKUP_DATA_REPO" ls latest > "$T/ls.txt" 2>/dev/null
hasnt "the stale file is not in the snapshot" "stale-file" "$T/ls.txt"

echo "--- the password file's refusals"
chmod 644 "$PASSFILE"
check "a 0644 password file exits 1" 1 "$(run)"
has "it names the mode" "refusing: $PASSFILE is mode 644; the backup password must be 600" "$T/out.log"
chmod 600 "$PASSFILE"
mv "$PASSFILE" "$T/pass.kept"
check "a missing password with a repository present exits 1" 1 "$(run)"
has "it refuses to make a new one" "refusing: $LAKE_BACKUP_DATA_REPO holds a restic repository, but its password file" "$T/out.log"
check "no password file was made" no "$([ -e "$PASSFILE" ] && echo yes || echo no)"
mv "$T/pass.kept" "$PASSFILE"

echo "--- a target that is neither empty nor a repository is refused, not initialised over"
mkdir -p "$T/notrepo" && echo keep > "$T/notrepo/file"
check "run exits 1" 1 "$(LAKE_BACKUP_DATA_REPO="$T/notrepo" run)"
has "it names the target" "backup failed at: data: $T/notrepo is not empty and holds no restic repository" "$T/out.log"
check "its file is untouched" keep "$(cat "$T/notrepo/file")"

echo "--- where the password may live (security c91081)"
mv "$T/keys" "$T/keys.kept"
check "a missing key directory exits 1" 1 "$(run)"
has "it prints the one command that makes it" \
  "sudo install -d -o $(id -un) -g $(id -gn) -m 700 $T/keys" "$T/out.log"
check "nothing was made in its place" no "$([ -e "$T/keys" ] && echo yes || echo no)"
hasnt "and nothing ran" "docker " "$FAKE_CALLS"
mv "$T/keys.kept" "$T/keys"
check "a password file under ROOT exits 1" 1 "$(LAKE_BACKUP_PASSWORD_FILE="$ROOT_T/lake-backup.pass" run)"
has "it names ROOT" "is under ROOT ($ROOT_T)" "$T/out.log"
check "one reached under ROOT through '..' exits 1 too" 1 \
  "$(LAKE_BACKUP_PASSWORD_FILE="$T/keys/../root/x/lake-backup.pass" run)"
check "a password file under /data exits 1" 1 "$(LAKE_BACKUP_PASSWORD_FILE=/data/aspirant/backups/lake-backup.pass run)"
has "it names /data" "is under /data, the first repository's disk" "$T/out.log"
check "no file was made under /data" no "$([ -e /data/aspirant/backups/lake-backup.pass ] && echo yes || echo no)"

echo "--- a run killed between the dump and restic leaves no dump (security c91076 condition 5)"
: > "$FAKE_CALLS"
FAKE_SNAP_SLEEP=3 bash scripts/lake-skeleton.sh backup > "$T/out.log" 2>&1 &
pid=$!
for _ in $(seq 1 100); do [ -s "$STAGE/catalog.dump" ] && break; sleep 0.05; done
check "the dump was staged before the kill" yes "$([ -s "$STAGE/catalog.dump" ] && echo yes || echo no)"
check "the staged dump is 0600" 600 "$(stat -c %a "$STAGE/catalog.dump" 2>/dev/null)"
check "the staging directory is 0700" 700 "$(stat -c %a "$STAGE" 2>/dev/null)"
kill -TERM "$pid"
rc=0
wait "$pid" || rc=$?
check "the killed run exits 130" 130 "$rc"
check "the staging directory is gone" no "$([ -e "$STAGE" ] && echo yes || echo no)"
hasnt "restic never ran" "restic " "$FAKE_CALLS"

echo "--- one run at a time"
exec 9>"$T/run/lake-backup.lock"
flock -n 9
check "a run while the lock is held exits 1" 1 "$(run)"
has "it says why" "refusing: $T/run/lake-backup.lock is held" "$T/out.log"
exec 9>&-

echo "--- 4: retention keeps 14 daily, 8 weekly and 12 monthly snapshots"
# A separate repository with over a year of snapshots, taken at
# the paths the verb uses so forget groups them with its own.
export LAKE_BACKUP_DATA_REPO="$T/backups/retention"
r "$LAKE_BACKUP_DATA_REPO" init --quiet
mkdir -p "$STAGE"
echo 'PGDMP fake catalog' > "$STAGE/catalog.dump"
python3 - "$T/times.txt" <<'PY'
import sys, datetime as dt
now = dt.datetime.now(dt.timezone.utc).replace(hour=3, minute=27, second=0, microsecond=0)
# Every night for 20 days, then weekly back to 420 days: each rule has more
# buckets than it keeps (20 days > 14, about 61 weeks > 8, 14 months > 12).
days = list(range(1, 21)) + list(range(21, 421, 7))
with open(sys.argv[1], "w") as f:
    for d in days:
        f.write((now - dt.timedelta(days=d)).strftime("%Y-%m-%d %H:%M:%S") + "\n")
PY
while read -r when; do
  r "$LAKE_BACKUP_DATA_REPO" backup --quiet --host lake-skeleton --tag lake-nightly \
    --time "$when" -- "$STAGE" "$DATA" >/dev/null
done < "$T/times.txt"
rm -rf "$STAGE"
check "the run applying retention exits 0" 0 "$(run)"
r "$LAKE_BACKUP_DATA_REPO" snapshots --json > "$T/kept.json" 2>/dev/null
# restic's rule, written out independently: per rule, walk newest first and
# keep a snapshot whose bucket differs from the last one kept by that rule,
# until the rule has its count; a rule left short also keeps the oldest. The
# kept set is the union.
want_got="$(python3 - "$T/kept.json" "$T/times.txt" <<'PY'
import json, re, sys, datetime as dt
kept = json.load(open(sys.argv[1]))
def parse(s):
    # restic writes nanoseconds; fromisoformat takes at most microseconds.
    return dt.datetime.fromisoformat(re.sub(r"(\.\d{6})\d+", r"\1", s))
times = [dt.datetime.strptime(l.strip(), "%Y-%m-%d %H:%M:%S") for l in open(sys.argv[2]) if l.strip()]
# restic reads --time as local time and buckets in the snapshot's own zone,
# so the written times are the bucketed ones. The verb's own snapshot is the
# newest; its zone is local too.
newest = max(parse(s["time"]).astimezone().replace(tzinfo=None) for s in kept)
alls = sorted(times + [newest], reverse=True)
def keep(n, key):
    out, last = set(), None
    for t in alls:
        k = key(t)
        if k != last:
            if len(out) >= n: break
            out.add(t); last = k
    # restic 0.16: a rule with buckets left to fill also keeps the oldest.
    if len(out) < n:
        out.add(alls[-1])
    return out
want = keep(14, lambda t: t.date()) | keep(8, lambda t: t.isocalendar()[:2]) | keep(12, lambda t: (t.year, t.month))
print(len(want), len(kept))
PY
)"
want="${want_got%% *}"
check "restic kept the $want snapshots the policy names, of $(($(wc -l < "$T/times.txt") + 1))" "$want" "${want_got##* }"

echo
echo "lake_backup_unit: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
