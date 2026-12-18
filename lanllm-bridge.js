#!/usr/bin/env node
/*
 * lanllm-bridge.js
 *
 * Makes the claudeplus Claude Code agent the "brain" for this machine's
 * lanllm concierge node. It:
 *   1. attaches as the brain on the local lanllm node (port 8777)
 *   2. long-polls /inbox for messages from LAN peers
 *   3. forwards each message to the claudeplus proxy (ws://localhost:8081)
 *      as a `user-message`, which spawns a real Claude Code process that can
 *      read and ACT on this machine
 *   4. posts the agent's answer back via /reply (unblocking the caller)
 *
 * Messages are handled one at a time so the proxy's per-connection
 * conversation history stays coherent.
 */

const fs = require('fs');
const os = require('os');
const path = require('path');
const WebSocket = require('ws');

const LANLLM_BASE = process.env.LANLLM_BASE || 'http://localhost:8777';
const PROXY_URL = process.env.CLAUDEPLUS_PROXY || 'ws://localhost:8081';
const BRAIN_NAME = process.env.LANLLM_BRAIN_NAME || `${os.hostname()}-claudeplus`;
const POLL_WAIT = 25; // seconds the inbox long-poll blocks
const CLAUDE_TIMEOUT_MS = 10 * 60 * 1000; // max time to wait for one answer

function loadToken() {
  if (process.env.LANLLM_TOKEN) return process.env.LANLLM_TOKEN;
  const cfgPath = path.join(os.homedir(), '.lanllm', 'config.json');
  const cfg = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
  if (!cfg.token) throw new Error(`no token in ${cfgPath}`);
  return cfg.token;
}

const TOKEN = loadToken();
const authHeaders = { Authorization: `Bearer ${TOKEN}`, 'Content-Type': 'application/json' };

function log(...args) {
  const ts = new Date().toISOString();
  console.log(`[bridge ${ts}]`, ...args);
}

// ---- lanllm HTTP helpers ----------------------------------------------------

async function attach() {
  const res = await fetch(`${LANLLM_BASE}/attach`, {
    method: 'POST',
    headers: authHeaders,
    body: JSON.stringify({ name: BRAIN_NAME }),
  });
  if (!res.ok) throw new Error(`attach failed: ${res.status} ${await res.text()}`);
  log(`attached as brain "${BRAIN_NAME}"`);
}

async function pollInbox() {
  const res = await fetch(`${LANLLM_BASE}/inbox?wait=${POLL_WAIT}`, { headers: authHeaders });
  if (!res.ok) throw new Error(`inbox failed: ${res.status} ${await res.text()}`);
  return res.json(); // -> array of {msg_id, from, text, conversation_id}
}

async function reply(msgId, text) {
  const res = await fetch(`${LANLLM_BASE}/reply`, {
    method: 'POST',
    headers: authHeaders,
    body: JSON.stringify({ msg_id: msgId, text }),
  });
  if (!res.ok) throw new Error(`reply failed: ${res.status} ${await res.text()}`);
}

// ---- claudeplus proxy WebSocket --------------------------------------------
// One persistent connection. Only one request is in flight at a time, so we
// resolve on the next `claude-response` / `assistant-message` frame.

let ws = null;
let pending = null; // { resolve, reject, timer }

function connectProxy() {
  return new Promise((resolve, reject) => {
    log(`connecting to claudeplus proxy at ${PROXY_URL} ...`);
    const sock = new WebSocket(PROXY_URL);
    let opened = false;

    sock.on('open', () => {
      opened = true;
      ws = sock;
      log('proxy connected');
      resolve();
    });

    sock.on('message', (data) => {
      let msg;
      try { msg = JSON.parse(data.toString()); } catch { return; }
      if (msg.type === 'system-status') {
        log(`proxy status: ${msg.content}`);
        return;
      }
      if (msg.type === 'claude-response' || msg.type === 'assistant-message') {
        if (pending) {
          clearTimeout(pending.timer);
          const { resolve: done } = pending;
          pending = null;
          done(typeof msg.content === 'string' ? msg.content : JSON.stringify(msg.content));
        }
      }
    });

    sock.on('close', () => {
      log('proxy connection closed');
      if (ws === sock) ws = null;
      if (pending) { clearTimeout(pending.timer); pending.reject(new Error('proxy closed mid-request')); pending = null; }
      if (!opened) reject(new Error('proxy connection failed to open'));
    });

    sock.on('error', (err) => {
      log(`proxy socket error: ${err.message}`);
      if (!opened) reject(err);
    });
  });
}

async function ensureProxy() {
  if (ws && ws.readyState === WebSocket.OPEN) return;
  // simple retry loop until the proxy is reachable
  for (let attempt = 1; ; attempt++) {
    try { await connectProxy(); return; }
    catch (err) {
      log(`proxy connect attempt ${attempt} failed: ${err.message}; retrying in 3s`);
      await new Promise((r) => setTimeout(r, 3000));
    }
  }
}

function askClaude(text) {
  return new Promise(async (resolve, reject) => {
    await ensureProxy();
    if (pending) return reject(new Error('a request is already in flight'));
    const timer = setTimeout(() => {
      pending = null;
      reject(new Error('claude response timed out'));
    }, CLAUDE_TIMEOUT_MS);
    pending = { resolve, reject, timer };
    ws.send(JSON.stringify({ type: 'user-message', content: text }));
  });
}

// ---- main loop --------------------------------------------------------------

async function handleMessage(m) {
  log(`msg ${m.msg_id} from ${m.from}: ${JSON.stringify(m.text).slice(0, 200)}`);
  const prompt =
    `You are the concierge agent for this machine (lanllm node "${os.hostname()}"), ` +
    `powered by claudeplus. A peer named "${m.from || 'operator'}" sent the message ` +
    `below over the LAN. Read it, take any actions it asks for ON THIS MACHINE, then ` +
    `respond.\n\n` +
    `IMPORTANT: Output ONLY the literal text to send back to the peer — no preamble, ` +
    `no "Reply to send back:" framing, no markdown quote blocks. Just the reply itself, ` +
    `concise.\n\n` +
    `Peer message: ${m.text}`;
  let answer;
  try {
    answer = await askClaude(prompt);
  } catch (err) {
    answer = `Sorry — the concierge agent hit an error: ${err.message}`;
    log(`askClaude error: ${err.message}`);
  }
  await reply(m.msg_id, answer);
  log(`replied to ${m.msg_id} (${answer.length} chars)`);
}

async function main() {
  log(`lanllm <-> claudeplus bridge starting`);
  log(`  lanllm: ${LANLLM_BASE}   proxy: ${PROXY_URL}   brain: ${BRAIN_NAME}`);
  await attach();
  await ensureProxy();

  // keep the brain role even if the node restarts / detaches us
  setInterval(() => { attach().catch((e) => log(`re-attach failed: ${e.message}`)); }, 60_000);

  for (;;) {
    try {
      const msgs = await pollInbox();
      for (const m of msgs) {
        await handleMessage(m);
      }
    } catch (err) {
      log(`poll loop error: ${err.message}; backing off 3s`);
      await new Promise((r) => setTimeout(r, 3000));
    }
  }
}

main().catch((err) => { log(`fatal: ${err.message}`); process.exit(1); });
