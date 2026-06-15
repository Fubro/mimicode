#!/usr/bin/env bash
# MiMo Local Proxy - Universal Launcher for Linux/macOS
set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

MIMO_PORT="${MIMO_PORT:-18080}"
MIMO_HOST="${MIMO_HOST:-127.0.0.1}"
PROXY_PORT="${PROXY_PORT:-9100}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MIMO_PID=""
PROXY_PID=""

info()  { echo -e "${GREEN}[OK]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
error() { echo -e "${RED}[X]${NC} $*"; }

cleanup() {
    echo ""
    warn "Shutting down..."
    [[ -n "$PROXY_PID" ]] && kill "$PROXY_PID" 2>/dev/null || true
    [[ -n "$MIMO_PID" ]] && kill "$MIMO_PID" 2>/dev/null || true
    exit 0
}
trap cleanup SIGINT SIGTERM EXIT

echo ""
echo -e "${CYAN}============================================================${NC}"
echo -e "${CYAN}  MiMo Local Proxy - Launcher${NC}"
echo -e "${CYAN}============================================================${NC}"
echo ""

# Check Node.js
if ! command -v node &>/dev/null; then
    error "Node.js not found. Install from https://nodejs.org"
    exit 1
fi
NODE_VER=$(node -v | sed 's/v//' | cut -d. -f1)
if [[ "$NODE_VER" -lt 18 ]]; then
    error "Node.js >= 18 required, found $(node -v)"
    exit 1
fi
info "Node.js $(node -v)"

# Check/Install MiMoCode
if ! command -v mimo &>/dev/null; then
    warn "MiMoCode not found. Installing..."
    npm install -g @mimo-ai/cli
fi
info "MiMoCode: $(command -v mimo)"

# Generate API Key
export PROXY_KEY="${PROXY_KEY:-sk-mimo-$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')}"
echo "$PROXY_KEY" > /tmp/mimo-proxy-key.txt

# Start MiMoCode serve
echo ""
echo "[1/3] Starting MiMoCode serve on ${MIMO_HOST}:${MIMO_PORT}..."
mimo serve --port "$MIMO_PORT" --hostname "$MIMO_HOST" &
MIMO_PID=$!

# Wait for ready
echo "[1/3] Waiting for MiMoCode serve..."
for i in $(seq 1 30); do
    if curl -sf "http://${MIMO_HOST}:${MIMO_PORT}/" >/dev/null 2>&1; then
        info "MiMoCode serve is ready"
        break
    fi
    if ! kill -0 "$MIMO_PID" 2>/dev/null; then
        error "MiMoCode serve died unexpectedly"
        exit 1
    fi
    sleep 1
done

# Start proxy
echo "[2/3] Starting proxy on port ${PROXY_PORT}..."
node "$SCRIPT_DIR/server.mjs" &
PROXY_PID=$!
sleep 2

echo ""
echo -e "${CYAN}============================================================${NC}"
echo -e "${CYAN}  CONNECTION INFO - SAVE THIS!${NC}"
echo -e "${CYAN}============================================================${NC}"
echo -e "  Proxy URL : http://127.0.0.1:${PROXY_PORT}/v1"
echo -e "  API Key   : ${PROXY_KEY}"
echo -e "  Model     : mimo-auto"
echo ""
echo -e "  View Key  : cat /tmp/mimo-proxy-key.txt"
echo -e "  Press Ctrl+C to stop"
echo -e "${CYAN}============================================================${NC}"
echo ""

wait -n "$MIMO_PID" "$PROXY_PID" 2>/dev/null || true
