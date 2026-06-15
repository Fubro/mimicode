#!/usr/bin/env node
/**
 * MiMoCode Local Proxy - OpenAI Compatible API
 *
 * 通过 MiMoCode 的 internal API（mimo serve）转发请求
 * MiMoCode 二进制自带客户端认证，能绕过小米的 403 限制
 */

import { createServer } from 'http';

// ============ 配置 ============
const MIMO_SERVE_URL = process.env.MIMO_SERVE_URL || 'http://127.0.0.1:18080';
const PROXY_PORT = parseInt(process.env.PROXY_PORT || '9100');
const PROXY_KEY = process.env.PROXY_KEY || `sk-mimo-${randomHex(16)}`;
const MODEL_NAME = process.env.MODEL_NAME || 'mimo-auto';
const REQUEST_TIMEOUT = parseInt(process.env.REQUEST_TIMEOUT || '120000');

function randomHex(n) {
  return [...Array(n)].map(() => Math.floor(Math.random() * 16).toString(16)).join('');
}

// ============ MiMoCode API ============

async function mimoFetch(path, options = {}) {
  const url = `${MIMO_SERVE_URL}${path}`;
  try {
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 30000);

    const res = await fetch(url, {
      ...options,
      signal: controller.signal,
      headers: {
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        ...options.headers,
      },
    });

    clearTimeout(timeout);

    if (!res.ok) {
      const text = await res.text().catch(() => '');
      throw new Error(`MiMoCode API ${res.status}: ${text.slice(0, 200)}`);
    }
    return res;
  } catch (e) {
    if (e.name === 'AbortError') {
      throw new Error(`MiMoCode API timeout: ${url} (30s)`);
    }
    if (e.cause?.code === 'ECONNREFUSED') {
      throw new Error(`MiMoCode serve 未启动! 请先运行: mimo serve --port 18080`);
    }
    throw new Error(`MiMoCode API 请求失败: ${e.message}`);
  }
}

async function createSession() {
  const res = await mimoFetch('/session', {
    method: 'POST',
    body: JSON.stringify({ title: `proxy-${Date.now()}` }),
  });
  const data = await res.json();
  if (Array.isArray(data)) return data[data.length - 1].id;
  return data.id;
}

async function sendPrompt(sessionId, parts) {
  await mimoFetch(`/session/${sessionId}/prompt_async`, {
    method: 'POST',
    body: JSON.stringify({ parts }),
  });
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
        const parts = lastMsg.parts || [];
        const textParts = parts.filter(p => p.type === 'text');
        const content = textParts.map(p => p.text || '').join('');

        if (content.length > 0) {
          // 检查内容是否稳定（不再变化 = 生成完成）
          if (content === lastContent) {
            stableCount++;
            if (stableCount >= 3) {
              return {
                content,
                tokens: lastMsg.info?.tokens || {},
              };
            }
          } else {
            stableCount = 0;
            lastContent = content;
          }
        }
      }
    } catch (e) {
      // 临时错误，继续轮询
    }

    await new Promise(r => setTimeout(r, 800));
  }

  if (lastContent) {
    return { content: lastContent, tokens: {} };
  }
  throw new Error('等待 MiMo 响应超时');
}

// ============ OpenAI 兼容接口 ============

function handleModels(req, res) {
  res.writeHead(200, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify({
    object: 'list',
    data: [{
      id: MODEL_NAME,
      object: 'model',
      created: Math.floor(Date.now() / 1000),
      owned_by: 'xiaomi',
    }],
  }));
}

