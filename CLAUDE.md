# CLAUDE.md

lullabase: a Docker image that runs the Supabase CLI's stack mode (native runtime) in one container, and a server kit
(Sablier, its Traefik plugin, a route generator, a preflight check) that lets the stack sleep until app traffic wakes
it. See `README.md`.

## Rules that are easy to break

- **This repository is public.** No product, customer, host name, IP address, internal URL or decision id anywhere:
  code, comments, fixtures, commits, pull request bodies. Per-product values live in private repos.
- **Never ship or accept the Supabase CLI's demo keys.** `bin/lullabase` refuses them; keep it that way.
- **The CLI version is the image version.** Change it only through `SUPABASE_CLI_VERSION` in the `Dockerfile`
  (Renovate does).

## Commands

```bash
test/test-scripts.sh   # preflight and route.sh against fixtures (no Docker)
test/test-image.sh     # builds the image and a fixture product, checks keys, wake, redeploy
test/test-kit.sh       # Traefik + plugin + Sablier + a stack, end to end
hk check --all         # the same lint the hooks and CI run
```

## Triage & Labels

Issues follow the dodi-smart standard (`repo-triage-setup`). Each fact lives on one axis:

- **Type** (Bug, Feature, Task, Epic…) is the org Issue Type. Never a `type:` label.
- **Priority, Effort, Risk, Source, Triage state, Agent mode** are org Issue Fields. Never a `priority:` label.
- **Labels** say where in the code (`area:*`, defined with their paths in `.github/areas.yml`) and what blocks it
  (`needs:*`, `deps:*`, `release:*`).
- `develop` is the default branch; every pull request targets it. Merging `develop` into `main` publishes the image.
- Commits are conventional (commitlint, `.commitlintrc.json`).
