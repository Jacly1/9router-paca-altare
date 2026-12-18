#!/bin/sh
# =============================================================================
# Supervisor for the combined 9Router + Paca app (Altare Node runtime, one port).
# Paths are relative to this repo; vendor/ and ninerouter/ come from setup.sh.
# Starts every process on localhost; Caddy (foreground) owns the public port.
# Env is namespaced per process because both apps use names like JWT_SECRET
# and PORT: 9Router reads the plain names, Paca reads PACA_* names which are
# mapped to the names each Paca binary expects, only for that process.
# =============================================================================
set -u
APP_DIR="$(cd "$(dirname "$0")" && pwd)"
VENDOR="$APP_DIR/vendor"
DATA_DIR="${DATA_DIR:-$APP_DIR/data}"
export PACA_WEB_ROOT="$VENDOR/paca/web"
export PLUGINS_FRONTEND_ROOT="$DATA_DIR/plugins-frontend"
export PLUGINS_MCP_ROOT="$DATA_DIR/plugins-mcp"
export PLUGINS_SKILLS_ROOT="$DATA_DIR/plugins-skills"

log() { echo "[start] $*"; }

# ---- Required configuration (fail fast with a clear message) ----------------
missing=""
for v in DATABASE_URL REDIS_URL PACA_JWT_SECRET PACA_ADMIN_PASSWORD \
         PACA_ENCRYPTION_KEY PACA_INTERNAL_KEY PUBLIC_URL; do
    eval "val=\${$v:-}"
    [ -n "$val" ] || missing="$missing $v"
done
if [ -n "$missing" ]; then
    log "FATAL: missing required env:$missing"
    log "See README.md in this repo for the full env list."
    exit 1
fi

mkdir -p "$DATA_DIR/9router" "$DATA_DIR/plugins" "$DATA_DIR/plugins-frontend" \
         "$DATA_DIR/plugins-mcp" "$DATA_DIR/plugins-skills" /tmp/caddy

pids=""
start_bg() {
    name="$1"; shift
    log "starting $name"
    "$@" &
    pids="$pids $!"
}

# ---- Paca API (Go) -----------------------------------------------------------
# PLUGINS_STORE=s3 is recommended on Altare (app disk may not persist);
# local dirs under data/ are the fallback.
start_bg "paca-api" env \
    ENV=production \
    PORT=8080 \
    DATABASE_URL="$DATABASE_URL" \
    REDIS_URL="$REDIS_URL" \
    JWT_SECRET="$PACA_JWT_SECRET" \
    COOKIE_SECURE="${PACA_COOKIE_SECURE:-true}" \
    TRUSTED_PROXY_HOPS=1 \
    ADMIN_USERNAME="${PACA_ADMIN_USERNAME:-admin}" \
    ADMIN_PASSWORD="$PACA_ADMIN_PASSWORD" \
    ENCRYPTION_KEY="$PACA_ENCRYPTION_KEY" \
    PUBLIC_URL="$PUBLIC_URL" \
    STORAGE_PROVIDER="${STORAGE_PROVIDER:-s3}" \
    STORAGE_ENDPOINT="${STORAGE_ENDPOINT:-}" \
    STORAGE_PUBLIC_URL="${STORAGE_PUBLIC_URL:-}" \
    STORAGE_REGION="${STORAGE_REGION:-us-east-1}" \
    STORAGE_BUCKET="${STORAGE_BUCKET:-}" \
    STORAGE_ACCESS_KEY_ID="${STORAGE_ACCESS_KEY_ID:-}" \
    STORAGE_SECRET_ACCESS_KEY="${STORAGE_SECRET_ACCESS_KEY:-}" \
    STORAGE_USE_SSL="${STORAGE_USE_SSL:-true}" \
    PLUGINS_STORE="${PLUGINS_STORE:-s3}" \
    PLUGINS_WASM_DIR="$DATA_DIR/plugins" \
    PLUGINS_FRONTEND_DIR="$DATA_DIR/plugins-frontend" \
    PLUGINS_MCP_DIR="$DATA_DIR/plugins-mcp" \
    PLUGINS_SKILLS_DIR="$DATA_DIR/plugins-skills" \
    AI_AGENT_URL=http://127.0.0.1:8081 \
    AI_AGENT_INTERNAL_KEY="$PACA_INTERNAL_KEY" \
    "$VENDOR/paca/api"

