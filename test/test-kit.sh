#!/usr/bin/env bash
# shellcheck disable=SC2015 # pass and fail always succeed: `check && pass || fail` is if/else
# End-to-end test of the server kit: Traefik with the Sablier plugin, Sablier
# behind its socket proxy, and one fixture stack, with a 30-second session.
# Checks that:
#   - a request without the publishable key, or with another key, wakes nothing;
#   - a request with the key wakes the stack and is answered;
#   - while awake, a keyless request is served (public storage URLs);
#   - the stack stops once its session ends without traffic;
#   - a browser navigation gets the waiting page;
#   - a stack started outside Sablier (a deploy) is adopted and stopped when idle.
#
#   test/test-kit.sh                     build ./Dockerfile, then test
#   BASE_IMAGE=<ref> test/test-kit.sh    use an image that already exists
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

id="lullabase-kit-$$"
net="$id-net"
stack="$id-stack"
host=demo.localhost
work=$(mktemp -d)
cleanup() {
  if [ "$failures" -gt 0 ]; then
    for c in "$id-traefik" "$id-sablier-1"; do echo "--- $c"; docker logs "$c" 2>&1 | tail -n 20 || true; done
  fi
  docker rm -f "$id-traefik" "$stack" >/dev/null 2>&1 || true
  LULLABASE_NETWORK="$net" docker compose -p "$id" -f "$root/kit/compose.yaml" down -v >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  docker volume rm -f "$id-data" >/dev/null 2>&1 || true
  docker image rm -f "$id-fixture" >/dev/null 2>&1 || true
  remove_built_base
  rm -rf "$work"
}
trap cleanup EXIT

PUBLISHABLE_KEY="sb_publishable_$(rand 31)"
# The plugin the kit pins, so a version bump there is what this test runs.
plugin_version=$(yq '.experimental.plugins.sablier.version' "$root/kit/traefik-static.yml")

build_images "$id-base" "$id-fixture"

docker network create "$net" >/dev/null
LULLABASE_NETWORK="$net" LULLABASE_SESSION=30s \
  docker compose -p "$id" -f "$root/kit/compose.yaml" up -d --quiet-pull >/dev/null 2>&1

# Created, not started: Sablier starts it.
docker create --name "$stack" --network "$net" --network-alias demo \
  -l sablier.enable=true -l sablier.group=demo --restart no \
  -v "$id-data:/home/supabase/.supabase/stacks" \
  -e SUPABASE_AUTH_JWT_SECRET="$(rand 48)" \
  -e SUPABASE_AUTH_PUBLISHABLE_KEY="$PUBLISHABLE_KEY" \
  -e SUPABASE_AUTH_SECRET_KEY="sb_secret_$(rand 31)" \
  -e SUPABASE_API_EXTERNAL_URL="http://$host" \
  "$id-fixture" >/dev/null

mkdir -p "$work/dynamic"
"$root/kit/route.sh" --name demo --host "$host" --publishable-key "$PUBLISHABLE_KEY" \
  --entrypoint web --no-tls --keep-alive 10s >"$work/dynamic/demo.yml"
chmod -R a+rX "$work"

docker run -d --name "$id-traefik" --network "$net" -p 127.0.0.1::80 \
  -v "$work/dynamic:/dynamic:ro" traefik:v3.8 \
  --entrypoints.web.address=:80 --providers.file.directory=/dynamic \
  --experimental.plugins.sablier.modulename=github.com/sablierapp/sablier-traefik-plugin \
  --experimental.plugins.sablier.version="$plugin_version" >/dev/null
url="http://$(docker port "$id-traefik" 80/tcp | head -n1)"

running() { [ "$(docker inspect -f '{{.State.Running}}' "$stack")" = true ]; }
code() { # [curl args...] -> HTTP status of GET $path (default /rest/v1/notes)
  curl -s -o /dev/null -m 90 -w '%{http_code}' -H "Host: $host" "$@" "$url${path:-/rest/v1/notes}" || true
}
# Ready once the keyless route answers for the sleeping stack: 502, not 404 (no route) or 000.
traefik_ready() { [ "$(code)" = 502 ]; }
wait_until 60 traefik_ready || { fail "Traefik did not load the route"; exit 1; }

# 1. Keyless or wrong-key requests wake nothing.
c=$(code); sleep 5
[ "$c" = 502 ] || fail "keyless request while asleep: $c, expected 502"
running && fail "a keyless request woke the stack" || pass "keyless request: $c, stack still asleep"
c=$(code -H "apikey: sb_publishable_not-this-one"); sleep 5
running && fail "a wrong key woke the stack" || pass "wrong key: $c, stack still asleep"

# 2. The publishable key wakes it, and the request is answered.
started=$SECONDS
c=$(code -H "apikey: $PUBLISHABLE_KEY")
# Running afterwards, so a waiting page (also 200) cannot pass for a wake.
if [ "$c" = 200 ] && running; then pass "keyed request woke the stack and got 200 in $((SECONDS - started))s"; else fail "keyed request: $c"; fi
c=$(path=/auth/v1/health code --get --data-urlencode "apikey=$PUBLISHABLE_KEY")
[ "$c" = 200 ] && pass "apikey query parameter (websockets) passes" || fail "apikey query: $c"

# 3. While awake, keyless requests are served.
c=$(code); [ "$c" = 200 ] && pass "awake: keyless request served" || fail "awake keyless request: $c"

# 4. The session ends without traffic and the stack stops.
stopped() { ! running; }
started=$SECONDS
if wait_until 180 stopped; then pass "stopped $((SECONDS - started))s after the last request (session 30s)"; else fail "still running 180s after the last request"; fi

# 5. A browser navigation gets the waiting page, then the stack wakes.
page=$(curl -s -m 30 -H "Host: $host" -H 'Accept: text/html' -H 'Sec-Fetch-Mode: navigate' \
  -H 'Sec-Fetch-Dest: document' "$url/rest/v1/?apikey=$PUBLISHABLE_KEY")
grep -q 'is waking up' <<<"$page" && pass "browser navigation: waiting page" || fail "browser navigation: no waiting page"
wait_until 90 running && pass "the waiting page woke the stack" || fail "the waiting page did not wake the stack"
wait_until 240 stopped || fail "did not stop after the waiting page's session"

# 6. A start outside Sablier (a deploy) is adopted, then stopped once idle.
docker start "$stack" >/dev/null
started=$SECONDS
sleep 10
running && pass "external start: left running" || fail "external start: stopped at once"
if wait_until 240 stopped; then pass "external start: stopped $((SECONDS - started))s later, idle"; else fail "external start: never stopped"; fi

finish
