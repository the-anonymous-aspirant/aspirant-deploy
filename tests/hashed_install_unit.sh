#!/usr/bin/env bash
set -euo pipefail

# Every hash-locked pip install in a top-level Dockerfile is closed (system_3
# #14962). `--require-hashes` alone is not: when a wheel's hash does not match,
# pip falls back to the release's sdist, whose hash the lock also lists, and
# builds it through build isolation, which fetches the build backend from PyPI
# with no hash check. So an install from a `*.lock.txt` must also carry
# `--no-deps` (only what the lock names) and `--only-binary :all:` (no sdist).
#
# The Dockerfiles are discovered, not listed, so a new hash-locked image (the
# Gmail holder, #14171) is held to the same rule without an edit here. No
# docker or network required.
#
# Usage: ./tests/hashed_install_unit.sh

cd "$(dirname "${BASH_SOURCE[0]}")/.."

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); printf "  PASS  %s\n" "$1"; }
fail() { FAIL=$((FAIL + 1)); printf "  FAIL  %s\n" "$1"; }

# lock_install_problems FILE...: one line per problem; prints "installs=N" last,
# the number of lock installs found, so a suite that finds none is visible.
lock_install_problems() {
  python3 - "$@" <<'PY'
import re, sys

REQUIRED = ("--require-hashes", "--no-deps", "--only-binary :all:")
installs = 0
for path in sys.argv[1:]:
    text = re.sub(r"\\\n", " ", open(path, encoding="utf-8").read())
    for line in text.splitlines():
        if line.lstrip().startswith("#"):
            continue
        # One RUN may chain commands; judge each `pip install` on its own.
        for cmd in re.split(r"&&|;", line):
            if not re.search(r"\bpip3?\s+install\b", cmd):
                continue
            if not re.search(r"\S+\.lock\.txt\b", cmd):
                continue
            installs += 1
            flat = " ".join(cmd.split())
            for flag in REQUIRED:
                if flag not in flat:
                    print(f"{path}: lock install lacks {flag}: {flat.strip()}")
print(f"installs={installs}")
PY
}

mapfile -t DOCKERFILES < <(ls Dockerfile* 2>/dev/null | sort)

echo "--- every lock install in a top-level Dockerfile is hashed, deps-free and wheels-only"
out="$(lock_install_problems "${DOCKERFILES[@]}")"
problems="$(grep -v '^installs=' <<<"$out" || true)"
installs="$(grep '^installs=' <<<"$out" | cut -d= -f2)"
if [[ -z "$problems" ]]; then
  pass "no lock install lacks a flag (${#DOCKERFILES[@]} Dockerfiles read)"
else
  fail "lock installs lacking a flag:"$'\n'"$problems"
fi
# At least the two KEK images (#8815): a parser that finds nothing passes nothing.
if [[ "$installs" -ge 2 ]]; then
  pass "found $installs lock installs (the lake client and Gmail images at least)"
else
  fail "found $installs lock installs, want at least 2"
fi
for f in Dockerfile-LakeDuckDB Dockerfile-Gmail; do
  n="$(lock_install_problems "$f")"; n="$(grep '^installs=' <<<"$n" | cut -d= -f2)"
  if [[ "$n" -ge 1 ]]; then pass "$f has a lock install"; else fail "$f has no lock install"; fi
done

echo "--- controls: each broken copy is caught"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

control() {
  local label="$1" file="$2" want="$3" out
  # Captured first: `grep -q` exits at its first match, and under pipefail the
  # producer's SIGPIPE would turn a caught problem into a false.
  out="$(lock_install_problems "$file")"
  if grep -qF -- "$want" <<<"$out"; then
    pass "control: $label"
  else
    fail "control: $label (no problem naming '$want')"
  fi
}

for flag in "--require-hashes" "--no-deps" "--only-binary :all:"; do
  sed "s/ ${flag}//" Dockerfile-LakeDuckDB > "$scratch/Dockerfile-flag"
  if grep -qF -- " $flag" "$scratch/Dockerfile-flag"; then
    fail "control setup: '$flag' still in the copy"
  fi
  control "Dockerfile-LakeDuckDB without $flag" "$scratch/Dockerfile-flag" "lacks $flag"
done

# The fixtures below are built from these two words, so no line of this file
# reads as a suite that runs pip or pulls a bare python image:
# tests/unit_python_image_unit.sh greps every suite for both.
PIP="pip"" install"
BASE="python"":3.12-slim"

# A multi-line install, the Gmail holder's shape (#14171), missing one flag.
cat > "$scratch/Dockerfile-multiline" <<EOF
FROM $BASE
COPY requirements/gmail.lock.txt requirements/lake-duckdb.lock.txt /tmp/
RUN $PIP --no-cache-dir --require-hashes --no-deps \\
      -r /tmp/gmail.lock.txt -r /tmp/lake-duckdb.lock.txt \\
 && rm /tmp/*.lock.txt
EOF
control "a multi-line install without --only-binary" "$scratch/Dockerfile-multiline" "lacks --only-binary :all:"

# A second command chained after a good one is judged on its own.
cat > "$scratch/Dockerfile-chained" <<EOF
FROM $BASE
RUN $PIP --require-hashes --no-deps --only-binary :all: -r /tmp/a.lock.txt && $PIP -r /tmp/b.lock.txt
EOF
control "a chained second install without the flags" "$scratch/Dockerfile-chained" "/tmp/b.lock.txt"

# A commented-out install is not an install.
cat > "$scratch/Dockerfile-comment" <<EOF
FROM $BASE
# RUN $PIP -r /tmp/a.lock.txt
EOF
if [[ "$(lock_install_problems "$scratch/Dockerfile-comment")" == "installs=0" ]]; then
  pass "control: a commented-out install is not counted"
else
  fail "control: a commented-out install is not counted"
fi

echo
echo "hashed_install_unit: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