# ---- Paca realtime (Bun + Socket.IO) ----------------------------------------
start_bg "paca-realtime" env \
    PORT=3001 \
    NODE_ENV=production \
    API_URL=http://127.0.0.1:8080 \
    REDIS_URL="$REDIS_URL" \
    CORS_ORIGINS="$PUBLIC_URL" \
    sh -c 'cd "$1" && exec "$2" run src/index.ts' sh "$VENDOR/paca/realtime" "$VENDOR/bin/bun"

# ---- Paca agent-runner (Go; sandbox execution needs Docker -> unavailable) --
# Kept running so task/agent bookkeeping and the local ACP bridge work;
# spawning sandbox containers will fail without /var/run/docker.sock.
start_bg "paca-agent-runner" env \
    HTTP_ADDR=:8081 \
    VALKEY_URL="$REDIS_URL" \
    DATABASE_URL="$DATABASE_URL" \
    INTERNAL_API_KEY="$PACA_INTERNAL_KEY" \
    PACA_API_URL=http://127.0.0.1:8080 \
    PACA_GATEWAY_URL="http://127.0.0.1:${PORT:-26057}" \
    ENCRYPTION_KEY="$PACA_ENCRYPTION_KEY" \
    WORKER_CONCURRENCY="${PACA_WORKER_CONCURRENCY:-2}" \
    DOCKER_SOCKET=/nonexistent/docker.sock \
    AGENT_SERVER_IMAGE=ghcr.io/paca-ai/paca-agent-server-goose:latest \
    AGENT_RUNNER_ALLOWED_AGENT_IDS='*' \
    sh -c 'cd "$1" && exec ./agent-runner' sh "$VENDOR/paca"

# ---- Paca remote MCP (Node) ---------------------------------------------------
start_bg "paca-mcp" env \
    PORT=3100 \
    NODE_ENV=production \
    PACA_API_URL=http://127.0.0.1:8080 \
    PACA_MCP_PUBLIC_URL="$PUBLIC_URL" \
    PACA_MCP_RESOURCE_METADATA_URL="$PUBLIC_URL/.well-known/oauth-protected-resource/mcp" \
    sh -c 'cd "$1" && exec node build/index.js serve-http' sh "$VENDOR/paca/mcp"

# ---- 9Router (Next.js, built in ninerouter/) ---------------------------------
# Plain env names (JWT_SECRET, API_KEY_SECRET, INITIAL_PASSWORD, ...) are
# inherited as-is from the Altare app config. Only PORT/HOSTNAME/DATA_DIR are
# pinned to internal values; the public port belongs to Caddy.
start_bg "9router" env \
    PORT=20128 \
    HOSTNAME=127.0.0.1 \
    DATA_DIR="$DATA_DIR/9router" \
    NODE_OPTIONS="${NODE_OPTIONS:---max-old-space-size=1024}" \
    sh -c 'cd "$1" && exec node custom-server.js --port 20128' sh "$APP_DIR/ninerouter"

# ---- Gateway (foreground; container lives and dies with Caddy) ---------------
log "starting caddy gateway on :${PORT:-26057}"
trap 'kill $pids 2>/dev/null; exit 0' TERM INT
HOME=/tmp XDG_DATA_HOME=/tmp/caddy XDG_CONFIG_HOME=/tmp/caddy \
    "$VENDOR/bin/caddy" run --config "$APP_DIR/Caddyfile" --adapter caddyfile &
caddy_pid=$!

# If any child dies, take the app down so Altare restarts it cleanly
# instead of serving a half-broken stack.
while :; do
    for pid in $pids $caddy_pid; do
        if ! kill -0 "$pid" 2>/dev/null; then
            log "FATAL: process $pid exited; shutting down for restart"
            kill $pids "$caddy_pid" 2>/dev/null
            exit 1
        fi
    done
    sleep 5
done
