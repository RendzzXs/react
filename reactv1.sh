#!/usr/bin/env bash
# ============================================================
#  AUTO INSTALL RENCLOUDS TOOLS + AUTO HTTPS + RCH REACTION API
#  HTML5 Mobile-First Ringan | Emoji max 5 | Limit 2 react/hari
#  Creator: Ren Clouds
# ============================================================
set -euo pipefail

# ---------- WARNA ----------
RED='\033[1;31m'; GRN='\033[1;32m'; YEL='\033[1;33m'
CYN='\033[1;36m'; NC='\033[0m'

log()  { echo -e "${CYN}[*]${NC} $1"; }
ok()   { echo -e "${GRN}[✓]${NC} $1"; }
warn() { echo -e "${YEL}[!]${NC} $1"; }
err()  { echo -e "${RED}[✗]${NC} $1"; }

# ---------- CEK ROOT ----------
if [[ $EUID -ne 0 ]]; then
  err "Jalankan sebagai root: sudo bash $0"
  exit 1
fi

# ---------- INPUT DOMAIN, EMAIL & API KEY ----------
read -rp "Masukkan domain (contoh: tools.domainmu.com): " DOMAIN
read -rp "Masukkan email untuk Let's Encrypt: " EMAIL
read -rp "Masukkan API Key (kosongkan jika free): " APIKEY
APIKEY="${APIKEY:-}"

if [[ -z "$DOMAIN" || -z "$EMAIL" ]]; then
  err "Domain dan email wajib diisi!"
  exit 1
fi

WEBROOT="/var/www/$DOMAIN"
APIDIR="/opt/rch-api"
PORT=8080
DAILY_LIMIT=2

# ---------- INSTALL DEPENDENSI ----------
log "Update package & install dependensi..."
apt-get update -y
apt-get install -y nginx certbot python3-certbot-nginx curl jq nodejs npm

# ---------- BUAT DIREKTORI ----------
mkdir -p "$WEBROOT" "$APIDIR"

# ============================================================
#  BACKEND PROXY (Node.js) - Kuota Harian (WITA) & Proxy API
# ============================================================
cat > "$APIDIR/server.js" <<'EOF'
const http = require('http');
const { URL } = require('url');

const API_BASE = "https://api-cloud.my.id/tools/rchv2";
const APIKEY = process.env.APIKEY || "";
const DAILY_LIMIT = Number(process.env.DAILY_LIMIT || 2);

// Limit react / hari per IP (in-memory, reset 00:00 WITA = UTC+8)
const daily = new Map();
const WITA_OFFSET = 8 * 3600 * 1000;

function todayKey() {
  const d = new Date(Date.now() + WITA_OFFSET);
  return `${d.getUTCFullYear()}-${String(d.getUTCMonth() + 1).padStart(2, '0')}-${String(d.getUTCDate()).padStart(2, '0')}`;
}

function getClientIp(req) {
  const xff = req.headers['x-forwarded-for'];
  if (typeof xff === 'string' && xff.trim()) {
    return xff.split(',')[0].trim();
  }
  return (req.socket && req.socket.remoteAddress) ? req.socket.remoteAddress.trim() : 'unknown';
}

function getCount(ip) {
  return daily.get(`${ip}|${todayKey()}`) || 0;
}

function incCount(ip) {
  const key = `${ip}|${todayKey()}`;
  daily.set(key, (daily.get(key) || 0) + 1);
}

function isValidChannelLink(link) {
  try {
    const parsed = new URL(link);
    return parsed.protocol === 'https:' && /(^|\.)whatsapp\.com$/i.test(parsed.hostname) && parsed.pathname.includes('/channel/');
  } catch {
    return false;
  }
}

