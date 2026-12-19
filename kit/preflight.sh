#!/bin/sh
# Checks a host before Sablier or another stack goes on it. Run it on the host,
# as a user that may run docker (and ufw, unless --skip-firewall).
#
#   kit/preflight.sh [--budget 12g] [--max-stacks N] [--adding 1200m]
#                    [--allow-ports 22,80,443] [--proxy-container coolify-proxy] [--skip-firewall]
#
#   --budget           memory all lullabase stacks together may be capped at
#   --max-stacks       how many stacks the host may hold, the one being added included
#   --adding           the cap of the stack about to be added (0: check the host only)
#   --allow-ports      the only ports the host may accept from the internet
#   --proxy-container  the Traefik container (must be 3.8 or later for the plugin)
#   --skip-firewall    the firewall lives outside the host (a cloud firewall);
#                      published container ports are still checked
#
# Checks, each printed as ok or FAIL; exits 1 when any fails:
#   traefik    the proxy runs Traefik 3.8 or later
#   firewall   ufw is active and allows only --allow-ports in
#   published  no container publishes another port on a public address
#              (Docker bypasses ufw, so a published database port is open to the world)
#   budget     every stack has a memory cap, the caps plus --adding fit --budget,
#              and with --adding the count stays within --max-stacks
set -eu

budget=12g max_stacks='' adding=1200m allow=22,80,443 proxy=coolify-proxy firewall=true
fixtures="${LULLABASE_PREFLIGHT_FIXTURES:-}" # tests only: read inputs from files

while [ $# -gt 0 ]; do
  case "$1" in
    --budget) budget=${2-}; shift 2 ;;
    --max-stacks) max_stacks=${2-}; shift 2 ;;
    --adding) adding=${2-}; shift 2 ;;
    --allow-ports) allow=${2-}; shift 2 ;;
    --proxy-container) proxy=${2-}; shift 2 ;;
    --skip-firewall) firewall=false; shift ;;
    -h | --help) sed -n '2,/^set/{/^#/s/^# \{0,1\}//p;}' "$0"; exit 0 ;;
    *) echo "preflight: unknown option: $1" >&2; exit 2 ;;
  esac
done

failed=0
ok() { printf 'ok   %s\n' "$*"; }
bad() { printf 'FAIL %s\n' "$*"; failed=1; }

# Inputs, one function each, so the tests can replace them with fixture files.
src() { # name command...
  name=$1; shift
  if [ -n "$fixtures" ]; then cat "$fixtures/$name" 2>/dev/null || true; else "$@" 2>/dev/null || true; fi
}
traefik_version() { src traefik-version docker exec "$proxy" traefik version; }
ufw_status() { src ufw-status ufw status; }
published_ports() { src published-ports docker ps --format '{{.Names}}	{{.Ports}}'; }
# shellcheck disable=SC2329 # called through src
docker_caps() {
  ids=$(docker ps -aq --filter label=sablier.enable=true)
  # shellcheck disable=SC2086 # one argument per container id
  [ -z "$ids" ] || docker inspect -f '{{.Name}}	{{.HostConfig.Memory}}' $ids | sed 's|^/||'
}
# name<TAB>memory-limit-in-bytes, for every container labelled sablier.enable=true
stack_caps() { src stack-caps docker_caps; }

bytes() { # 1200m, 12g, 512k, 1024 -> bytes
  printf '%s' "$1" | awk '{
    n = $0 + 0; u = tolower(substr($0, length($0)))
    if (u == "k") n *= 1024; else if (u == "m") n *= 1048576; else if (u == "g") n *= 1073741824
    printf "%.0f", n }'
}
mib() { awk -v b="$1" 'BEGIN { printf "%d MiB", b / 1048576 }'; }
allowed() { case ",$allow," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }

# traefik
v=$(traefik_version | sed -n 's/^Version:[[:space:]]*v\{0,1\}\([0-9][0-9.]*\).*/\1/p' | head -n1)
if [ -z "$v" ]; then
  bad "traefik: no version from container $proxy"
elif printf '%s\n' "$v" | awk -F. '{ exit !($1 > 3 || ($1 == 3 && $2 >= 8)) }'; then
  ok "traefik: $v"
else
  bad "traefik: $v; the Sablier plugin needs 3.8 or later"
fi

# firewall
if [ "$firewall" = false ]; then
  ok "firewall: skipped (outside the host); published ports are checked below"
else
  status=$(ufw_status)
  if ! printf '%s\n' "$status" | grep -q '^Status: active'; then
    bad "firewall: ufw is not active (or not readable: run as root, or --skip-firewall)"
  else
    extra=$(printf '%s\n' "$status" | awk '/ALLOW/ && !/ALLOW OUT/ {
        split($1, p, "/"); n = split(p[1], ports, ","); for (i = 1; i <= n; i++) print ports[i] }' | sort -u \
      | while read -r port; do allowed "$port" || printf '%s ' "$port"; done)
    if [ -n "$extra" ]; then bad "firewall: also allows ${extra% }"; else ok "firewall: allows only $allow"; fi
  fi
fi

# published
open=$(published_ports | awk -F'\t' '{
    n = split($2, m, ", ")
    for (i = 1; i <= n; i++)
      if (match(m[i], /^(0\.0\.0\.0|\[::\]|::):[0-9]+(-[0-9]+)?->/)) {
        s = substr(m[i], 1, RLENGTH - 2); sub(/.*:/, "", s); print $1 " " s
      }
  }' | while read -r name port; do allowed "$port" || printf '%s:%s ' "$name" "$port"; done)
if [ -n "$open" ]; then bad "published: public ports outside $allow: ${open% }"; else ok "published: no public port outside $allow"; fi

# budget
add=$(bytes "$adding")
limit=$(bytes "$budget")
# One pass over the caps: how many, the bytes they hold, and the stacks without one.
summary=$(stack_caps | awk -F'\t' 'NF { n++; s += $2; if ($2 == 0) u = u $1 "," }
                                   END { printf "%d %.0f %s", n, s, u }')
read -r count used uncapped <<SUMMARY
$summary
SUMMARY
uncapped=${uncapped%,}
total=$(awk -v a="$used" -v b="$add" 'BEGIN { printf "%.0f", a + b }')
adding_one=$([ "$add" -gt 0 ] && echo 1 || echo 0)
if [ -n "$uncapped" ]; then
  bad "budget: stacks without a memory cap: $uncapped"
elif [ -n "$max_stacks" ] && [ $((count + adding_one)) -gt "$max_stacks" ]; then
  bad "budget: $count stack(s) already; one more exceeds --max-stacks $max_stacks"
elif awk -v t="$total" -v l="$limit" 'BEGIN { exit !(t > l) }'; then
  bad "budget: $count stack(s) capped at $(mib "$used") plus $adding exceeds $budget"
else
  ok "budget: $count stack(s) capped at $(mib "$used") plus $adding fits $budget"
fi

exit "$failed"
