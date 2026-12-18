# syntax=docker/dockerfile:1.7
# =============================================================================
# Combined single-container image: 9Router + Paca behind one Caddy gateway.
# Target: Altare Always Free (1 app slot, 1 HTTP port, 4 GiB RAM).
#
# Routing is a namespace split at the root (see Caddyfile + README):
#   Paca    -> /, /api/v1/* (except 9Router's LLM subpaths), /ws/*,
#              /storage/*, /plugins*/*, /oauth/*, /mcp, /agent-bridge/ws
#   9Router -> /dashboard*, /login, /landing*, /callback*, /_next/*,
#              /v1*, /v1beta*, /codex*, /responses, /api/* (rest)
#
# External state (must be provisioned in Altare, NOT in this image):
#   PostgreSQL 17, Valkey, S3-compatible object storage (U3).
# Agent sandbox execution needs a Docker socket and will NOT work here.
# =============================================================================

ARG PACA_VERSION=0.23.0
ARG NINEROUTER_REF=master
ARG NODE_IMAGE=node:22-alpine

# ---- Upstream Paca images (binaries/assets copied out below) ----------------
FROM pacaai/paca-api:${PACA_VERSION} AS paca-api
FROM pacaai/paca-web:${PACA_VERSION} AS paca-web
FROM pacaai/paca-realtime:${PACA_VERSION} AS paca-realtime
FROM pacaai/paca-agent-runner:${PACA_VERSION} AS paca-agent
FROM pacaai/paca-mcp:${PACA_VERSION} AS paca-mcp
FROM caddy:2-alpine AS caddy-bin
FROM oven/bun:1-alpine AS bun-bin

# ---- Build 9Router from source (mirrors decolua/9router's own Dockerfile) ---
FROM ${NODE_IMAGE} AS ninerouter-builder
ARG NINEROUTER_REF
RUN apk add --no-cache git python3 make g++ linux-headers
WORKDIR /build
RUN git clone --depth 1 --branch "${NINEROUTER_REF}" \
      https://github.com/decolua/9router.git .
# Known-good on Altare: devDependencies must be installed for the build.
RUN --mount=type=cache,target=/root/.npm \
    npm install --include=dev --fetch-retries=5 --fetch-timeout=300000
ENV NEXT_TELEMETRY_DISABLED=1
RUN npx next build --turbopack
# Lazy runtime deps Next standalone tracing omits (upstream issue #5245).
RUN --mount=type=cache,target=/root/.npm \
    mkdir -p /opt/lazy-runtime && cd /opt/lazy-runtime && \
    npm init -y >/dev/null && \
    npm install --no-save --fetch-retries=5 --fetch-timeout=300000 \
      wreq-js playwright-core

# ---- Final image -------------------------------------------------------------
FROM ${NODE_IMAGE} AS runner
RUN apk add --no-cache ca-certificates su-exec ffmpeg tzdata && \
    addgroup -S app && adduser -S app -G app

# Gateway + realtime runtime
COPY --from=caddy-bin /usr/bin/caddy /usr/local/bin/caddy
COPY --from=bun-bin /usr/local/bin/bun /usr/local/bin/bun

# Paca components
COPY --from=paca-api /app/api /opt/paca/api
COPY --from=paca-web /srv /srv-paca
COPY --from=paca-realtime /app /opt/paca/realtime
COPY --from=paca-agent /app/agent-runner /opt/paca/agent-runner
COPY --from=paca-agent /app/data /opt/paca/data
COPY --from=paca-mcp /app /opt/paca/mcp

# 9Router (Next standalone layout, same copies as upstream runner stage)
WORKDIR /opt/9router
COPY --from=ninerouter-builder /build/public ./public
COPY --from=ninerouter-builder /build/.next/static ./.next/static
COPY --from=ninerouter-builder /build/.next/standalone ./
COPY --from=ninerouter-builder /build/custom-server.js ./custom-server.js
COPY --from=ninerouter-builder /build/open-sse ./open-sse
COPY --from=ninerouter-builder /build/src/mitm ./src/mitm
COPY --from=ninerouter-builder /build/node_modules/node-forge ./node_modules/node-forge
COPY --from=ninerouter-builder /build/node_modules/next ./node_modules/next
COPY --from=ninerouter-builder /build/node_modules/sql.js ./node_modules/sql.js
COPY --from=ninerouter-builder /build/node_modules/node-machine-id ./node_modules/node-machine-id
COPY --from=ninerouter-builder /opt/lazy-runtime/node_modules/. ./node_modules/

# Gateway config + process supervisor script
COPY Caddyfile /etc/caddy/Caddyfile
COPY start.sh /usr/local/bin/start.sh

RUN chmod +x /usr/local/bin/start.sh /opt/paca/api /opt/paca/agent-runner && \
    mkdir -p /data/9router /data/plugins /data/plugins-frontend \
             /data/plugins-mcp /data/plugins-skills /tmp/caddy && \
    chown -R app:app /data /srv-paca /opt/paca /tmp/caddy

ENV NODE_ENV=production \
    NEXT_TELEMETRY_DISABLED=1 \
    DATA_DIR=/data/9router \
    HOME=/data

# Altare injects the public port (26057 for the existing app); Caddy binds it.
EXPOSE 26057
CMD ["/usr/local/bin/start.sh"]