const server = http.createServer(async (req, res) => {
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Methods', 'GET,POST,OPTIONS');
  res.setHeader('Access-Control-Allow-Headers', 'Content-Type');
  if (req.method === 'OPTIONS') {
    res.writeHead(204);
    return res.end();
  }

  const u = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  const ip = getClientIp(req);

  if (u.pathname === '/api/quota' && req.method === 'GET') {
    const used = getCount(ip);
    const remaining = Math.max(0, DAILY_LIMIT - used);
    res.writeHead(200, { 'Content-Type': 'application/json' });
    return res.end(JSON.stringify({
      status: true,
      limit: DAILY_LIMIT,
      used,
      remaining,
      reset: '00:00 WITA'
    }));
  }

  if (u.pathname === '/api/react' && req.method === 'POST') {
    let body = '';
    req.on('data', chunk => {
      body += chunk;
      if (body.length > 65536) req.destroy();
    });

    req.on('end', async () => {
      try {
        const parsed = JSON.parse(body || '{}');
        const link = typeof parsed.link === 'string' ? parsed.link.trim() : '';
        let emojis = Array.isArray(parsed.emojis) ? parsed.emojis : [];
        emojis = [...new Set(emojis.filter(e => typeof e === 'string' && e.trim()).map(e => e.trim()))].slice(0, 5);

        if (!link || !isValidChannelLink(link)) {
          res.writeHead(400, { 'Content-Type': 'application/json' });
          return res.end(JSON.stringify({
            status: false,
            message: "Masukkan link channel WhatsApp yang valid (https://whatsapp.com/channel/...)"
          }));
        }

        if (emojis.length === 0) {
          res.writeHead(400, { 'Content-Type': 'application/json' });
          return res.end(JSON.stringify({
            status: false,
            message: "Pilih minimal 1 emoji (maksimal 5)."
          }));
        }

        const usedBefore = getCount(ip);
        if (usedBefore >= DAILY_LIMIT) {
          res.writeHead(429, { 'Content-Type': 'application/json' });
          return res.end(JSON.stringify({
            status: false,
            message: `Limit ${DAILY_LIMIT} react/hari habis. Reset pukul 00:00 WITA.`,
            remaining: 0,
            reset: "00:00 WITA"
          }));
        }

        const emojiParam = encodeURIComponent(emojis.join(','));
        const apiUrl = `${API_BASE}?link=${encodeURIComponent(link)}&emoji=${emojiParam}${APIKEY ? '&apikey=' + encodeURIComponent(APIKEY) : ''}`;

        const r = await fetch(apiUrl, { signal: AbortSignal.timeout(15000) });
        const text = await r.text();
        let data;
        try {
          data = JSON.parse(text);
        } catch {
          data = { status: false, message: "Respons API bukan JSON valid", raw: text.slice(0, 300) };
        }

        if (data && data.status) {
          incCount(ip);
        }

        const usedAfter = getCount(ip);
        res.writeHead(r.ok ? 200 : r.status, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({
          ...data,
          quota: {
            limit: DAILY_LIMIT,
            used: usedAfter,
            remaining: Math.max(0, DAILY_LIMIT - usedAfter),
            reset: "00:00 WITA"
          }
        }));
      } catch (e) {
        res.writeHead(500, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ status: false, message: "Server error: " + e.message }));
      }
    });
    return;
  }

  res.writeHead(200, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify({ status: true, service: "renclouds-rch-proxy" }));
});

const listenPort = Number(process.env.PORT || 8080);
server.listen(listenPort, '127.0.0.1', () => {
  console.log("Renclouds RCH proxy running on 127.0.0.1:" + listenPort);
});
EOF

# ---------- SYSTEMD SERVICE ----------
cat > /etc/systemd/system/rch-api.service <<EOF
[Unit]
Description=Renclouds Tools RCH Reaction API Proxy
After=network.target

[Service]
Type=simple
WorkingDirectory=$APIDIR
Environment=PORT=$PORT
Environment=DAILY_LIMIT=$DAILY_LIMIT
Environment=APIKEY=$APIKEY
ExecStart=/usr/bin/node $APIDIR/server.js
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now rch-api

