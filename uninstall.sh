#!/usr/bin/env bash
# MiMo Local Proxy - Uninstall
set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()  { echo -e "${GREEN}[OK]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }

echo ""
echo "============================================================"
echo "  MiMo Local Proxy - Uninstall"
echo "============================================================"
echo ""

# 1. Stop processes
echo "[1/4] Stopping processes..."
pkill -f "mimo serve" 2>/dev/null && info "Stopped mimo serve" || info "mimo serve not running"
pkill -f "server.mjs" 2>/dev/null && info "Stopped proxy" || info "proxy not running"

# 2. Remove systemd service
echo ""
echo "[2/4] Removing systemd service..."
if [[ -f /etc/systemd/system/mimo-proxy.service ]]; then
    sudo systemctl stop mimo-proxy 2>/dev/null || true
    sudo systemctl disable mimo-proxy 2>/dev/null || true
    sudo rm -f /etc/systemd/system/mimo-proxy.service
    sudo systemctl daemon-reload
    info "Removed systemd service"
else
    info "No systemd service found"
fi

# 3. Uninstall MiMoCode
echo ""
echo "[3/4] MiMoCode CLI..."
if command -v mimo &>/dev/null; then
    read -p "Uninstall MiMoCode CLI? (y/N) " -n 1 -r
    echo ""
    if [[ $REPLY =~ ^[Yy]$ ]]; then
        npm uninstall -g @mimo-ai/cli 2>/dev/null || true
        info "Uninstalled MiMoCode CLI"
    else
        warn "Skipped"
    fi
else
    info "MiMoCode CLI not installed"
fi

# 4. Clean data
echo ""
echo "[4/4] Cleaning data..."
for DIR in "$HOME/.local/share/mimocode" "$HOME/.mimocode"; do
    if [[ -d "$DIR" ]]; then
        read -p "Delete $DIR? (y/N) " -n 1 -r
        echo ""
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            rm -rf "$DIR"
            info "Deleted $DIR"
        else
            warn "Skipped"
        fi
    fi
done

# Docker cleanup
if command -v docker &>/dev/null; then
    if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -q "mimo"; then
        read -p "Clean Docker containers/images? (y/N) " -n 1 -r
        echo ""
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            docker stop mimo-proxy 2>/dev/null || true
            docker rm mimo-proxy 2>/dev/null || true
            info "Cleaned Docker resources"
        fi
    fi
fi

echo ""
echo "============================================================"
echo "  Uninstall complete!"
echo "============================================================"
echo ""
