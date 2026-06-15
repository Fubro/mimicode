#!/usr/bin/env bash
# Docker entrypoint - starts both MiMoCode serve and the proxy
set -e

MIMO_PORT="${MIMO_PORT:-18080}"
PROXY_PORT="${PROXY_PORT:-9100}"

# Start MiMoCode serve in background
mimo serve --port "$MIMO_PORT" --hostname 0.0.0.0 &
MIMO_PID=$!

# Wait for MiMoCode to be ready
echo "Waiting for MiMoCode serve..."
for i in $(seq 1 30); do
    if curl -sf "http://127.0.0.1:${MIMO_PORT}/" >/dev/null 2>&1; then
        echo "MiMoCode serve is ready!"
        break
    fi
    sleep 1
done

# Generate API Key if not set
if [[ -z "${PROXY_KEY:-}" ]]; then
    export PROXY_KEY="sk-mimo-$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
fi

# Save key to file
echo "$PROXY_KEY" > /tmp/mimo-proxy-key.txt

# Print connection info
echo ""
echo "============================================================"
echo "  CONNECTION INFO - SAVE THIS!"
echo "============================================================"
echo "  Proxy URL : http://127.0.0.1:${PROXY_PORT}/v1"
echo "  API Key   : ${PROXY_KEY}"
echo "  Model     : mimo-auto"
echo ""
echo "  View Key  : docker exec mimo-proxy cat /tmp/mimo-proxy-key.txt"
echo "============================================================"
echo ""

# Start proxy (foreground)
exec node /app/server.mjs