# ============================================================
#  FRONTEND HTML5 - RENCLOUDS TOOLS (RINGAN & ANIMASI IKON)
# ============================================================
cat > "$WEBROOT/index.html" <<'EOF'
<!DOCTYPE html>
<html lang="id">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover">
<meta name="theme-color" content="#0d101b">
<title>Renclouds Tools • Channel React</title>
<style>
  :root {
    --bg: #0d101b;
    --surface: #151a2c;
    --surface-2: #1c233b;
    --border: rgba(255, 255, 255, 0.11);
    --text: #f3f5fc;
    --muted: #98a2b8;
    --primary: #7c5cff;
    --primary-2: #ff4fa3;
    --ok: #22c55e;
    --bad: #ef4444;
    --radius: 18px;
  }

  * {
    margin: 0;
    padding: 0;
    box-sizing: border-box;
    -webkit-tap-highlight-color: transparent;
  }

  html, body {
    min-height: 100dvh;
    background: var(--bg);
    color: var(--text);
    font-family: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
    line-height: 1.45;
  }

  body {
    display: flex;
    justify-content: center;
    padding: 14px;
    background-image: radial-gradient(circle at 50% -10%, rgba(124, 92, 255, 0.2), transparent 55%);
  }

  .app {
    width: 100%;
    max-width: 480px;
    display: flex;
    flex-direction: column;
    gap: 14px;
    padding-bottom: env(safe-area-inset-bottom, 12px);
  }

  /* Animasi ikon ringan (GPU-friendly: transform & opacity saja) */
  @keyframes iconFloat {
    0%, 100% { transform: translateY(0) rotate(0deg); }
    50% { transform: translateY(-2px) rotate(-3deg); }
  }

  @keyframes iconPop {
    0% { transform: scale(0.86); }
    60% { transform: scale(1.14); }
    100% { transform: scale(1); }
  }

  @keyframes iconPulse {
    0%, 100% { transform: scale(1); opacity: 1; }
    50% { transform: scale(1.08); opacity: 0.85; }
  }

  @keyframes spin {
    to { transform: rotate(360deg); }
  }

  .anim-float {
    display: inline-flex;
    animation: iconFloat 2.8s ease-in-out infinite;
    will-change: transform;
  }

  .anim-pulse {
    display: inline-flex;
    animation: iconPulse 2.2s ease-in-out infinite;
    will-change: transform, opacity;
  }

  .ico {
    width: 18px;
    height: 18px;
    flex: none;
    stroke: currentColor;
    fill: none;
    stroke-width: 2;
    stroke-linecap: round;
    stroke-linejoin: round;
  }

  .ico-sm {
    width: 15px;
    height: 15px;
  }

  /* Header Card */
  .card {
    background: var(--surface);
    border: 1px solid var(--border);
    border-radius: var(--radius);
    padding: 18px;
  }

  .top {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
  }

  .brand {
    display: flex;
    align-items: center;
    gap: 12px;
  }

  .logo-box {
    width: 46px;
    height: 46px;
    border-radius: 14px;
    display: grid;
    place-items: center;
    background: linear-gradient(135deg, var(--primary), var(--primary-2));
    color: #fff;
    flex: none;
  }

  .brand-title {
    font-size: 17px;
    font-weight: 700;
    letter-spacing: -0.01em;
  }

  .brand-sub {
    font-size: 12px;
    color: var(--muted);
  }

  .quota-pill {
    display: inline-flex;
    align-items: center;
    gap: 6px;
    padding: 7px 11px;
    border-radius: 999px;
    background: var(--surface-2);
    border: 1px solid var(--border);
    font-size: 12px;
    font-weight: 600;
    white-space: nowrap;
  }

  .quota-pill strong {
    color: #a895ff;
  }

  /* Form */
  .field-label {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    font-size: 13px;
    font-weight: 600;
    color: var(--text);
    margin: 14px 0 7px;
  }

  .field-label span.left {
    display: inline-flex;
    align-items: center;
    gap: 6px;
  }

  .mini-btn {
    display: inline-flex;
    align-items: center;
    gap: 5px;
    min-height: 32px;
    padding: 4px 10px;
    border-radius: 9px;
    border: 1px solid var(--border);
    background: var(--surface-2);
    color: var(--text);
    font-size: 12px;
    font-weight: 500;
    cursor: pointer;
    transition: transform 0.15s ease, border-color 0.15s ease;
  }

  .mini-btn:active {
    transform: scale(0.96);
  }

  .input {
    width: 100%;
    min-height: 46px;
    padding: 11px 14px;
    border-radius: 13px;
    border: 1px solid var(--border);
    background: var(--surface-2);
    color: var(--text);
    font-size: 14px;
    outline: none;
    transition: border-color 0.18s ease;
  }

  .input:focus {
    border-color: var(--primary);
  }

  .input::placeholder {
    color: var(--muted);
  }

  /* Presets */
  .presets {
    display: flex;
    flex-wrap: wrap;
    gap: 6px;
    margin-top: 8px;
  }

  .preset-chip {
    min-height: 32px;
    padding: 4px 10px;
    border-radius: 999px;
    border: 1px solid var(--border);
    background: transparent;
    color: var(--muted);
    font-size: 12px;
    cursor: pointer;
    transition: background 0.15s ease, color 0.15s ease, transform 0.15s ease;
  }

  .preset-chip:hover {
    color: var(--text);
    background: var(--surface-2);
  }

  .preset-chip:active {
    transform: scale(0.96);
  }

  /* Emoji Grid - pas di layar HP */
  .emoji-grid {
    display: grid;
    grid-template-columns: repeat(6, 1fr);
    gap: 7px;
    margin-top: 4px;
  }

  .emoji-btn {
    min-height: 44px;
    border-radius: 12px;
    border: 1px solid var(--border);
    background: var(--surface-2);
    font-size: 19px;
    display: grid;
    place-items: center;
    cursor: pointer;
    transition: transform 0.16s ease, border-color 0.16s ease, background 0.16s ease;
    will-change: transform;
  }

  .emoji-btn:active {
    transform: scale(0.92);
  }

  .emoji-btn.active {
    background: rgba(124, 92, 255, 0.22);
    border-color: var(--primary);
    animation: iconPop 0.24s ease;
  }

  .selected-bar {
    margin-top: 10px;
    min-height: 36px;
    padding: 6px 10px;
    border-radius: 12px;
    background: var(--surface-2);
    border: 1px dashed var(--border);
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    font-size: 12px;
  }

  .selected-list {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 5px;
  }

  .tag {
    display: inline-flex;
    align-items: center;
    gap: 4px;
    padding: 2px 8px;
    border-radius: 8px;
    background: rgba(124, 92, 255, 0.25);
    font-size: 15px;
    animation: iconPop 0.2s ease;
  }

  .clear-link {
    background: none;
    border: none;
    color: var(--muted);
    font-size: 12px;
    cursor: pointer;
    padding: 4px;
  }

  .clear-link:hover {
    color: var(--text);
  }

  /* Submit Button */
  .submit-btn {
    width: 100%;
    min-height: 48px;
    margin-top: 16px;
    border: none;
    border-radius: 14px;
    background: linear-gradient(135deg, var(--primary), var(--primary-2));
    color: #fff;
    font-size: 15px;
    font-weight: 700;
    display: flex;
    align-items: center;
    justify-content: center;
    gap: 8px;
    cursor: pointer;
    transition: transform 0.16s ease, opacity 0.16s ease;
  }

  .submit-btn:active:not(:disabled) {
    transform: scale(0.98);
  }

  .submit-btn:disabled {
    opacity: 0.55;
    cursor: not-allowed;
  }

  .spinner {
    width: 17px;
    height: 17px;
    border: 2.5px solid rgba(255, 255, 255, 0.35);
    border-top-color: #fff;
    border-radius: 50%;
    animation: spin 0.75s linear infinite;
  }

  /* Result Box */
  .result {
    display: none;
    margin-top: 14px;
    padding: 13px;
    border-radius: 14px;
    border: 1px solid var(--border);
    background: var(--surface-2);
    font-size: 13px;
  }

  .result.ok {
    display: block;
    border-color: rgba(34, 197, 94, 0.45);
    background: rgba(34, 197, 94, 0.1);
  }

  .result.bad {
    display: block;
    border-color: rgba(239, 68, 68, 0.45);
    background: rgba(239, 68, 68, 0.1);
  }

  .result-head {
    display: flex;
    align-items: center;
    gap: 7px;
    font-weight: 700;
    margin-bottom: 4px;
  }

  .result pre {
    margin-top: 8px;
    padding: 9px;
    border-radius: 10px;
    background: rgba(0, 0, 0, 0.28);
    font-size: 11px;
    white-space: pre-wrap;
    word-break: break-word;
    color: var(--muted);
  }

  /* History Section */
  .sec-head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    margin-bottom: 10px;
  }

  .sec-title {
    display: inline-flex;
    align-items: center;
    gap: 7px;
    font-size: 13px;
    font-weight: 700;
  }

  .history-list {
    display: flex;
    flex-direction: column;
    gap: 8px;
  }

  .history-item {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 10px;
    padding: 10px 12px;
    border-radius: 12px;
    background: var(--surface-2);
    border: 1px solid var(--border);
    font-size: 12px;
    cursor: pointer;
    transition: border-color 0.15s ease;
  }

  .history-item:hover {
    border-color: var(--primary);
  }

  .history-meta {
    min-width: 0;
    flex: 1;
  }

  .history-url {
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
    color: var(--text);
    font-weight: 500;
  }

  .history-sub {
    color: var(--muted);
    font-size: 11px;
    margin-top: 2px;
  }

  .empty-state {
    font-size: 12px;
    color: var(--muted);
    text-align: center;
    padding: 10px 0;
  }

  .foot {
    text-align: center;
    font-size: 11px;
    color: var(--muted);
  }

  @media (prefers-reduced-motion: reduce) {
    .anim-float, .anim-pulse, .emoji-btn.active, .tag, .spinner {
      animation: none;
    }
  }
