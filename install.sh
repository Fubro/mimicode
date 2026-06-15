#!/usr/bin/env bash
# MiMo Local Proxy - Self-contained Installer
# 用法: bash install.sh
# 或:   curl -fsSL https://your-url/install.sh | bash
set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

info()  { echo -e "${GREEN}[OK]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
error() { echo -e "${RED}[X]${NC} $*"; exit 1; }

INSTALL_DIR="${MIMO_PROXY_DIR:-$HOME/mimo-local-proxy}"

echo ""
echo -e "${CYAN}============================================================${NC}"
echo -e "${CYAN}  MiMo Local Proxy - Installer${NC}"
echo -e "${CYAN}============================================================${NC}"
echo ""

# ============ 1. 检查环境 ============
echo -e "${BOLD}[1/4] 检查环境...${NC}"

command -v node &>/dev/null || error "Node.js not found. Install: https://nodejs.org"
NODE_VER=$(node -v | sed 's/v//' | cut -d. -f1)
[[ "$NODE_VER" -ge 18 ]] || error "Node.js >= 18 required, found $(node -v)"
info "Node.js $(node -v)"

command -v npm &>/dev/null || error "npm not found"

# ============ 2. 安装 MiMoCode ============
echo ""
echo -e "${BOLD}[2/4] 安装 MiMoCode CLI...${NC}"

if command -v mimo &>/dev/null; then
    info "MiMoCode 已安装: $(command -v mimo)"
else
    npm install -g @mimo-ai/cli
    info "MiMoCode 安装完成"
fi

# ============ 3. 创建项目文件 ============
echo ""
echo -e "${BOLD}[3/4] 创建项目文件 → ${INSTALL_DIR}${NC}"

mkdir -p "$INSTALL_DIR/Docker" "$INSTALL_DIR/systemd"

# ---------- server.mjs ----------
cat > "$INSTALL_DIR/server.mjs" << 'SERVER_EOF'
#!/usr/bin/env node
/**
 * MiMoCode Local Proxy - OpenAI Compatible API
 * 通过 MiMoCode 的 internal API（mimo serve）转发请求
 */
import { createServer } from 'http';

const MIMO_SERVE_URL = process.env.MIMO_SERVE_URL || 'http://127.0.0.1:18080';
const PROXY_PORT = parseInt(process.env.PROXY_PORT || '9100');
const PROXY_KEY = process.env.PROXY_KEY || `sk-mimo-${randomHex(16)}`;
const MODEL_NAME = process.env.MODEL_NAME || 'mimo-auto';
const REQUEST_TIMEOUT = parseInt(process.env.REQUEST_TIMEOUT || '120000');

function randomHex(n) {
  return [...Array(n)].map(() => Math.floor(Math.random() * 16).toString(16)).join('');
}

async function mimoFetch(path, options = {}) {
  const url = `${MIMO_SERVE_URL}${path}`;
  try {
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 30000);
    const res = await fetch(url, {
      ...options,
      signal: controller.signal,
      headers: { 'Content-Type': 'application/json', 'Accept': 'application/json', ...options.headers },
    });
    clearTimeout(timeout);
    if (!res.ok) {
      const text = await res.text().catch(() => '');
      throw new Error(`MiMoCode API ${res.status}: ${text.slice(0, 200)}`);
    }
    return res;
  } catch (e) {
    if (e.name === 'AbortError') throw new Error(`MiMoCode API timeout: ${url}`);
    if (e.cause?.code === 'ECONNREFUSED') throw new Error(`MiMoCode serve 未启动! 请先运行: mimo serve --port 18080`);
    throw new Error(`MiMoCode API 请求失败: ${e.message}`);
  }
}

async function createSession() {
  const res = await mimoFetch('/session', { method: 'POST', body: JSON.stringify({ title: `proxy-${Date.now()}` }) });
  const data = await res.json();
  return Array.isArray(data) ? data[data.length - 1].id : data.id;
}

async function sendPrompt(sessionId, parts) {
  await mimoFetch(`/session/${sessionId}/prompt_async`, { method: 'POST', body: JSON.stringify({ parts }) });
}