async function handleChatCompletions(req, res) {
  let body = '';
  for await (const chunk of req) body += chunk;

  let request;
  try {
    request = JSON.parse(body);
  } catch {
    res.writeHead(400, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: { message: 'Invalid JSON', type: 'invalid_request' } }));
    return;
  }

  const { messages, stream = false, model } = request;

  if (!messages || !Array.isArray(messages) || messages.length === 0) {
    res.writeHead(400, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: { message: 'messages is required', type: 'invalid_request' } }));
    return;
  }

  try {
    // 创建新 session
    const sessionId = await createSession();

    // 构建 prompt
    let promptText = '';
    for (const msg of messages) {
      if (msg.role === 'system') {
        promptText += `[System Instructions]\n${msg.content}\n\n`;
      } else if (msg.role === 'user') {
        if (typeof msg.content === 'string') {
          promptText += msg.content + '\n\n';
        } else if (Array.isArray(msg.content)) {
          // 多模态消息
          for (const part of msg.content) {
            if (part.type === 'text') promptText += part.text + '\n\n';
          }
        }
      } else if (msg.role === 'assistant') {
        if (msg.content) promptText += msg.content + '\n\n';
      }
    }

    // 发送 prompt
    await sendPrompt(sessionId, [{ type: 'text', text: promptText.trim() }]);

    if (stream) {
      // ===== 流式响应 =====
      res.writeHead(200, {
        'Content-Type': 'text/event-stream',
        'Cache-Control': 'no-cache',
        'Connection': 'keep-alive',
      });

      const start = Date.now();
      let sentLength = 0;
      const chunkId = `chatcmpl-${randomHex(12)}`;
      let stableCount = 0;
      let lastLen = 0;

      while (Date.now() - start < REQUEST_TIMEOUT) {
        try {
          const messages = await getMessages(sessionId);
          const assistantMsgs = messages.filter(m => m.info?.role === 'assistant');

          if (assistantMsgs.length > 0) {
            const lastMsg = assistantMsgs[assistantMsgs.length - 1];
            const parts = lastMsg.parts || [];
            const textParts = parts.filter(p => p.type === 'text');
            const content = textParts.map(p => p.text || '').join('');

            // 发送新内容
            if (content.length > sentLength) {
              const newContent = content.slice(sentLength);
              sentLength = content.length;
              const sseData = JSON.stringify({
                id: chunkId,
                object: 'chat.completion.chunk',
                created: Math.floor(Date.now() / 1000),
                model: model || MODEL_NAME,
                choices: [{ index: 0, delta: { content: newContent }, finish_reason: null }],
              });
              res.write(`data: ${sseData}\n\n`);
            }

            // 检查是否生成完成
            if (content.length === lastLen && content.length > 0) {
              stableCount++;
              if (stableCount >= 3) {
                // 生成完成
                const doneData = JSON.stringify({
                  id: chunkId,
                  object: 'chat.completion.chunk',
                  created: Math.floor(Date.now() / 1000),
                  model: model || MODEL_NAME,
                  choices: [{ index: 0, delta: {}, finish_reason: 'stop' }],
                });
                res.write(`data: ${doneData}\n\n`);
                res.write('data: [DONE]\n\n');
                res.end();
                return;
              }
            } else {
              stableCount = 0;
            }
            lastLen = content.length;
          }
        } catch (e) {
          // 临时错误
        }

        await new Promise(r => setTimeout(r, 600));
      }

      res.write('data: [DONE]\n\n');
      res.end();

    } else {
      // ===== 非流式响应 =====
      const result = await waitForResponse(sessionId);

      const response = {
        id: `chatcmpl-${randomHex(12)}`,
        object: 'chat.completion',
        created: Math.floor(Date.now() / 1000),
        model: model || MODEL_NAME,
        choices: [{
          index: 0,
          message: { role: 'assistant', content: result.content },
          finish_reason: 'stop',
        }],
        usage: {
          prompt_tokens: result.tokens?.input || 0,
          completion_tokens: result.tokens?.output || 0,
          total_tokens: result.tokens?.total || 0,
        },
      };

      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify(response));
    }
  } catch (e) {
    console.error('[ERROR]', e.message);
    res.writeHead(500, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({
      error: { message: e.message, type: 'server_error' },
    }));
  }
}

function handleHealth(req, res) {
  res.writeHead(200, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify({ status: 'ok', model: MODEL_NAME }));
}

// ============ 启动检查 ============

async function checkMiMoServe() {
  try {
    const res = await fetch(`${MIMO_SERVE_URL}/`, { signal: AbortSignal.timeout(5000) });
    return res.ok;
  } catch {
    return false;
  }
}

// ============ HTTP Server ============

const server = createServer(async (req, res) => {
  // CORS
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
  res.setHeader('Access-Control-Allow-Headers', 'Content-Type, Authorization');

  if (req.method === 'OPTIONS') {
    res.writeHead(204);
    res.end();
    return;
  }

  const url = new URL(req.url, `http://${req.headers.host}`);
  const path = url.pathname;

  // API Key 验证 (health 除外)
  if (path !== '/health') {
    const auth = req.headers.authorization;
    if (!auth || !auth.startsWith('Bearer ') || auth.slice(7) !== PROXY_KEY) {
      res.writeHead(401, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: { message: 'Invalid API Key', type: 'auth_error' } }));
      return;
    }
  }

  // 路由
  if (path === '/health' && req.method === 'GET') {
    handleHealth(req, res);
  } else if (path === '/v1/models' && req.method === 'GET') {
    handleModels(req, res);
  } else if (path === '/v1/chat/completions' && req.method === 'POST') {
    await handleChatCompletions(req, res);
  } else {
    res.writeHead(404, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: { message: 'Not found', type: 'not_found' } }));
  }
});

// ============ 启动 ============

async function main() {
  // 检查 MiMoCode serve
  const mimoReady = await checkMiMoServe();

  server.listen(PROXY_PORT, '0.0.0.0', () => {
    console.log('');
    console.log('============================================================');
    console.log('  MiMoCode Local Proxy (OpenAI Compatible)');
    console.log('============================================================');
    console.log(`  Proxy URL : http://127.0.0.1:${PROXY_PORT}/v1`);
    console.log(`  MiMoCode  : ${MIMO_SERVE_URL} ${mimoReady ? '[OK]' : '[NOT READY - 请先启动 mimo serve]'}`);
    console.log(`  API Key   : ${PROXY_KEY}`);
    console.log(`  Model     : ${MODEL_NAME}`);
    console.log('============================================================');
    console.log('');
    console.log(`  curl http://127.0.0.1:${PROXY_PORT}/v1/chat/completions \\`);
    console.log(`    -H "Authorization: Bearer ${PROXY_KEY}" \\`);
    console.log(`    -H "Content-Type: application/json" \\`);
    console.log(`    -d '{"model":"${MODEL_NAME}","messages":[{"role":"user","content":"hello"}]}'`);
    console.log('');

    if (!mimoReady) {
      console.log('  [!] MiMoCode serve 未检测到，请确保已运行:');
      console.log('      mimo serve --port 18080 --hostname 127.0.0.1');
      console.log('');
    }
  });
}

main().catch(e => {
  console.error('启动失败:', e.message);
  process.exit(1);
});