</style>
</head>
<body>
<main class="app">
  <section class="card">
    <div class="top">
      <div class="brand">
        <div class="logo-box anim-float" aria-hidden="true">
          <svg class="ico" viewBox="0 0 24 24">
            <path d="M12 2c2.8 3.2 6 6.2 6 10.5a6 6 0 1 1-12 0c0-2.4 1.3-4.5 3-6.5-.2 1.8.8 3.2 2.2 3.2 1.2 0 1.8-1.4.8-7.2z"/>
          </svg>
        </div>
        <div>
          <div class="brand-title">Renclouds Tools</div>
          <div class="brand-sub">Channel React • Max 5 Emoji</div>
        </div>
      </div>

      <div class="quota-pill" id="quotaPill" title="Sisa kuota harian (reset 00:00 WITA)">
        <span class="anim-pulse" aria-hidden="true">
          <svg class="ico ico-sm" viewBox="0 0 24 24">
            <path d="M13 2 3 14h9l-1 8 10-12h-9l1-8z"/>
          </svg>
        </span>
        <span id="quotaText">Kuota: <strong>2/2</strong></span>
      </div>
    </div>

    <div class="field-label">
      <span class="left">
        <svg class="ico ico-sm" viewBox="0 0 24 24" aria-hidden="true">
          <path d="M10 13a5 5 0 0 0 7.54.54l3-3a5 5 0 0 0-7.07-7.07l-1.72 1.71"/>
          <path d="M14 11a5 5 0 0 0-7.54-.54l-3 3a5 5 0 0 0 7.07 7.07l1.71-1.71"/>
        </svg>
        Link Channel WhatsApp
      </span>
      <button type="button" class="mini-btn" id="pasteBtn">
        <svg class="ico ico-sm" viewBox="0 0 24 24" aria-hidden="true">
          <rect x="8" y="2" width="8" height="4" rx="1"/>
          <path d="M16 4h2a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h2"/>
        </svg>
        Tempel
      </button>
    </div>
    <input id="link" class="input" type="url" inputmode="url" autocomplete="off" placeholder="https://whatsapp.com/channel/xxxxx/185">

    <div class="field-label">
      <span class="left">
        <svg class="ico ico-sm" viewBox="0 0 24 24" aria-hidden="true">
          <circle cx="12" cy="12" r="10"/>
          <path d="M8 14s1.5 2 4 2 4-2 4-2"/>
          <line x1="9" y1="9" x2="9.01" y2="9"/>
          <line x1="15" y1="9" x2="15.01" y2="9"/>
        </svg>
        Pilih Emoji (<span id="countLabel">0</span>/5)
      </span>
    </div>

    <div class="presets">
      <button type="button" class="preset-chip" data-preset="🔥,⚡,💯,🗿,✨">🔥 Hype Pack</button>
      <button type="button" class="preset-chip" data-preset="😂,😹,🗿,😎,🥳">😂 Fun Pack</button>
      <button type="button" class="preset-chip" data-preset="❤️,🥰,✨,👍,🔥">❤️ Love Pack</button>
    </div>

    <div class="emoji-grid" id="emojiGrid" style="margin-top:10px;"></div>

    <div class="selected-bar">
      <div class="selected-list" id="selected"></div>
      <button type="button" class="clear-link" id="clearBtn">Reset</button>
    </div>

    <button class="submit-btn" id="sendBtn" type="button">
      <svg class="ico" viewBox="0 0 24 24" aria-hidden="true">
        <path d="m22 2-7 20-4-9-9-4 20-7z"/>
        <path d="M22 2 11 13"/>
      </svg>
      Kirim React
    </button>

    <div class="result" id="result" role="status" aria-live="polite"></div>
  </section>

  <section class="card">
    <div class="sec-head">
      <div class="sec-title">
        <svg class="ico ico-sm" viewBox="0 0 24 24" aria-hidden="true">
          <circle cx="12" cy="12" r="9"/>
          <path d="M12 7v5l3 2"/>
        </svg>
        Riwayat Lokal
      </div>
      <button type="button" class="mini-btn" id="clearHistoryBtn">Hapus</button>
    </div>
    <div class="history-list" id="historyList"></div>
  </section>

  <footer class="foot">
    Renclouds Tools • Limit 2 react / hari per IP • Reset 00:00 WITA
  </footer>