async function getMessages(sessionId) {
  const res = await mimoFetch(`/session/${sessionId}/message`);
  return res.json();
}

async function waitForResponse(sessionId, timeout = REQUEST_TIMEOUT) {
  const start = Date.now();
  let lastContent = '';
  let stableCount = 0;
  while (Date.now() - start < timeout) {
    try {
      const messages = await getMessages(sessionId);
      const assistantMsgs = messages.filter(m => m.info?.role === 'assistant');
      if (assistantMsgs.length > 0) {
        const lastMsg = assistantMsgs[assistantMsgs.length - 1];
        const content = (lastMsg.parts || []).filter(p => p.type === 'text').map(p => p.text || '').join('');
        if (content.length > 0) {
          if (content === lastContent) { stableCount++; if (stableCount >= 3) return { content, tokens: lastMsg.info?.tokens || {} }; }
          else { stableCount = 0; lastContent = content; }
        }
      }
    } catch (e) { /* retry */ }
    await new Promise(r => setTimeout(r, 800));
  }
  if (lastContent) return { content: lastContent, tokens: {} };
  throw new Error('等待 MiMo 响应超时');
}

function handleModels(req, res) {
  res.writeHead(200, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify({ object: 'list', data: [{ id: MODEL_NAME, object: 'model', created: Math.floor(Date.now() / 1000), owned_by: 'xiaomi' }] }));
}

async function handleChatCompletions(req, res) {
  let body = '';
  for await (const chunk of req) body += chunk;
  let request;
  try { request = JSON.parse(body); } catch {
    res.writeHead(400, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: { message: 'Invalid JSON', type: 'invalid_request' } }));
    return;
  }
  const { messages, stream = false, model } = request;
  if (!messages?.length) {
    res.writeHead(400, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: { message: 'messages required', type: 'invalid_request' } }));
    return;
  }
  try {
    const sessionId = await createSession();
    let promptText = '';
    for (const msg of messages) {
      if (msg.role === 'system') promptText += `[System]\n${msg.content}\n\n`;
      else if (msg.role === 'user') {
        if (typeof msg.content === 'string') promptText += msg.content + '\n\n';
        else if (Array.isArray(msg.content)) for (const p of msg.content) if (p.type === 'text') promptText += p.text + '\n\n';
      } else if (msg.role === 'assistant' && msg.content) promptText += msg.content + '\n\n';
    }
    await sendPrompt(sessionId, [{ type: 'text', text: promptText.trim() }]);

    if (stream) {
      res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache', 'Connection': 'keep-alive' });
      const start = Date.now(); let sentLen = 0; const cid = `chatcmpl-${randomHex(12)}`; let stable = 0; let lastLen = 0;
      while (Date.now() - start < REQUEST_TIMEOUT) {
        try {
          const msgs = await getMessages(sessionId);
          const aMsgs = msgs.filter(m => m.info?.role === 'assistant');
          if (aMsgs.length) {
            const content = (aMsgs[aMsgs.length - 1].parts || []).filter(p => p.type === 'text').map(p => p.text || '').join('');
            if (content.length > sentLen) {
              const sse = JSON.stringify({ id: cid, object: 'chat.completion.chunk', created: Math.floor(Date.now() / 1000), model: model || MODEL_NAME, choices: [{ index: 0, delta: { content: content.slice(sentLen) }, finish_reason: null }] });
              res.write(`data: ${sse}\n\n`); sentLen = content.length;
            }
            if (content.length === lastLen && content.length > 0) { stable++; if (stable >= 3) {
              res.write(`data: ${JSON.stringify({ id: cid, object: 'chat.completion.chunk', created: Math.floor(Date.now() / 1000), model: model || MODEL_NAME, choices: [{ index: 0, delta: {}, finish_reason: 'stop' }] })}\n\n`);
              res.write('data: [DONE]\n\n'); res.end(); return;
            }} else stable = 0;
            lastLen = content.length;
          }
        } catch (e) {}
        await new Promise(r => setTimeout(r, 600));
      }
      res.write('data: [DONE]\n\n'); res.end();
    } else {
      const result = await waitForResponse(sessionId);
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ id: `chatcmpl-${randomHex(12)}`, object: 'chat.completion', created: Math.floor(Date.now() / 1000), model: model || MODEL_NAME, choices: [{ index: 0, message: { role: 'assistant', content: result.content }, finish_reason: 'stop' }], usage: { prompt_tokens: result.tokens?.input || 0, completion_tokens: result.tokens?.output || 0, total_tokens: result.tokens?.total || 0 } }));
    }
  } catch (e) {
    console.error('[ERROR]', e.message);
    res.writeHead(500, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: { message: e.message, type: 'server_error' } }));
  }
}

