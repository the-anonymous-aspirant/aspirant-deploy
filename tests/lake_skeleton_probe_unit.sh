#!/usr/bin/env bash
#
# Test surface for scripts/lake/probe.py, the round-trip probe used by
# lake_skeleton_verify.py section 1 (system_3 #15399).
#
# Bare python, no docker, no lake: round_trip_probe takes only a `con` with
# `.execute(sql).fetchone()` and an `s3_client` with `.delete_object(...)`,
# so both are fakes here. That is the property this module exists to have —
# the probe's cleanup has to be pinned without a live Garage bucket.
#
# Usage: ./tests/lake_skeleton_probe_unit.sh

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

PY="${PYTHON:-python3}"
fails=0
pass() { echo "  [PASS] $1"; }
fail() { echo "  [FAIL] $1${2:+ — $2}"; fails=$((fails + 1)); }

echo "round_trip_probe, fakes only:"
if "$PY" - <<'PROBE'; then
import sys
sys.path.insert(0, "scripts/lake")
from probe import round_trip_probe, PROBE_KEY

calls = []


class FakeCursor:
    def __init__(self, row):
        self._row = row

    def fetchone(self):
        return self._row


class FakeCon:
    """Answers the read-back SELECT with (42, 'synthetic probe'); records every SQL statement."""

    def execute(self, sql):
        calls.append(sql)
        if sql.startswith("SELECT"):
            return FakeCursor((42, "synthetic probe"))
        return FakeCursor(None)


class DeletingS3:
    def __init__(self):
        self.deleted = []

    def delete_object(self, Bucket, Key):
        self.deleted.append((Bucket, Key))


class RefusingS3:
    def delete_object(self, Bucket, Key):
        raise RuntimeError("AccessDenied: synthetic refusal")


problems = []

# --- the happy path: read back correctly, delete succeeds -------------------
calls.clear()
s3 = DeletingS3()
read_ok, read_detail, delete_ok, delete_detail = round_trip_probe(FakeCon(), s3, "lake-raw")
if not (read_ok and delete_ok):
    problems.append(f"happy path did not pass both halves: read_ok={read_ok} delete_ok={delete_ok}")
if s3.deleted != [("lake-raw", PROBE_KEY)]:
    problems.append(f"delete_object was not called with the bucket and probe key: {s3.deleted}")
if not any(sql.startswith("COPY") and "lake-raw" in sql for sql in calls):
    problems.append("the probe was not written into the named bucket")
print("  [PASS] read-back ok and delete ok on the happy path" if read_ok and delete_ok
      else "  [FAIL] happy path")
print(f"  [PASS] delete_object called with (bucket, {PROBE_KEY!r})" if s3.deleted == [("lake-raw", PROBE_KEY)]
      else f"  [FAIL] delete_object call: {s3.deleted}")

# --- the failure this task exists to close: a delete that fails must FAIL ---
# not be swallowed into a silent pass, independently of the read-back outcome.
read_ok2, _, delete_ok2, delete_detail2 = round_trip_probe(FakeCon(), RefusingS3(), "lake-raw")
if not read_ok2:
    problems.append("read-back should still succeed when only the delete fails")
if delete_ok2:
    problems.append("a delete_object that raises must report delete_ok=False, not True")
if "synthetic refusal" not in delete_detail2:
    problems.append(f"the delete failure's detail does not name the cause: {delete_detail2!r}")
print("  [PASS] a failing delete_object is reported as delete_ok=False, read_ok still True" if (read_ok2 and not delete_ok2)
      else "  [FAIL] a failing delete did not surface independently of the read-back")
print("  [PASS] the failure detail names the underlying exception" if "synthetic refusal" in delete_detail2
      else "  [FAIL] the failure detail is silent about the cause")

# --- a mismatched read-back must still be caught as before -------------------
class WrongCon(FakeCon):
    def execute(self, sql):
        calls.append(sql)
        if sql.startswith("SELECT"):
            return FakeCursor((0, "wrong"))
        return FakeCursor(None)

read_ok3, detail3, delete_ok3, _ = round_trip_probe(WrongCon(), DeletingS3(), "lake-raw")
if read_ok3:
    problems.append("a wrong read-back row must still fail read_ok")
if not delete_ok3:
    problems.append("the delete still runs (and succeeds) even when the read-back was wrong")
print("  [PASS] a wrong read-back is caught and the delete still runs" if (not read_ok3 and delete_ok3)
      else "  [FAIL] wrong read-back handling")

for problem in problems:
    print(f"  [FAIL] {problem}")
sys.exit(1 if problems else 0)
PROBE
  pass "round_trip_probe: happy path, delete failure, and a wrong read-back all pin correctly"
else
  fail "round_trip_probe did not behave as pinned above"
fi

echo
echo "static: lake_skeleton_verify.py uses the extracted probe, not an inline copy:"
if grep -q '^from probe import round_trip_probe' scripts/lake_skeleton_verify.py; then
  pass "the verify imports round_trip_probe"
else
  fail "the verify does not import round_trip_probe from scripts/lake/probe.py"
fi
if grep -qE 'con\.execute\(f"COPY \(SELECT 42' scripts/lake_skeleton_verify.py; then
  fail "the verify still writes the probe inline" \
       "the round trip (and its delete) belongs in scripts/lake/probe.py, once"
else
  pass "the verify no longer writes the probe inline"
fi
if grep -q 'leaves no probe object behind' scripts/lake_skeleton_verify.py; then
  pass "the verify reports the probe's delete as its own check"
else
  fail "the verify does not check the probe's delete" \
       "a delete that fails must fail verify, not pass silently"
fi

echo
if [ "$fails" -eq 0 ]; then
  echo "[PASS] lake skeleton probe: all checks passed"
  exit 0
fi
echo "[FAIL] lake skeleton probe: $fails check(s) failed"
exit 1