</main>

<script>
const EMOJIS = ["🔥","❤️","😂","😹","🗿","👍","⚡","✨","💯","😎","🥰","🥳"];
const MAX = 5;
const HISTORY_KEY = "renclouds_rch_history_v1";

let picked = [];

const grid = document.getElementById("emojiGrid");
const selectedBox = document.getElementById("selected");
const countLabel = document.getElementById("countLabel");
const resultBox = document.getElementById("result");
const sendBtn = document.getElementById("sendBtn");
const linkInput = document.getElementById("link");
const quotaText = document.getElementById("quotaText");
const historyList = document.getElementById("historyList");

const btnMap = new Map();

EMOJIS.forEach(emoji => {
  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "emoji-btn";
  btn.textContent = emoji;
  btn.setAttribute("aria-label", "Emoji " + emoji);
  btn.onclick = () => toggleEmoji(emoji);
  grid.appendChild(btn);
  btnMap.set(emoji, btn);
});

function syncButtons() {
  btnMap.forEach((btn, emoji) => {
    btn.classList.toggle("active", picked.includes(emoji));
  });
  countLabel.textContent = String(picked.length);
  selectedBox.innerHTML = picked.length
    ? picked.map(e => `<span class="tag">${e}</span>`).join("")
    : `<span style="color:var(--muted)">Belum ada emoji dipilih</span>`;
}

