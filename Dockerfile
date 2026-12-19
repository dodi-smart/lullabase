# lullabase: a Supabase stack (CLI stack mode, native runtime) in one container.
#
# The image carries the CLI and the native service archives for its default
# project config, so a product image built FROM it (see README) starts without
# downloading anything. The tag is the CLI version.

# renovate: datasource=github-releases depName=supabase/cli
ARG SUPABASE_CLI_VERSION=3.7.0

FROM debian:bookworm-slim
ARG SUPABASE_CLI_VERSION
ARG TARGETARCH

# glibc 2.36 (native runtime needs 2.35+), tini to reap the stack's processes,
# socat to publish the stack's loopback-only gateway, curl for the health check.
RUN apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl jq socat tini \
  && rm -rf /var/lib/apt/lists/*

RUN set -eu; \
  asset="supabase_${SUPABASE_CLI_VERSION}_linux_${TARGETARCH}.tar.gz"; \
  base="https://github.com/supabase/cli/releases/download/v${SUPABASE_CLI_VERSION}"; \
  cd /tmp; \
  curl -fsSLO "$base/$asset"; \
  curl -fsSL "$base/checksums.txt" | grep " ${asset}\$" | sha256sum -c -; \
  tar -xzf "$asset" -C /usr/local/bin supabase; \
  rm "$asset"; \
  supabase --version

# Initdb refuses root, so the stack runs as an ordinary user.
RUN useradd --create-home --uid 1000 --shell /usr/sbin/nologin supabase \
  && mkdir -p /app /home/supabase/.supabase/stacks \
  && chown -R supabase:supabase /app /home/supabase/.supabase

ENV HOME=/home/supabase \
  SUPABASE_EXPERIMENTAL_STACK_ENABLED=1 \
  SUPABASE_TELEMETRY_DISABLED=1 \
  SUPABASE_STACK=lullabase

USER supabase
WORKDIR /app

# Pre-download the native archives for the CLI's default project, so the
# common case needs no download when a product image runs `lullabase prepare`.
RUN supabase init >/dev/null \
  && supabase stack install --runtime native \
  && rm -rf /app/supabase

# After the archives, so an entrypoint change does not rebuild their layer.
COPY --chmod=0755 bin/ /usr/local/bin/

# Only the stack's data is state; the archives stay in the image.
VOLUME ["/home/supabase/.supabase/stacks"]
EXPOSE 8000

HEALTHCHECK --interval=5s --timeout=5s --start-period=120s --start-interval=1s --retries=3 \
  CMD ["lullabase", "health"]

ENTRYPOINT ["tini", "--", "lullabase"]
CMD ["run"]
