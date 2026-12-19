#!/usr/bin/env bash
# shellcheck disable=SC2015 # pass and fail always succeed: `check && pass || fail` is if/else
# Tests of the kit's scripts that need no Docker: preflight.sh against fixture
# inputs, and route.sh's output and input checks.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

preflight() { # fixture-dir args... -> output; status in $status
  out=$(LULLABASE_PREFLIGHT_FIXTURES="$here/preflight/$1" "$root/kit/preflight.sh" "${@:2}" 2>&1)
  status=$?
}
expect() { # description pattern
  if grep -qE "$2" <<<"$out"; then pass "$1"; else fail "$1"; printf '%s\n' "$out" | sed 's/^/     /'; fi
}

preflight pass
[ "$status" = 0 ] && pass "preflight: a good host passes" || fail "preflight: a good host failed ($status)"
expect "preflight: Traefik 3.8.1 accepted" '^ok   traefik: 3.8.1'
expect "preflight: comma-listed ufw ports read" '^ok   firewall: allows only 22,80,443'
expect "preflight: loopback-published port ignored" '^ok   published'
expect "preflight: two stacks plus one fit" '^ok   budget: 2 stack\(s\) capped at 2400 MiB plus 1200m fits 12g'

preflight fail
[ "$status" = 1 ] && pass "preflight: a bad host fails" || fail "preflight: a bad host exited $status"
expect "preflight: Traefik 3.6 refused" '^FAIL traefik: 3.6.4'
expect "preflight: an extra ufw port named" '^FAIL firewall: also allows 8000$'
expect "preflight: a public database port named" '^FAIL published: .*db:54321'
expect "preflight: eight stacks plus one fit 12g by memory" '^ok   budget: 8 stack\(s\) capped at 9600 MiB plus 1200m fits 12g'

preflight fail --max-stacks 8
expect "preflight: a ninth stack refused by --max-stacks" '^FAIL budget: 8 stack\(s\) already; one more exceeds --max-stacks 8'
preflight fail --max-stacks 8 --adding 0
expect "preflight: --adding 0 checks the host only" '^ok   budget: 8 stack'

preflight fail --skip-firewall
expect "preflight: --skip-firewall still checks published ports" '^ok   firewall: skipped'
expect "preflight: --skip-firewall still checks published ports" '^FAIL published'

preflight pass --adding 0 --budget 2g
expect "preflight: --budget and --adding apply" '^FAIL budget: 2 stack\(s\) capped at 2400 MiB plus 0 exceeds 2g'

route=$("$root/kit/route.sh" --name demo --host api.example.com --publishable-key sb_publishable_abc_DEF-1)
if command -v yq >/dev/null; then
  rule=$(yq '.http.routers."lullabase-demo-wake".rule' <<<"$route")
  # shellcheck disable=SC2016 # the backticks are Traefik's, not the shell's
  [ "$rule" = 'Host(`api.example.com`) && (Header(`apikey`, `sb_publishable_abc_DEF-1`) || Query(`apikey`, `sb_publishable_abc_DEF-1`))' ] \
    && pass "route: the wake rule gates on the key" || fail "route: wake rule is '$rule'"
  [ "$(yq '.http.routers."lullabase-demo".middlewares // "none"' <<<"$route")" = none ] \
    && pass "route: the keyless router has no Sablier middleware" || fail "route: keyless router wakes"
  [ "$(yq '.http.services."lullabase-demo".loadBalancer.servers[0].url' <<<"$route")" = http://demo:8000 ] \
    && pass "route: service points at the stack's alias" || fail "route: service url"
else
  fail "route: yq is needed to parse the output"
fi
for bad in "--name Demo" "--host bad_host" "--publishable-key sb_secret_x" "--publishable-key sb_publishable_\`x\`" "--keep-alive 30"; do
  args="--name demo --host api.example.com --publishable-key sb_publishable_ok $bad"
  # shellcheck disable=SC2086 # split into options on purpose
  if "$root/kit/route.sh" $args >/dev/null 2>&1; then fail "route: accepted $bad"; else pass "route: refused $bad"; fi
done

finish