async function checkMiMoServe() {
  try { const r = await fetch(`${MIMO_SERVE_URL}/`, { signal: AbortSignal.timeout(5000) }); return r.ok; } catch { return false; }
}

const server = createServer(async (req, res) => {
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
  res.setHeader('Access-Control-Allow-Headers', 'Content-Type, Authorization');
  if (req.method === 'OPTIONS') { res.writeHead(204); res.end(); return; }
  const url = new URL(req.url, `http://${req.headers.host}`);
  if (url.pathname !== '/health') {
    const auth = req.headers.authorization;
    if (!auth?.startsWith('Bearer ') || auth.slice(7) !== PROXY_KEY) {
      res.writeHead(401, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: { message: 'Invalid API Key', type: 'auth_error' } }));
      return;
    }
  }
  if (url.pathname === '/health' && req.method === 'GET') { res.writeHead(200, { 'Content-Type': 'application/json' }); res.end(JSON.stringify({ status: 'ok', model: MODEL_NAME })); }
  else if (url.pathname === '/v1/models' && req.method === 'GET') handleModels(req, res);
  else if (url.pathname === '/v1/chat/completions' && req.method === 'POST') await handleChatCompletions(req, res);
  else { res.writeHead(404, { 'Content-Type': 'application/json' }); res.end(JSON.stringify({ error: { message: 'Not found', type: 'not_found' } })); }
});

async function main() {
  const ok = await checkMiMoServe();
  server.listen(PROXY_PORT, '0.0.0.0', () => {
    console.log('');
    console.log('============================================================');
    console.log('  MiMoCode Local Proxy (OpenAI Compatible)');
    console.log('============================================================');
    console.log(`  Proxy URL : http://127.0.0.1:${PROXY_PORT}/v1`);
    console.log(`  MiMoCode  : ${MIMO_SERVE_URL} ${ok ? '[OK]' : '[NOT READY - run: mimo serve --port 18080]'}`);
    console.log(`  API Key   : ${PROXY_KEY}`);
    console.log(`  Model     : ${MODEL_NAME}`);
    console.log('============================================================');
    console.log('');
    if (!ok) { console.log('  [!] MiMoCode serve not detected. Start it with:'); console.log('      mimo serve --port 18080 --hostname 127.0.0.1'); console.log(''); }
  });
}
main().catch(e => { console.error('Startup failed:', e.message); process.exit(1); });
SERVER_EOF
info "server.mjs"

# ---------- start.sh ----------
cat > "$INSTALL_DIR/start.sh" << 'START_SH_EOF'
#!/usr/bin/env bash
set -euo pipefail
MIMO_PORT="${MIMO_PORT:-18080}"
MIMO_HOST="${MIMO_HOST:-127.0.0.1}"
PROXY_PORT="${PROXY_PORT:-9100}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MIMO_PID=""; PROXY_PID=""
cleanup() { echo ""; echo "[!] Shutting down..."; [[ -n "$PROXY_PID" ]] && kill "$PROXY_PID" 2>/dev/null; [[ -n "$MIMO_PID" ]] && kill "$MIMO_PID" 2>/dev/null; exit 0; }
trap cleanup SIGINT SIGTERM EXIT

export PROXY_KEY="${PROXY_KEY:-sk-mimo-$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')}"
echo "$PROXY_KEY" > /tmp/mimo-proxy-key.txt

