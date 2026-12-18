#!/bin/sh
# =============================================================================
# Setup for the combined 9Router + Paca app on Altare's Node.js runtime.
# Altare does NOT run the Dockerfile; it runs install/build/start commands.
# This script does everything the Dockerfile used to do, in plain shell:
#
#   bash setup.sh          full setup (install + build), idempotent
#   bash setup.sh install  clone 9Router, npm install, fetch Paca + Bun
#   bash setup.sh build    next build for 9Router (skipped if already built)
#
# Resulting layout inside this repo directory:
#   ninerouter/   decolua/9router source + node_modules + .next build
#   vendor/       Paca binaries/assets + caddy + bun (see fetch-paca.py)
#   data/         runtime data (9Router DATA_DIR, Paca plugin dirs)
# =============================================================================
set -eu
cd "$(dirname "$0")"
APP_DIR="$(pwd)"
PACA_VERSION="${PACA_VERSION:-0.23.0}"
BUN_VERSION="${BUN_VERSION:-bun-v1.3.4}"
NINEROUTER_REF="${NINEROUTER_REF:-master}"
log() { echo "[setup] $*"; }

fetch_paca() {
    if command -v python3 >/dev/null 2>&1; then
        python3 fetch-paca.py "$APP_DIR/vendor" "$PACA_VERSION"
    else
        log "FATAL: python3 not found (needed to fetch Paca image layers)"
        exit 1
    fi
}

fetch_bun() {
    if [ -x "$APP_DIR/vendor/bin/bun" ]; then
        log "bun already present, skipping"
        return
    fi
    arch="$(uname -m)"
    case "$arch" in
        x86_64|amd64) bun_arch="x64" ;;
        aarch64|arm64) bun_arch="aarch64" ;;
        *) log "FATAL: unsupported arch $arch"; exit 1 ;;
    esac
    # musl (Alpine) vs glibc (Debian/Ubuntu) build of Bun
    if ldd --version 2>&1 | grep -qi musl || [ -f /etc/alpine-release ]; then
        bun_target="bun-linux-${bun_arch}-musl"
    else
        bun_target="bun-linux-${bun_arch}"
    fi
    url="https://github.com/oven-sh/bun/releases/download/${BUN_VERSION}/${bun_target}.zip"
    log "downloading bun ($bun_target $BUN_VERSION)"
    mkdir -p "$APP_DIR/vendor/bin" "$APP_DIR/.tmp"
    curl -fsSL --retry 3 -o "$APP_DIR/.tmp/bun.zip" "$url"
    python3 - "$APP_DIR/.tmp/bun.zip" "$APP_DIR/.tmp" <<'PY'
import sys, zipfile
zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])
PY
    mv "$APP_DIR/.tmp/${bun_target}/bun" "$APP_DIR/vendor/bin/bun"
    chmod +x "$APP_DIR/vendor/bin/bun"
    rm -rf "$APP_DIR/.tmp"
    log "bun: $("$APP_DIR/vendor/bin/bun" --version)"
}

install_ninerouter() {
    if [ ! -d "$APP_DIR/ninerouter/.git" ]; then
        log "cloning decolua/9router ($NINEROUTER_REF)"
        git clone --depth 1 --branch "$NINEROUTER_REF" \
            https://github.com/decolua/9router.git "$APP_DIR/ninerouter"
    else
        log "9router source already present, skipping clone"
    fi
    if [ ! -d "$APP_DIR/ninerouter/node_modules" ]; then
        log "npm install 9router (include=dev, needed for build)"
        cd "$APP_DIR/ninerouter"
        npm install --include=dev --fetch-retries=5 --fetch-timeout=300000
        # Lazy runtime deps Next standalone tracing omits (upstream #5245)
        npm install --no-save --fetch-retries=5 --fetch-timeout=300000 \
            wreq-js playwright-core
        cd "$APP_DIR"
    else
        log "9router node_modules already present, skipping npm install"
    fi
}

build_ninerouter() {
    if [ -f "$APP_DIR/ninerouter/.next/BUILD_ID" ]; then
        log "9router already built, skipping next build"
        return
    fi
    log "building 9router (next build --turbopack)"
    cd "$APP_DIR/ninerouter"
    NEXT_TELEMETRY_DISABLED=1 npx next build --turbopack
    cd "$APP_DIR"
}

case "${1:-all}" in
    install)
        fetch_paca
        fetch_bun
        install_ninerouter
        ;;
    build)
        build_ninerouter
        ;;
    all)
        fetch_paca
        fetch_bun
        install_ninerouter
        build_ninerouter
        ;;
    *)
        echo "usage: bash setup.sh [install|build|all]" >&2
        exit 1
        ;;
esac
mkdir -p "$APP_DIR/data/9router" "$APP_DIR/data/plugins" \
         "$APP_DIR/data/plugins-frontend" "$APP_DIR/data/plugins-mcp" \
         "$APP_DIR/data/plugins-skills"
log "setup done"
