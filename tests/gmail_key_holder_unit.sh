#!/usr/bin/env bash
#
# Unit test for scripts/gmail/gmail_key_holder.py (system_3 #14170): the
# refusals at start and at the key socket, fd-3-only delivery to the children,
# the no-key day, exit 3, the schedule across a DST change and the class-only
# excepthooks, each with a negative control. The holder uses the standard
# library alone, so this runs on the host python. No network, no docker, no
# real key material.
#
# Usage: ./tests/gmail_key_holder_unit.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
PYTHONDONTWRITEBYTECODE=1 timeout 300 python3 tests/gmail_key_holder_test.py
