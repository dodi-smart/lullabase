# Shared by the test scripts: source it after `set`. pass and fail always succeed,
# so `check && pass || fail` is an if/else in the scripts.
# shellcheck shell=bash

here=$(cd "$(dirname "${BASH_SOURCE[1]}")" && pwd)
root=$(dirname "$here")
failures=0

pass() { printf 'ok   %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*"; failures=$((failures + 1)); }

# Prints the summary and exits non-zero when a check failed.
finish() {
  if [ "$failures" -gt 0 ]; then echo "$failures check(s) failed"; exit 1; fi
  echo "all checks passed"
}

rand() { head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c "$1"; }

wait_until() { # seconds command...
  local deadline=$((SECONDS + $1)); shift
  while [ "$SECONDS" -lt "$deadline" ]; do "$@" && return 0; sleep 2; done
  return 1
}

# Builds ./Dockerfile as $1 unless BASE_IMAGE names an image, then the fixture
# product on it as $2. Sets base to the image the fixture was built on.
build_images() { # base-tag fixture-tag
  base="${BASE_IMAGE:-$1}"
  [ -n "${BASE_IMAGE:-}" ] || { echo "building $base"; docker build -q -t "$base" "$root" >/dev/null; }
  echo "building the fixture product"
  docker build -q --build-arg "BASE=$base" -t "$2" "$here/fixture" >/dev/null
}

# Removes the base image this run built (not one BASE_IMAGE named).
remove_built_base() { [ -n "${BASE_IMAGE:-}" ] || docker image rm -f "$base" >/dev/null 2>&1 || true; }
