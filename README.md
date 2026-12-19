# lullabase

<!-- dodi-badges:start -->
[![standards v1](https://img.shields.io/badge/standards-v1-0969da)](https://github.com/dodi-smart/.github#the-badge-that-brought-you-here) [![CRA gap](https://img.shields.io/badge/CRA-gap-cf222e)](https://github.com/dodi-smart/.github#the-badge-that-brought-you-here) [![autonomy L0](https://img.shields.io/badge/autonomy-L0-6e7781)](https://github.com/dodi-smart/.github#the-badge-that-brought-you-here)
<!-- dodi-badges:end -->

A Supabase backend in one container that sleeps until an app calls it.

lullabase runs a whole Supabase stack (Postgres, REST, Auth, Realtime, Storage, Functions) with the Supabase CLI's
stack mode and its native runtime, inside one container. With the server kit, [Sablier](https://sablierapp.dev)
starts that container when a request carrying the project's publishable key arrives through Traefik, and stops it
again after 30 minutes without traffic. A stack nobody uses costs disk, not memory.

It is meant for staging and review environments: real keys, real migrations, a stable URL, and nothing running
while nobody tests.

- **Image:** `ghcr.io/dodi-smart/lullabase:<supabase-cli-version>`, linux/amd64 and linux/arm64.
- **Kit:** `kit/`: Sablier behind a read-only Docker socket proxy, the Traefik plugin entry, a route generator with
  the key gate, a waiting page, and a preflight check for the host.

## How it behaves

| Request                                                            | Stack asleep                     | Stack awake  |
| ------------------------------------------------------------------ | -------------------------------- | ------------ |
| carries the publishable key (`apikey` header, or query parameter)  | wakes it; held until ready (60 s) | served       |
| browser navigation with the key                                    | waiting page, then the stack     | served       |
| no key, or another key (bots, scanners, public storage URLs)       | 502, wakes nothing               | served       |

- Every Supabase client sends `apikey`, and realtime websockets carry it in the query, so an app wakes its stack
  by using it. The publishable key is public by design, so this lets anyone with the app wake it, and nobody
  without it.
- A session lasts 30 minutes after the last keyed request (the kit's `LULLABASE_SESSION`), and an open websocket
  renews it every 5 minutes.
- A container started outside Sablier (a deploy, a manual start) gets the same session, then stops when idle.
- Measured on Apple silicon (OrbStack): about 6 s from a stopped container to the first answer through Traefik,
  about 11 s for a brand-new stack; about 900 MB with every core service awake. Services start on their first
  request, so a stack that only serves REST stays well below that.

## A product's stack

In the product's repository, next to its `supabase/` folder:

```dockerfile
FROM ghcr.io/dodi-smart/lullabase:3.7.0
COPY --chown=supabase:supabase supabase/ /app/supabase/
RUN lullabase prepare
```

`lullabase prepare` downloads, at build time, the service archives the project's config pins, so a start downloads
nothing. Then copy [`examples/compose.yaml`](examples/compose.yaml) beside it and set its variables.

### Environment

| Variable                        | Required | What it is                                                                                     |
| ------------------------------- | -------- | ---------------------------------------------------------------------------------------------- |
| `SUPABASE_AUTH_JWT_SECRET`      | yes      | The project's JWT secret, 32+ characters. Signs the legacy anon and service_role keys.         |
| `SUPABASE_AUTH_PUBLISHABLE_KEY` | yes      | `sb_publishable_…`. Apps send it; the route lets only it wake the stack.                         |
| `SUPABASE_AUTH_SECRET_KEY`      | yes      | `sb_secret_…`. Server-side only.                                                                |
| `SUPABASE_API_EXTERNAL_URL`     | yes      | The stack's public URL, e.g. `https://api.staging.example.com`.                               |
| `LULLABASE_SIGNING_KEYS`        | no       | A JWK, or an array of them, from `supabase gen signing-key`. Auth then signs with it (ES256/RS256). |
| `LULLABASE_EXCLUDE`             | no       | Capabilities to leave off. Default `studio,analytics`; `""` keeps them all.                       |
| `SUPABASE_*`                    | no       | Any other CLI config override, e.g. `SUPABASE_AUTH_SITE_URL`, `SUPABASE_DB_SEED_ENABLED=false`.   |

The image refuses to start with a missing key or with the CLI's public demo keys, and never prints a key. Generate
real ones, keep them in a secret store, and set them on the host from there.

### Data, migrations and seed

- The stack's data lives in the volume at `/home/supabase/.supabase/stacks`; the service archives stay in the image.
- A new stack applies every migration and, when `[db.seed]` is enabled in the project config, the seed. Every later
  start applies the migrations added since. A redeploy (a new product image) therefore migrates the same data.
- After a hard kill (out of memory, a host crash) the next start recovers on its own.
- Treat the data as disposable: it is not backed up. Rebuild from migrations and seed.

## Pulling and rolling the image

- **Pin the CLI version tag** (`3.7.0`), never `latest`: the tag decides the Supabase services your stack runs.
  `<cli-version>-<commit>` tags exist for rolling back to one exact build.
- **The image is public**: hosts pull it with no registry login.
- **To roll a new CLI version** to a product, change its Dockerfile's `FROM` tag (Renovate can) and redeploy. The
  new container starts the same stack from the same volume and applies any pending migration. Read the CLI's
  release notes first; a new Postgres major version needs a fresh volume.
- **To roll the kit**, update the Sablier image tag in `kit/compose.yaml` or the plugin version in
  `kit/traefik-static.yml`, redeploy the kit, and restart the proxy for a plugin change.

## Server kit

Once per host. The commands assume Coolify; any Traefik 3.8+ with a file provider works the same way.

1. **Check the host:** `kit/preflight.sh --budget 12g --max-stacks 8 --adding 0` (`--help` lists its checks;
   `--skip-firewall` when the firewall lives outside the host).
2. **Register the plugin:** add [`kit/traefik-static.yml`](kit/traefik-static.yml) to Traefik's static
   configuration and restart the proxy in a quiet window.
3. **Run Sablier:** deploy [`kit/compose.yaml`](kit/compose.yaml) with `LULLABASE_NETWORK` set to the proxy's
   network (`coolify` on Coolify), and `LULLABASE_SESSION` to change the 30-minute session. It needs no domain and
   gets no public route.
4. **Per stack:** run `kit/preflight.sh` with `--adding` set to its memory cap, deploy the product's compose app with
   no domain of its own, and write its route where Traefik reads dynamic files:

   ```sh
   kit/route.sh --name <name> --host api.staging.example.com --publishable-key sb_publishable_… \
     > /data/coolify/proxy/dynamic/lullabase-<name>.yml
   ```

   `<name>` is the stack's `LULLABASE_NAME`. `kit/route.sh --help` lists the entry point, certificate resolver and
   keep-alive options.

**From a control plane:** a request with the publishable key keeps a stack awake for another session; stopping the
container (`docker stop`, or the platform's stop) puts it to sleep at once, and the next keyed request wakes it.

## Security notes

- The stack's gateway treats a request with no key, or with an unknown key, as `anon`. Hosted Supabase answers 401
  instead. Row-level security still applies, and `anon` is what the public publishable key gives anyway; but never
  publish port 8000 or route to a stack without the kit's route.
- The demo secret key and demo JWTs get no privilege on a stack with real keys; the image test proves it.
- Sablier acts only on containers labelled `sablier.enable=true`.

## Development

```sh
test/test-scripts.sh   # the kit's scripts against fixtures (needs yq)
test/test-image.sh     # builds the image and a fixture product; keys, seed, redeploy, stop
test/test-kit.sh       # Traefik + Sablier + a stack, with a 30-second session (about 4 minutes)
```

Set `BASE_IMAGE=<ref>` to test an image that already exists. Pull requests target `develop`; a merge of `develop`
into `main` publishes the image.

## Git hooks

Lint runs as git hooks through [hk](https://hk.jdx.dev), configured in `hk.pkl`. Running `mise install` turns them on for your clone: the `postinstall` hook in `mise.toml` runs `hk install --mise`. CI skips it.

- Run the checks by hand with `hk check --all`, or fix what can be fixed with `hk fix --all`.
- Skip the hooks for one commit with `HK=0 git commit ...`.
- The hook config is shared by every worktree of the clone. On a branch without `hk.pkl` the hooks do nothing, as long as hk is available globally: `mise use -g aqua:jdx/hk@2.8.0`. Alternatively, install once per machine with `hk install --global --mise` (Git 2.54 or later), which skips repos without hk config.
