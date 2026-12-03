#!/usr/bin/env bash
#
# Unit test for scripts/whatsapp/whatsapp_parse.py (system_3 #13303): both
# export dialects, the date-order detection and its refusals, multi-line,
# system, deleted and attachment lines, UTC conversion, the zip's members
# (only the chat text is ever opened), the run directory's files and modes,
# and the counts-only output. Every chat is synthetic and built by the test.
# The parser is standard library only, so this runs on the host's python3
# (3.9 or later, for zoneinfo) with the system's time zone database.
#
# Usage: ./tests/whatsapp_parse_unit.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
echo "Running tests/whatsapp_parse_test.py with $(python3 --version 2>&1) ..."
set +e
out="$(PYTHONDONTWRITEBYTECODE=1 python3 tests/whatsapp_parse_test.py 2>&1)"
rc=$?
set -e
echo "$out"
if [[ $rc -ne 0 ]]; then echo "whatsapp_parse_unit: FAILED (exit $rc)"; exit 1; fi
if printf '%s\n' "$out" | grep -qE 'skipped|SKIP'; then
  echo "[FAIL] a test was skipped; every check must run"; exit 1
fi
ran=$(printf '%s\n' "$out" | sed -n 's/^Ran \([0-9]*\) tests.*/\1/p')
if [[ -z "$ran" || "$ran" -lt 35 ]]; then echo "[FAIL] expected at least 35 tests, ran '${ran:-none}'"; exit 1; fi
echo "whatsapp_parse_unit: ${ran} passed, 0 failed"
