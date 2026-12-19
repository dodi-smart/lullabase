#!/usr/bin/env bash
# shellcheck disable=SC2015 # pass and fail always succeed: `check && pass || fail` is if/else
# Builds the image and a fixture product on it, then checks what a staging stack
# must guarantee:
#   - it refuses to start with the CLI's public demo keys, and prints no key;
#   - it turns healthy, and REST honours the real keys, not the demo ones;
#   - a new stack is seeded once; after a hard kill, a redeploy with a new
#     migration starts, applies it and keeps the data;
#   - it stops cleanly on SIGTERM.
#
#   test/test-image.sh                 build ./Dockerfile, then test it
#   BASE_IMAGE=<ref> test/test-image.sh   test an image that already exists
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

id="lullabase-test-$$"
volume="$id-data"
work=$(mktemp -d)
cleanup() {
  docker rm -f "$id" "$id-demo" >/dev/null 2>&1 || true
  docker volume rm -f "$volume" >/dev/null 2>&1 || true
  docker image rm -f "$id-v1" "$id-v2" >/dev/null 2>&1 || true
  remove_built_base
  rm -rf "$work"
}
trap cleanup EXIT

JWT_SECRET=$(rand 48)
PUBLISHABLE_KEY="sb_publishable_$(rand 31)"
SECRET_KEY="sb_secret_$(rand 31)"
# The demo values the entrypoint refuses, read from it so the two cannot drift.
demo() { sed -n "s/^$1=\"\(.*\)\"$/\1/p" "$root/bin/lullabase"; }
DEMO_PUBLISHABLE_KEY=$(demo DEMO_PUBLISHABLE_KEY)
# The CLI's demo service_role JWT, signed with its demo JWT secret.
DEMO_SERVICE_JWT="eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZS1kZW1vIiwicm9sZSI6InNlcnZpY2Vfcm9sZSIsImV4cCI6MTk4MzgxMjk5Nn0.EGIM96RAZx35lJzdJsyH-qQwv8Hdp7fsn3W0YpN81IU"

build_images "$id-base" "$id-v1"
# The demo secret key, from the CLI itself; the entrypoint holds only its hash.
DEMO_SECRET_KEY=$(docker run --rm --entrypoint sh "$base" -c \
  'grep -aoE "sb_secret_[A-Za-z0-9_-]{31}" "$(command -v supabase)" | head -n1')
[ "$(printf '%s' "$DEMO_SECRET_KEY" | shasum -a 256 | cut -c1-64)" = "$(demo DEMO_SECRET_KEY_SHA256)" ] \
  && pass "the CLI's demo secret key matches the entrypoint's hash" \
  || fail "the CLI's demo secret key does not match the entrypoint's hash"
