#!/usr/bin/env bash
#
# The unit suites' shared Python image (system_3 #14342).
#
# Twelve suites used to `pip install` from PyPI in a fresh python:3.11-slim on
# every run, so a slow PyPI failed whichever of them was fetching at the time.
# They now run in the image tests/unit_python.sh builds once from
# tests/unit-python/. This suite holds that in place:
#
#   1. host, no docker: no suite runs `pip install`, and none runs a bare
#      python:<version> image, which a pruned host would pull from Docker Hub
#      (#14455). A negative control shows each check catches one. The image's
#      tag changes when its pins do.
#   2. container: every pinned package imports at its pinned version with the
#      network off, so a run after the first needs no PyPI.
#
# Usage: ./tests/unit_python_image_unit.sh

set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. tests/unit_python.sh

fails=0
pass() { echo "  [PASS] $1"; }
fail() { echo "  [FAIL] $1${2:+ — $2}"; fails=$((fails + 1)); }

# The files given that run `pip install` on a line that is not a comment.
pip_installers() { grep -lE '^[^#]*pip install' "$@" 2>/dev/null; }

echo "suite 1: host"
# This file is left out: its negative control below writes a pip install.
found="$(pip_installers $(ls tests/*.sh | grep -v "/unit_python_image_unit.sh$"))"
if [ -z "$found" ]; then
  pass "no suite runs pip install"
else
  fail "a suite runs pip install, so it fetches from PyPI on every run" "$(echo $found)"
fi
probe="$(mktemp)"
printf '  sh -c "pip install --quiet duckdb==1.5.4 && python x.py"\n' >"$probe"
if [ -n "$(pip_installers "$probe")" ]; then
  pass "negative control: the check finds a pip install"
else
  fail "negative control: the check misses a pip install, so its pass means nothing"
fi
rm -f "$probe"

# The files given that name a bare python:<version> image on a line that is
# not a comment. Such a tag is pulled whenever a prune has removed it (#14455).
bare_pythons() { grep -lE '^[^#]*python:[0-9]' "$@" 2>/dev/null; }
# This file is left out: its negative control below writes a bare tag.
found="$(bare_pythons $(ls tests/*.sh | grep -v "/unit_python_image_unit.sh$"))"
if [ -z "$found" ]; then
  pass "no suite runs a bare python image, so none pulls from Docker Hub"
else
  fail "a suite runs a bare python image, which a pruned host pulls" "$(echo $found)"
fi
probe="$(mktemp)"
printf '  docker run --rm python:3.11-slim python - <<EOF\n' >"$probe"
if [ -n "$(bare_pythons "$probe")" ]; then
  pass "negative control: the check finds a bare python image"
else
  fail "negative control: the check misses a bare python image, so its pass means nothing"
fi
rm -f "$probe"

here="$(cat tests/unit-python/Dockerfile tests/unit-python/requirements.txt | sha256sum | cut -c1-12)"
bumped="$( (cat tests/unit-python/Dockerfile tests/unit-python/requirements.txt; echo 'moto[server]==0.0.0') | sha256sum | cut -c1-12)"
if grep -qF 'cat "$dir/Dockerfile" "$dir/requirements.txt" | sha256sum | cut -c1-12' tests/unit_python.sh \
   && [ "$here" != "$bumped" ]; then
  pass "the tag is a hash of the Dockerfile and the pins, so a new pin builds a new image"
else
  fail "the tag does not follow the pins; a changed pin would reuse the old image"
fi

echo
echo "suite 2: the image, network off"
if ! command -v docker >/dev/null 2>&1; then
  echo "[FAIL] docker not available; the image cannot be checked" >&2
  exit 1
fi
image="$(unit_python_image)" || exit 1
if [ "$image" = "aspirant-deploy-unit-python:$here" ]; then
  pass "unit_python_image names the hashed tag ($image)"
else
  fail "unit_python_image named $image, not aspirant-deploy-unit-python:$here"
fi
pins="$(grep -vE '^[[:space:]]*(#|$)' tests/unit-python/requirements.txt)"
if docker run --rm -i --network none -e PINS="$pins" "$image" python - <<'PY'
import importlib, importlib.metadata as md, os, re, sys
bad = []
for line in os.environ["PINS"].split("\n"):
    m = re.fullmatch(r"([A-Za-z0-9_.-]+)(?:\[[^]]*\])?==(\S+)", line.strip())
    if not m:
        bad.append(f"not an exact pin: {line!r}")
        continue
    name, want = m.groups()
    have = md.version(name)
    if have != want:
        bad.append(f"{name}: {have} installed, {want} pinned")
for mod in ("duckdb", "pytz", "boto3", "cryptography", "moto", "moto.server", "psycopg"):
    try:
        importlib.import_module(mod)
    except Exception as e:  # report every failure, not only the first
        bad.append(f"import {mod}: {e}")
for b in bad:
    print("   ", b)
sys.exit(1 if bad else 0)
PY
then
  pass "every pin imports at its pinned version with --network none"
else
  fail "a pinned package is missing, at another version, or needs the network"
fi

echo
if [ "$fails" -eq 0 ]; then
  echo "[PASS] unit python image: all checks passed"
  exit 0
fi
echo "[FAIL] unit python image: $fails check(s) failed"
exit 1
