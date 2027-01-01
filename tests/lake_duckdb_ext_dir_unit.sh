#!/usr/bin/env bash
#
# Test surface for the shared guard against a missing
# LAKE_DUCKDB_EXT_DIR (system_3 #15432): `docker run -v <missing
# host path>:...` makes Docker create that path on the host, owned by
# root. `/nonexistent` appeared this way at 12:45:34Z on 2027-01-01,
# from tests/lake_remove_old_buckets_unit.sh (PR 208) run with
# LAKE_DUCKDB_EXT_DIR=/nonexistent.
#
# Three suites:
#
#   1. tests/unit_python.sh's lake_duckdb_ext_dir(): refuses a missing
#      path (custom or default) instead of printing it for a caller to
#      hand to `docker run -v`, and passes an existing one through.
#
#   2. scripts/lake-skeleton.sh's restore_compare_run: the same
#      refusal, inlined rather than sourced (scripts/ does not depend
#      on tests/unit_python.sh), with a negative control proving the
#      check is not vacuous.
#
#   3. acceptance (criterion 3 of #15432): running an actual lake unit
#      test with LAKE_DUCKDB_EXT_DIR pointing at a missing path leaves
#      that path missing.
#
# Usage: ./tests/lake_duckdb_ext_dir_unit.sh

set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. tests/unit_python.sh

fails=0
pass() { echo "  [PASS] $1"; }
fail() { echo "  [FAIL] $1${2:+ — $2}"; fails=$((fails + 1)); }

echo "suite 1: lake_duckdb_ext_dir()"

missing="$(mktemp -u)/no-such-ext-dir"
out="$(LAKE_DUCKDB_EXT_DIR="$missing" lake_duckdb_ext_dir 2>/dev/null)"; rc=$?
err="$(LAKE_DUCKDB_EXT_DIR="$missing" lake_duckdb_ext_dir 2>&1 1>/dev/null)"
if [ "$rc" -ne 0 ] && [ -z "$out" ]; then
  pass "a missing custom path is refused (rc=$rc, nothing printed)"
else
  fail "a missing custom path was not refused" "rc=$rc out=$out"
fi
if [ ! -e "$missing" ]; then
  pass "the refused path was not created"
else
  fail "the refused path exists after the call" "$missing"
fi
case "$err" in
  *"$missing does not exist"*) pass "the refusal names the missing path" ;;
  *) fail "the refusal does not name the missing path" "$err" ;;
esac

real="$(mktemp -d)"
out="$(LAKE_DUCKDB_EXT_DIR="$real" lake_duckdb_ext_dir)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "$real" ]; then
  pass "an existing custom path passes through"
else
  fail "an existing custom path was not passed through" "rc=$rc out=$out"
fi
rm -rf -- "$real"

fake_home="$(mktemp -d)"
out="$(HOME="$fake_home" LAKE_DUCKDB_EXT_DIR= lake_duckdb_ext_dir 2>/dev/null)"; rc=$?
if [ "$rc" -ne 0 ] && [ ! -e "$fake_home/.duckdb/extensions" ]; then
  pass "a missing default (\$HOME/.duckdb/extensions) is refused, not created"
else
  fail "a missing default was not refused" "rc=$rc out=$out"
fi
mkdir -p "$fake_home/.duckdb/extensions"
out="$(HOME="$fake_home" LAKE_DUCKDB_EXT_DIR= lake_duckdb_ext_dir)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "$fake_home/.duckdb/extensions" ]; then
  pass "an existing default (\$HOME/.duckdb/extensions) passes through"
else
  fail "an existing default was not passed through" "rc=$rc out=$out"
fi
rm -rf -- "$fake_home"

echo
echo "suite 2: scripts/lake-skeleton.sh's restore_compare_run (inlined, not sourced)"

fn="$(sed -n '/^restore_compare_run() {/,/^}/p' scripts/lake-skeleton.sh)"
guard_line='if \[ ! -d "\$ext_dir" \]; then'

before_guard() {  # before_guard <function body>: the lines up to the guard's `if`
  printf '%s\n' "$1" | sed -n "1,/$guard_line/p"
}

if printf '%s\n' "$fn" | grep -q 'docker run'; then
  if printf '%s\n' "$(before_guard "$fn")" | grep -q 'docker run'; then
    fail "restore_compare_run runs docker before checking \$ext_dir exists"
  else
    pass "restore_compare_run checks \$ext_dir before any docker run"
  fi
else
  fail "restore_compare_run no longer runs docker at all; is this still the right function?"
fi
if printf '%s\n' "$fn" | grep -q 'return 1'; then
  pass "restore_compare_run returns non-zero on a missing \$ext_dir"
else
  fail "restore_compare_run does not return non-zero on a missing \$ext_dir"
fi

# Negative control: the before_guard() check reads where the `docker run`
# sits relative to the guard, not merely whether a guard line exists
# somewhere — so it must catch a docker run moved ahead of the guard.
ctl='restore_compare_run() {
  docker run --rm true
  if [ ! -d "$ext_dir" ]; then
    return 1
  fi
}'
if printf '%s\n' "$(before_guard "$ctl")" | grep -q 'docker run'; then
  pass "negative control: a docker run moved before the guard is caught"
else
  fail "negative control: the check missed a docker run moved before the guard"
fi

echo
echo "suite 3: acceptance — a lake unit test run with a missing LAKE_DUCKDB_EXT_DIR"
echo "leaves that path missing (#15432 criterion 3)"

if ! command -v docker >/dev/null 2>&1; then
  echo "  [SKIP] docker not available; the acceptance run was NOT checked"
else
  accept_missing="$(mktemp -u)/acceptance-missing-ext-dir"
  log="$(mktemp)"
  LAKE_DUCKDB_EXT_DIR="$accept_missing" bash tests/lake_gmail_link_unit.sh >"$log" 2>&1
  rc=$?
  if [ ! -e "$accept_missing" ]; then
    pass "the missing path was not created by the run"
  else
    fail "the missing path was created by the run" "$accept_missing"
    rm -rf -- "$accept_missing"
  fi
  if [ "$rc" -ne 0 ]; then
    pass "the run refused rather than continuing (rc=$rc)"
  else
    fail "the run exited 0 despite the missing LAKE_DUCKDB_EXT_DIR"
  fi
  if grep -q "$accept_missing does not exist" "$log"; then
    pass "the run's own output names the refusal"
  else
    fail "the run's output does not show the refusal" "$(tail -5 "$log")"
  fi
  rm -f -- "$log"
fi

echo
if [ "$fails" -eq 0 ]; then
  echo "[PASS] lake_duckdb_ext_dir: all checks passed"
  exit 0
fi
echo "[FAIL] lake_duckdb_ext_dir: $fails check(s) failed"
exit 1