cp -R "$here/fixture/." "$work/"
cp "$here"/fixture-v2/*.sql "$work/supabase/migrations/"
docker build -q --build-arg "BASE=$base" -t "$id-v2" "$work" >/dev/null

SIGNING_KEYS=$(docker run --rm --entrypoint supabase "$id-v1" gen signing-key --algorithm ES256 2>/dev/null)

keys() { # publishable-key [secret-key]: the stack's env, as docker run arguments
  printf '%s\n' -e "SUPABASE_AUTH_JWT_SECRET=$JWT_SECRET" -e "SUPABASE_AUTH_PUBLISHABLE_KEY=$1" \
    -e "SUPABASE_AUTH_SECRET_KEY=${2:-$SECRET_KEY}" -e SUPABASE_API_EXTERNAL_URL=https://api.example.test
}

start() { # image
  mapfile -t env < <(keys "$PUBLISHABLE_KEY")
  docker run -d --name "$id" -p 127.0.0.1::8000 -v "$volume:/home/supabase/.supabase/stacks" \
    "${env[@]}" -e LULLABASE_SIGNING_KEYS="$SIGNING_KEYS" "$1" >/dev/null
  url="http://$(docker port "$id" 8000/tcp | head -n1)"
}

healthy() { [ "$(docker inspect -f '{{.State.Health.Status}}' "$id" 2>/dev/null)" = healthy ]; }
wait_healthy() { # seconds label: fails with the stack's last log lines and exits
  local started=$SECONDS
  if wait_until "$1" healthy; then pass "$2 after $((SECONDS - started))s"; return; fi
  fail "$2: not within $1s"
  docker logs "$id" 2>&1 | tail -n 30
  exit 1
}

get() { # path key [bearer]
  curl -s -m 30 -H "apikey: $2" ${3:+-H "Authorization: Bearer $3"} "$url$1"
}

no_secret_in_logs() { # label
  local logs
  logs=$(docker logs "$1" 2>&1)
  if grep -qF -e "$JWT_SECRET" -e "$PUBLISHABLE_KEY" -e "$SECRET_KEY" -e '"d":' <<<"$logs"; then
    fail "$2: a key appears in the logs"
  else
    pass "$2: no key in the logs"
  fi
}

# 1. Demo keys are refused before anything starts.
mapfile -t env < <(keys "$DEMO_PUBLISHABLE_KEY")
docker run --name "$id-demo" "${env[@]}" "$id-v1" >/dev/null 2>&1 && fail "demo publishable key: the container started" \
  || pass "demo publishable key: refused"
no_secret_in_logs "$id-demo" "refused start"
docker rm -f "$id-demo" >/dev/null 2>&1
mapfile -t env < <(keys "$PUBLISHABLE_KEY" "$DEMO_SECRET_KEY")
docker run --name "$id-demo" "${env[@]}" "$id-v1" >/dev/null 2>&1 && fail "demo secret key: the container started" \
  || pass "demo secret key: refused"

# 2. A new stack turns healthy, seeded, with the real keys.
start "$id-v1"
wait_healthy 180 "healthy"

[ "$(get /rest/v1/notes "$PUBLISHABLE_KEY" | jq -c .)" = '[{"id":1,"body":"seeded"}]' ] \
  && pass "publishable key reads the seeded row" || fail "publishable key: seeded row missing"
[ "$(get /rest/v1/private_notes "$SECRET_KEY" | jq length)" = 1 ] \
  && pass "secret key reads past row-level security" || fail "secret key: no service role access"
[ "$(get /rest/v1/private_notes "$DEMO_SECRET_KEY" | jq length)" = 0 ] \
  && pass "demo secret key gets no service role" || fail "demo secret key: got service role access"
code=$(curl -s -o /dev/null -m 30 -w '%{http_code}' -H "apikey: $PUBLISHABLE_KEY" \
  -H "Authorization: Bearer $DEMO_SERVICE_JWT" "$url/rest/v1/private_notes")
[ "$code" = 401 ] && pass "demo service JWT rejected (401)" || fail "demo service JWT: got $code"

signup=$(jq -cn --arg pw "Pw-$(rand 24)" '{email: "tester@example.test", password: $pw}')
token=$(curl -s -m 30 -H "apikey: $PUBLISHABLE_KEY" -H 'content-type: application/json' \
  -d "$signup" "$url/auth/v1/signup" | jq -r '.access_token // empty')
alg=$(cut -d. -f1 <<<"$token" | tr '_-' '/+' | base64 -d 2>/dev/null | jq -r .alg 2>/dev/null || true)
[ "$alg" = ES256 ] && pass "auth signs with the given ES256 key" || fail "auth token alg: '${alg:-none}'"

# 3. After a hard kill (as out of memory would), a redeploy with a new migration
#    starts, applies it, keeps the data, and does not seed again.
docker rm -f "$id" >/dev/null
start "$id-v2"
wait_healthy 120 "redeploy healthy"
[ "$(get /rest/v1/tags "$SECRET_KEY" | jq -c .)" = '[]' ] \
  && pass "redeploy applied the new migration" || fail "redeploy: new migration missing"
[ "$(get /rest/v1/notes "$PUBLISHABLE_KEY" | jq length)" = 1 ] \
  && pass "redeploy kept the data and did not seed again" || fail "redeploy: data lost or seeded twice"

# 4. SIGTERM stops the stack cleanly.
started=$SECONDS
docker stop -t 60 "$id" >/dev/null
exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$id")
[ "$exit_code" = 0 ] && pass "stopped cleanly in $((SECONDS - started))s" || fail "stop exit code $exit_code"
no_secret_in_logs "$id" "stack"

finish