echo ""
echo "============================================================"
echo "  MiMo Local Proxy - Launcher"
echo "============================================================"
echo ""

command -v node &>/dev/null || { echo "[X] Node.js not found"; exit 1; }
command -v mimo &>/dev/null || { echo "[X] MiMoCode not found. Run: npm install -g @mimo-ai/cli"; exit 1; }
echo "[OK] Node.js $(node -v)"
echo "[OK] MiMoCode found"

echo "[1/3] Starting MiMoCode serve on ${MIMO_HOST}:${MIMO_PORT}..."
mimo serve --port "$MIMO_PORT" --hostname "$MIMO_HOST" &
MIMO_PID=$!

echo "[1/3] Waiting..."
for i in $(seq 1 30); do
    curl -sf "http://${MIMO_HOST}:${MIMO_PORT}/" >/dev/null 2>&1 && { echo "[OK] MiMoCode serve ready"; break; }
    kill -0 "$MIMO_PID" 2>/dev/null || { echo "[X] MiMoCode serve died"; exit 1; }
    sleep 1
done

echo "[2/3] Starting proxy on port ${PROXY_PORT}..."
node "$SCRIPT_DIR/server.mjs" &
PROXY_PID=$!
sleep 2

echo ""
echo "============================================================"
echo "  CONNECTION INFO"
echo "============================================================"
echo "  Proxy URL : http://127.0.0.1:${PROXY_PORT}/v1"
echo "  API Key   : ${PROXY_KEY}"
echo "  Model     : mimo-auto"
echo "  View Key  : cat /tmp/mimo-proxy-key.txt"
echo "  Ctrl+C to stop"
echo "============================================================"
echo ""
wait -n "$MIMO_PID" "$PROXY_PID" 2>/dev/null || true
START_SH_EOF
chmod +x "$INSTALL_DIR/start.sh"
info "start.sh"

# ---------- start.bat ----------
cat > "$INSTALL_DIR/start.bat" << 'START_BAT_EOF'
@echo off
chcp 65001 >nul 2>&1
title MiMo Local Proxy
echo.
echo ============================================================
echo   MiMo Local Proxy - Windows Launcher
echo ============================================================
echo.
where node >nul 2>&1 || (echo [X] Node.js not found & pause & exit /b 1)
where mimo >nul 2>&1 || (echo [X] MiMoCode not found. Run: npm install -g @mimo-ai/cli & pause & exit /b 1)
echo [OK] Node.js found
echo [OK] MiMoCode found
for /f "delims=" %%i in ('node -e "console.log('sk-mimo-'+require('crypto').randomBytes(16).toString('hex'))"') do set PROXY_KEY=%%i
set PROXY_PORT=9100
set MIMO_SERVE_URL=http://127.0.0.1:18080
echo %PROXY_KEY% > "%TEMP%\mimo-proxy-key.txt"
echo.
echo [1/3] Starting MiMoCode serve on port 18080...
start "MiMoCode Serve" /min cmd /c "mimo serve --port 18080 --hostname 127.0.0.1 >nul 2>&1"
echo [1/3] Waiting for MiMoCode serve...
timeout /t 8 /nobreak >nul
echo [2/3] Starting proxy on port 9100...
echo.
echo ============================================================
echo   CONNECTION INFO
echo ============================================================
echo   Proxy URL : http://127.0.0.1:9100/v1
echo   API Key   : %PROXY_KEY%
echo   Model     : mimo-auto
echo   View Key  : type %%TEMP%%\mimo-proxy-key.txt
echo   Ctrl+C to stop
echo ============================================================
echo.
node "%~dp0server.mjs"
echo.
echo [3/3] Shutting down...
taskkill /FI "WindowTitle eq MiMoCode Serve*" /T /F >nul 2>&1
pause
START_BAT_EOF
info "start.bat"