function toggleEmoji(emoji) {
  if (picked.includes(emoji)) {
    picked = picked.filter(x => x !== emoji);
  } else {
    if (picked.length >= MAX) {
      showResult(false, "Batas maksimal 5 emoji per pengiriman.");
      return;
    }
    picked.push(emoji);
  }
  syncButtons();
}

document.querySelectorAll(".preset-chip").forEach(chip => {
  chip.onclick = () => {
    const items = chip.dataset.preset.split(",").filter(Boolean).slice(0, MAX);
    picked = items;
    syncButtons();
  };
});

document.getElementById("clearBtn").onclick = () => {
  picked = [];
  syncButtons();
};

document.getElementById("pasteBtn").onclick = async () => {
  try {
    const text = await navigator.clipboard.readText();
    if (text) {
      linkInput.value = text.trim();
      linkInput.focus();
    }
  } catch {
    showResult(false, "Izin clipboard ditolak browser. Tempel manual pada kolom link.");
  }
};

function showResult(ok, message, rawObj = null) {
  resultBox.className = "result " + (ok ? "ok" : "bad");
  const icon = ok
    ? `<svg class="ico ico-sm" style="color:var(--ok)" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg>`
    : `<svg class="ico ico-sm" style="color:var(--bad)" viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="m15 9-6 6M9 9l6 6"/></svg>`;
  const pre = rawObj ? `<pre>${escapeHtml(JSON.stringify(rawObj, null, 2))}</pre>` : "";
  resultBox.innerHTML = `<div class="result-head">${icon}<span>${escapeHtml(message)}</span></div>${pre}`;
}

function escapeHtml(s) {
  return String(s).replace(/[&<>"']/g, c => ({
    "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;"
  }[c]));
}

function updateQuotaUI(quota) {
  if (!quota || typeof quota.remaining !== "number" || typeof quota.limit !== "number") return;
  quotaText.innerHTML = `Kuota: <strong>${quota.remaining}/${quota.limit}</strong>`;
}

