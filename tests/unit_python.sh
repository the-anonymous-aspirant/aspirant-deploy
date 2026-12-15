# shellcheck shell=bash
#
# Sourced by the unit suites that run Python in a container (system_3 #14342).
#
#   . "$(dirname "${BASH_SOURCE[0]}")/unit_python.sh"
#   IMAGE="$(unit_python_image)" || exit 1
#
# Prints the tag of the image built from tests/unit-python/, building it first
# if this host does not have it. The tag is a hash of the Dockerfile and
# requirements.txt, so the build, and its one round of PyPI fetches, happens
# once per change to either file (or after the image is pruned), never once per
# suite. The suites then run `python` in it with no `pip install`.
#
# Not a *_unit.sh, so tests/run_unit.sh does not run it as a suite;
# tests/unit_python_image_unit.sh tests it.

unit_python_image() {
  local dir tag
  dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/unit-python"
  tag="aspirant-deploy-unit-python:$(cat "$dir/Dockerfile" "$dir/requirements.txt" | sha256sum | cut -c1-12)"
  # `command`: lake_move_layers_unit.sh shadows docker with a fake in suite 1.
  if ! command docker image inspect "$tag" >/dev/null 2>&1; then
    echo "unit-python: $tag is not on this host; building it (the one PyPI fetch)" >&2
    if ! command docker build -q -t "$tag" "$dir" >&2; then
      echo "FAIL: could not build $tag from $dir" >&2
      return 1
    fi
  fi
  printf '%s\n' "$tag"
}