# ---------- uninstall.sh ----------
cat > "$INSTALL_DIR/uninstall.sh" << 'UNINSTALL_SH_EOF'
#!/usr/bin/env bash
set -euo pipefail
echo ""
echo "============================================================"
echo "  MiMo Local Proxy - Uninstall"
echo "============================================================"
echo ""
echo "[1/4] Stopping processes..."
pkill -f "mimo serve" 2>/dev/null && echo "[OK] Stopped mimo serve" || echo "[OK] mimo serve not running"
pkill -f "server.mjs" 2>/dev/null && echo "[OK] Stopped proxy" || echo "[OK] proxy not running"
echo ""
echo "[2/4] Removing systemd service..."
if [[ -f /etc/systemd/system/mimo-proxy.service ]]; then
    sudo systemctl stop mimo-proxy 2>/dev/null; sudo systemctl disable mimo-proxy 2>/dev/null
    sudo rm -f /etc/systemd/system/mimo-proxy.service; sudo systemctl daemon-reload
    echo "[OK] Removed"
else echo "[OK] No systemd service found"; fi
echo ""
echo "[3/4] MiMoCode CLI..."
if command -v mimo &>/dev/null; then
    read -p "Uninstall MiMoCode CLI? (y/N) " -n 1 -r; echo ""
    if [[ $REPLY =~ ^[Yy]$ ]]; then npm uninstall -g @mimo-ai/cli 2>/dev/null; echo "[OK] Uninstalled"; else echo "[!] Skipped"; fi
else echo "[OK] Not installed"; fi
echo ""
echo "[4/4] Cleaning data..."
for DIR in "$HOME/.local/share/mimocode" "$HOME/.mimocode"; do
    [[ -d "$DIR" ]] || continue
    read -p "Delete $DIR? (y/N) " -n 1 -r; echo ""
    if [[ $REPLY =~ ^[Yy]$ ]]; then rm -rf "$DIR"; echo "[OK] Deleted"; else echo "[!] Skipped"; fi
done
echo ""
echo "============================================================"
echo "  Uninstall complete!"
echo "============================================================"
echo ""
UNINSTALL_SH_EOF
chmod +x "$INSTALL_DIR/uninstall.sh"
info "uninstall.sh"

# ---------- uninstall.bat ----------
cat > "$INSTALL_DIR/uninstall.bat" << 'UNINSTALL_BAT_EOF'
@echo off
chcp 65001 >nul 2>&1
title MiMo Local Proxy - Uninstall
echo.
echo ============================================================
echo   MiMo Local Proxy - Uninstall
echo ============================================================
echo.
echo [1/3] Stopping processes...
taskkill /FI "WindowTitle eq MiMoCode Serve*" /T /F >nul 2>&1
echo [OK] Done
echo.
echo [2/3] MiMoCode CLI...
where mimo >nul 2>&1
if %errorlevel% equ 0 (
    set /p U=Uninstall MiMoCode CLI? (y/N): 
    if /i "!U!"=="y" (call npm uninstall -g @mimo-ai/cli & echo [OK] Uninstalled) else (echo [!] Skipped)
) else (echo [OK] Not installed)
echo.
echo [3/3] Cleaning data...
set MIMO_DATA=%USERPROFILE%\.local\share\mimocode
set MIMO_CONFIG=%USERPROFILE%\.mimocode
if exist "%MIMO_DATA%" (set /p D=Delete %MIMO_DATA%? (y/N):  & if /i "!D!"=="y" rmdir /s /q "%MIMO_DATA%")
if exist "%MIMO_CONFIG%" (set /p D=Delete %MIMO_CONFIG%? (y/N):  & if /i "!D!"=="y" rmdir /s /q "%MIMO_CONFIG%")
echo.
echo ============================================================
echo   Uninstall complete!
echo ============================================================
echo.
pause
UNINSTALL_BAT_EOF
info "uninstall.bat"