async function fetchQuota() {
  try {
    const res = await fetch("/api/quota", { cache: "no-store" });
    const data = await res.json();
    if (data && data.status) updateQuotaUI(data);
  } catch {}
}

function loadHistory() {
  try {
    return JSON.parse(localStorage.getItem(HISTORY_KEY) || "[]");
  } catch {
    return [];
  }
}

function saveHistory(entry) {
  const list = loadHistory();
  list.unshift(entry);
  localStorage.setItem(HISTORY_KEY, JSON.stringify(list.slice(0, 6)));
  renderHistory();
}

function renderHistory() {
  const list = loadHistory();
  if (!list.length) {
    historyList.innerHTML = `<div class="empty-state">Belum ada riwayat pengiriman di perangkat ini.</div>`;
    return;
  }
  historyList.innerHTML = "";
  list.forEach(item => {
    const row = document.createElement("div");
    row.className = "history-item";
    row.innerHTML = `
      <div class="history-meta">
        <div class="history-url">${escapeHtml(item.link)}</div>
        <div class="history-sub">${escapeHtml(item.emojis.join(" "))} • ${escapeHtml(item.time)}</div>
      </div>
      <span style="font-size:11px;color:#a895ff;font-weight:600;">Pakai</span>
    `;
    row.onclick = () => {
      linkInput.value = item.link;
      picked = item.emojis.slice(0, MAX);
      syncButtons();
      window.scrollTo({ top: 0, behavior: "smooth" });
    };
    historyList.appendChild(row);
  });
}

document.getElementById("clearHistoryBtn").onclick = () => {
  localStorage.removeItem(HISTORY_KEY);
  renderHistory();
};

sendBtn.onclick = async () => {
  const link = linkInput.value.trim();
  if (!link) return showResult(false, "Link channel WhatsApp wajib diisi.");
  if (!picked.length) return showResult(false, "Pilih minimal 1 emoji.");

  sendBtn.disabled = true;
  const prevHtml = sendBtn.innerHTML;
  sendBtn.innerHTML = `<span class="spinner"></span> Mengirim...`;

  try {
    const res = await fetch("/api/react", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ link, emojis: picked })
    });
    const data = await res.json();
    if (data && data.quota) updateQuotaUI(data.quota);

    if (data && data.status) {
      const r = data.result || {};
      const total = r.sukses ?? r.total ?? "OK";
      showResult(true, `Berhasil mengirim react (${total}) • ${picked.join(" ")}`, data);
      saveHistory({
        link,
        emojis: [...picked],
        time: new Date().toLocaleTimeString("id-ID", { hour: "2-digit", minute: "2-digit" })
      });
    } else {
      showResult(false, (data && data.message) || "Gagal mengirim react.", data);
    }
  } catch (err) {
    showResult(false, "Kesalahan jaringan: " + err.message);
  } finally {
    sendBtn.disabled = false;
    sendBtn.innerHTML = prevHtml;
  }
};

syncButtons();
renderHistory();
fetchQuota();
</script>
</body>
</html>
EOF

# ---------- NGINX CONFIG ----------
cat > "/etc/nginx/sites-available/$DOMAIN" <<EOF
server {
    listen 80;
    server_name $DOMAIN;

    root $WEBROOT;
    index index.html;

    location / {
        try_files \$uri \$uri/ /index.html;
    }

    location /api/ {
        proxy_pass http://127.0.0.1:$PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
EOF

ln -sf "/etc/nginx/sites-available/$DOMAIN" "/etc/nginx/sites-enabled/$DOMAIN"
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl reload nginx

# ---------- AUTO HTTPS (Let's Encrypt) ----------
log "Memasang SSL Let's Encrypt..."
certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos -m "$EMAIL" --redirect

systemctl reload nginx

ok "=========================================="
ok " RENCLOUDS TOOLS BERHASIL DIINSTALL!"
ok " URL   : https://$DOMAIN"
ok " API   : https://$DOMAIN/api/react"
ok " QUOTA : https://$DOMAIN/api/quota"
ok " Limit : $DAILY_LIMIT react/hari per IP (reset 00:00 WITA)"
ok "=========================================="
