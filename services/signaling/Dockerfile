# syntax=docker/dockerfile:1
#
# Frek Remote signaling service (Axum: /ws signaling, /relay blind relay,
# HTTP liveness, UDP STUN responder).
#
# Build from the repository root so the cargo workspace is in the context:
#   docker build -f services/signaling/Dockerfile -t frek-signaling:0.2.0 .
# Deployment material (compose, TLS edge, smoke test, runbook):
#   docs/signaling-deploy.md

# --- build -------------------------------------------------------------------
# Pinned by major only: `docker build` resolves this to the current 1.x on
# bookworm. Pin the digest (`rust@sha256:…`) if you need a frozen toolchain.
FROM rust:1-bookworm AS builder

WORKDIR /src

# The whole workspace, not just this crate: `Cargo.toml` lists the other
# members, and Cargo needs their manifests to resolve the graph. The rest of
# the tree is filtered by the repository's .dockerignore.
COPY Cargo.toml Cargo.lock ./
COPY crates ./crates
COPY services ./services

ENV CARGO_NET_RETRY=5 \
    CARGO_TERM_COLOR=never

# `--locked` fails the build instead of silently resolving new versions.
RUN cargo build --release --locked -p remoti-signaling

# --- runtime -----------------------------------------------------------------
FROM debian:bookworm-slim AS runtime

# No runtime TLS roots are needed: the service never dials out. Keep the image
# to glibc + CA roots so `curl`-style debugging from inside still works.
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && groupadd --system --gid 10001 frek \
 && useradd --system --uid 10001 --gid 10001 --home-dir /nonexistent --no-create-home \
      --shell /usr/sbin/nologin frek

COPY --from=builder /src/target/release/remoti-signaling /usr/local/bin/remoti-signaling

# Configuration is environment-only; nothing is baked into the image.
#   REMOTI_LISTEN        HTTP + WebSocket listener          (default 0.0.0.0:8080)
#   REMOTI_STUN_LISTEN   UDP STUN responder                 (default 0.0.0.0:3478)
#   REMOTI_RELAY_URL     public wss:// URL handed to agents (must be the edge URL)
#   REMOTI_PUBLIC_STUN   STUN servers advertised, comma separated
#   REMOTI_LOG           tracing filter (default info,tower_http=info)
#   REMOTI_JSON_LOGS     emit one JSON object per line
ENV REMOTI_LISTEN=0.0.0.0:8080 \
    REMOTI_STUN_LISTEN=0.0.0.0:3478 \
    REMOTI_LOG=info,tower_http=info

USER 10001:10001

EXPOSE 8080/tcp 3478/udp

# Answers only when the service routes HTTP *and* completes a WebSocket
# upgrade; a bound-but-hung process stays unhealthy. `start-period` covers the
# first bind, `retries` absorbs a slow boot.
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
    CMD ["/usr/local/bin/remoti-signaling", "--healthcheck", "http://127.0.0.1:8080"]

ENTRYPOINT ["/usr/local/bin/remoti-signaling"]
