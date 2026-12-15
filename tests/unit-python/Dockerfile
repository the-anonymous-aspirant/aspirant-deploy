# The Python the unit suites run their roundtrips in (system_3 #14342).
#
# Before this, each of 12 suites started python:3.11-slim and ran
# `pip install` from PyPI on every run, so a slow PyPI failed whichever suite
# happened to fetch at the time, whatever the PR changed (aspirant-deploy PR
# 184 went red three times at one head that way). tests/unit_python.sh builds
# this image once, under a tag taken from this file and requirements.txt, and
# every suite after that runs with no PyPI request. Built only by the tests;
# nothing ships it.
FROM python:3.11-slim@sha256:7032841967d07aa3353905945dc186901c89b6b319c61425f4439f677a4a8a34
COPY requirements.txt /tmp/unit-python-requirements.txt
# The pip cache is a BuildKit cache mount: it stays on the host, out of the
# image, so a build that PyPI drops part-way keeps the wheels it already has and
# the next attempt fetches only the rest.
RUN --mount=type=cache,target=/root/.cache/pip \
    pip install --disable-pip-version-check --root-user-action=ignore \
      --timeout 120 --retries 5 -r /tmp/unit-python-requirements.txt \
    && rm /tmp/unit-python-requirements.txt