# ---------- Dockerfile ----------
cat > "$INSTALL_DIR/Docker/Dockerfile" << 'DOCKERFILE_EOF'
FROM node:20-slim
RUN npm install -g @mimo-ai/cli
WORKDIR /app
COPY server.mjs ./
COPY Docker/start-docker.sh ./
RUN chmod +x start-docker.sh
RUN apt-get update && apt-get install -y --no-install-recommends curl && rm -rf /var/lib/apt/lists/*
EXPOSE 9100 18080
HEALTHCHECK --interval=15s --timeout=5s --retries=3 CMD curl -f http://localhost:9100/health || exit 1
CMD ["./start-docker.sh"]
DOCKERFILE_EOF
info "Dockerfile"

# ---------- start-docker.sh ----------
cat > "$INSTALL_DIR/Docker/start-docker.sh" << 'DOCKER_START_EOF'
#!/usr/bin/env bash
set -e
MIMO_PORT="${MIMO_PORT:-18080}"
PROXY_PORT="${PROXY_PORT:-9100}"
mimo serve --port "$MIMO_PORT" --hostname 0.0.0.0 &
echo "Waiting for MiMoCode serve..."
for i in $(seq 1 30); do curl -sf "http://127.0.0.1:${MIMO_PORT}/" >/dev/null 2>&1 && echo "Ready!" && break; sleep 1; done
if [[ -z "${PROXY_KEY:-}" ]]; then export PROXY_KEY="sk-mimo-$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"; fi
echo "$PROXY_KEY" > /tmp/mimo-proxy-key.txt
echo ""
echo "============================================================"
echo "  CONNECTION INFO"
echo "============================================================"
echo "  Proxy URL : http://127.0.0.1:${PROXY_PORT}/v1"
echo "  API Key   : ${PROXY_KEY}"
echo "  Model     : mimo-auto"
echo "  View Key  : docker exec mimo-proxy cat /tmp/mimo-proxy-key.txt"
echo "============================================================"
echo ""
exec node /app/server.mjs
DOCKER_START_EOF
chmod +x "$INSTALL_DIR/Docker/start-docker.sh"
info "start-docker.sh"

# ---------- docker-compose.yml ----------
cat > "$INSTALL_DIR/docker-compose.yml" << 'COMPOSE_EOF'
services:
  mimo-proxy:
    build:
      context: .
      dockerfile: Docker/Dockerfile
    ports:
      - "${PROXY_PORT:-9100}:9100"
    environment:
      - PROXY_PORT=9100
      - MIMO_SERVE_URL=http://127.0.0.1:18080
      - PROXY_KEY=${PROXY_KEY:-}
      - MODEL_NAME=${MODEL_NAME:-mimo-auto}
    restart: unless-stopped
    healthcheck:
      test: ["CMD", "curl", "-f", "http://localhost:9100/health"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 15s
COMPOSE_EOF
info "docker-compose.yml"

# ---------- systemd service ----------
cat > "$INSTALL_DIR/systemd/mimo-proxy.service" << 'SYSTEMD_EOF'
[Unit]
Description=MiMo Local Proxy
After=network.target

[Service]
Type=simple
WorkingDirectory=/opt/mimo-local-proxy
ExecStartPre=/usr/bin/bash -c 'mimo serve --port 18080 --hostname 127.0.0.1 &'
ExecStart=/usr/bin/node /opt/mimo-local-proxy/server.mjs
Restart=on-failure
RestartSec=5
Environment=PROXY_PORT=9100
Environment=MIMO_SERVE_URL=http://127.0.0.1:18080

[Install]
WantedBy=multi-user.target
SYSTEMD_EOF
info "mimo-proxy.service"

# ============ 4. 完成 ============
echo ""
echo -e "${CYAN}============================================================${NC}"
echo -e "${CYAN}  ${BOLD}安装完成!${NC}"
echo -e "${CYAN}============================================================${NC}"
echo ""
echo -e "  项目目录: ${INSTALL_DIR}"
echo ""
echo -e "  ${BOLD}启动:${NC}"
echo -e "    Linux/macOS:  cd ${INSTALL_DIR} && ./start.sh"
echo -e "    Windows:      cd ${INSTALL_DIR} && start.bat"
echo -e "    Docker:       cd ${INSTALL_DIR} && docker compose up -d"
echo ""
echo -e "  ${BOLD}卸载:${NC}"
echo -e "    Linux/macOS:  cd ${INSTALL_DIR} && ./uninstall.sh"
echo -e "    Windows:      cd ${INSTALL_DIR} && uninstall.bat"
echo ""
