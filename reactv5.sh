#!/usr/bin/env bash
# ============================================================
#  AUTO INSTALL RENCLOUDS TOOLS + AUTO HTTPS + RCH REACTION API
#  Landing Page + Auth + User Inbox + Admin Panel + Multi Tools
#  Emoji max 5 | Limit 2 react/hari | Reset 00:00 WIB
#  Creator: Ren Clouds
# ============================================================
set -euo pipefail

RED='\033[1;31m'; GRN='\033[1;32m'; YEL='\033[1;33m'
CYN='\033[1;36m'; NC='\033[0m'

log()  { echo -e "${CYN}[*]${NC} $1"; }
ok()   { echo -e "${GRN}[✓]${NC} $1"; }
warn() { echo -e "${YEL}[!]${NC} $1"; }
err()  { echo -e "${RED}[✗]${NC} $1"; }

if [[ $EUID -ne 0 ]]; then
  err "Jalankan sebagai root: sudo bash $0"
  exit 1
fi

read -rp "Masukkan domain (contoh: tools.domainmu.com): " DOMAIN
read -rp "Masukkan email untuk Let's Encrypt: " EMAIL
read -rp "Masukkan API Key (kosongkan jika free): " APIKEY
read -rp "Masukkan username Admin (default: admin): " ADMIN_USER
read -rp "Masukkan password Admin (default: RenClouds#2026): " ADMIN_PASS

APIKEY="${APIKEY:-}"
ADMIN_USER="${ADMIN_USER:-admin}"
ADMIN_PASS="${ADMIN_PASS:-RenClouds#2026}"

if [[ -z "$DOMAIN" || -z "$EMAIL" ]]; then
  err "Domain dan email wajib diisi!"
  exit 1
fi

WEBROOT="/var/www/$DOMAIN"
APIDIR="/opt/rch-api"
PORT=8080
DAILY_LIMIT=2

# ---------- CEK PORT 8080 (wings dll) ----------
if ss -tlnp 2>/dev/null | grep -q ":8080 "; then
  warn "Port 8080 sudah dipakai proses lain. Pindah ke 8787..."
  PORT=8787
fi

log "Update package & install dependensi..."
apt-get update -y
apt-get install -y nginx certbot python3-certbot-nginx curl jq nodejs npm

# Pastikan Node >= 18
NODE_VER=$(node -v 2>/dev/null | sed 's/v//' | cut -d. -f1 || echo 0)
if [[ "$NODE_VER" -lt 18 ]]; then
  warn "Node.js v$NODE_VER terdeteksi, butuh >= 18. Update via NodeSource..."
  curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
  apt-get remove -y libnode-dev libnode72 nodejs 2>/dev/null || true
  apt-get install -y nodejs
fi
ok "Node.js: $(node -v)"

mkdir -p "$WEBROOT" "$APIDIR"

# ============================================================
#  BACKEND PROXY (Node.js) - Kuota Harian WIB & Proxy API
# ============================================================
cat > "$APIDIR/server.js" <<'EOF'
const http = require('http');
const { URL } = require('url');

const API_BASE = "https://api-cloud.my.id/tools/rchv2";
const APIKEY = process.env.APIKEY || "";
const DAILY_LIMIT = Number(process.env.DAILY_LIMIT || 2);

const daily = new Map();
const bonusQuota = new Map();
const WIB_OFFSET = 7 * 3600 * 1000;

function todayKey() {
  const d = new Date(Date.now() + WIB_OFFSET);
  return `${d.getUTCFullYear()}-${String(d.getUTCMonth() + 1).padStart(2, '0')}-${String(d.getUTCDate()).padStart(2, '0')}`;
}

function getClientIp(req) {
  const xff = req.headers['x-forwarded-for'];
  if (typeof xff === 'string' && xff.trim()) return xff.split(',')[0].trim();
  return (req.socket && req.socket.remoteAddress) ? req.socket.remoteAddress.trim() : 'unknown';
}

function quotaKey(req, username) {
  const cleanUser = typeof username === 'string' && username.trim() ? username.trim().toLowerCase() : getClientIp(req);
  return `${cleanUser}|${todayKey()}`;
}

function getEffectiveLimit(req, username) {
  const k = quotaKey(req, username);
  const extra = Number(bonusQuota.get(k) || 0);
  return Math.max(0, DAILY_LIMIT + extra);
}

function getCount(req, username) {
  return Number(daily.get(quotaKey(req, username)) || 0);
}

function incCount(req, username) {
  const k = quotaKey(req, username);
  daily.set(k, getCount(req, username) + 1);
}

function isValidChannelLink(link) {
  try {
    const parsed = new URL(link);
    return parsed.protocol === 'https:' && /(^|\.)whatsapp\.com$/i.test(parsed.hostname) && parsed.pathname.includes('/channel/');
  } catch { return false; }
}

function buildQuotaPayload(req, username) {
  const limit = getEffectiveLimit(req, username);
  const used = getCount(req, username);
  return {
    limit,
    used,
    remaining: Math.max(0, limit - used),
    reset: '00:00 WIB'
  };
}

const server = http.createServer(async (req, res) => {
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Methods', 'GET,POST,OPTIONS');
  res.setHeader('Access-Control-Allow-Headers', 'Content-Type');
  if (req.method === 'OPTIONS') { res.writeHead(204); return res.end(); }

  const u = new URL(req.url, `http://${req.headers.host || 'localhost'}`);

  if (u.pathname === '/api/quota' && req.method === 'GET') {
    const username = u.searchParams.get('user') || '';
    const q = buildQuotaPayload(req, username);
    res.writeHead(200, { 'Content-Type': 'application/json' });
    return res.end(JSON.stringify({ status: true, ...q }));
  }

  if (u.pathname === '/api/admin/add-limit' && req.method === 'POST') {
    let body = '';
    req.on('data', chunk => { body += chunk; if (body.length > 16384) req.destroy(); });
    req.on('end', () => {
      try {
        const parsed = JSON.parse(body || '{}');
        const target = String(parsed.username || '').trim().toLowerCase();
        const add = Number(parsed.add || 0);
        if (!target || !Number.isFinite(add) || add === 0) {
          res.writeHead(400, { 'Content-Type': 'application/json' });
          return res.end(JSON.stringify({ status: false, message: 'Username dan nilai limit tidak valid.' }));
        }
        const k = `${target}|${todayKey()}`;
        const nextBonus = Math.max(-DAILY_LIMIT, Number(bonusQuota.get(k) || 0) + add);
        bonusQuota.set(k, nextBonus);
        res.writeHead(200, { 'Content-Type': 'application/json' });
        return res.end(JSON.stringify({ status: true, username: target, newLimit: Math.max(0, DAILY_LIMIT + nextBonus) }));
      } catch (e) {
        res.writeHead(500, { 'Content-Type': 'application/json' });
        return res.end(JSON.stringify({ status: false, message: e.message }));
      }
    });
    return;
  }

  if (u.pathname === '/api/react' && req.method === 'POST') {
    let body = '';
    req.on('data', chunk => { body += chunk; if (body.length > 65536) req.destroy(); });
    req.on('end', async () => {
      try {
        const parsed = JSON.parse(body || '{}');
        const link = typeof parsed.link === 'string' ? parsed.link.trim() : '';
        const username = typeof parsed.username === 'string' ? parsed.username.trim() : '';
        let emojis = Array.isArray(parsed.emojis) ? parsed.emojis : [];
        emojis = [...new Set(emojis.filter(e => typeof e === 'string' && e.trim()).map(e => e.trim()))].slice(0, 5);

        if (!link || !isValidChannelLink(link)) {
          res.writeHead(400, { 'Content-Type': 'application/json' });
          return res.end(JSON.stringify({ status: false, message: "Masukkan link channel WhatsApp yang valid" }));
        }
        if (emojis.length === 0) {
          res.writeHead(400, { 'Content-Type': 'application/json' });
          return res.end(JSON.stringify({ status: false, message: "Pilih minimal 1 emoji (maksimal 5)." }));
        }

        const qBefore = buildQuotaPayload(req, username);
        if (qBefore.remaining <= 0) {
          res.writeHead(429, { 'Content-Type': 'application/json' });
          return res.end(JSON.stringify({
            status: false,
            message: `Limit ${qBefore.limit} react/hari habis. Reset pukul 00:00 WIB.`,
            quota: qBefore
          }));
        }

        const emojiParam = encodeURIComponent(emojis.join(','));
        const apiUrl = `${API_BASE}?link=${encodeURIComponent(link)}&emoji=${emojiParam}${APIKEY ? '&apikey=' + encodeURIComponent(APIKEY) : ''}`;

        const r = await fetch(apiUrl, { signal: AbortSignal.timeout(15000) });
        const text = await r.text();
        let data;
        try { data = JSON.parse(text); }
        catch { data = { status: false, message: "Respons API bukan JSON valid", raw: text.slice(0, 300) }; }

        if (data && data.status) incCount(req, username);

        const qAfter = buildQuotaPayload(req, username);
        res.writeHead(r.ok ? 200 : r.status, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({
          ...data,
          quota: qAfter
        }));
      } catch (e) {
        res.writeHead(500, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ status: false, message: "Server error: " + e.message }));
      }
    });
    return;
  }

  res.writeHead(200, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify({ status: true, service: "renclouds-rch-proxy", timezone: "WIB" }));
});

const listenPort = Number(process.env.PORT || 8080);
server.listen(listenPort, '127.0.0.1', () => {
  console.log("Renclouds RCH proxy running on 127.0.0.1:" + listenPort);
});
EOF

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
#  FRONTEND HTML5 - LANDING + INBOX + ADMIN + MULTI TOOLS
# ============================================================
cat > "$WEBROOT/index.html" <<EOF
<!DOCTYPE html>
<html lang="id">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover">
<meta name="theme-color" content="#0b0f1c">
<title>Renclouds Tools • Auto React & Control Panel</title>
<style>
  :root {
    --bg: #0b0f1c;
    --surface: rgba(20, 27, 46, .88);
    --surface-2: rgba(30, 40, 68, .85);
    --border: rgba(255,255,255,.11);
    --text: #f5f7ff;
    --muted: #9aa6c2;
    --primary: #7c5cff;
    --primary-2: #ff4fa3;
    --ok: #22c55e;
    --warn: #f59e0b;
    --bad: #ef4444;
    --radius: 18px;
  }
  * { margin:0; padding:0; box-sizing:border-box; -webkit-tap-highlight-color:transparent; }
  html, body {
    min-height:100dvh; background:var(--bg); color:var(--text);
    font-family: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
    line-height:1.45;
  }
  body {
    display:flex; justify-content:center; padding:14px;
    background-image:
      radial-gradient(circle at 20% -5%, rgba(124,92,255,.26), transparent 48%),
      radial-gradient(circle at 85% 5%, rgba(255,79,163,.16), transparent 45%);
  }
  .app { width:100%; max-width:540px; display:flex; flex-direction:column; gap:14px; }

  @keyframes iconFloat { 0%,100% { transform:translateY(0); } 50% { transform:translateY(-2px); } }
  @keyframes iconPop { 0%{transform:scale(.88)} 60%{transform:scale(1.12)} 100%{transform:scale(1)} }
  @keyframes iconPulse { 0%,100%{transform:scale(1);opacity:1} 50%{transform:scale(1.08);opacity:.82} }
  @keyframes spin { to { transform:rotate(360deg); } }
  @keyframes fadeUp { from{opacity:0;transform:translateY(8px)} to{opacity:1;transform:translateY(0)} }

  .anim-float { display:inline-flex; animation:iconFloat 2.8s ease-in-out infinite; }
  .anim-pulse { display:inline-flex; animation:iconPulse 2.2s ease-in-out infinite; }
  .ico { width:18px; height:18px; flex:none; stroke:currentColor; fill:none; stroke-width:2; stroke-linecap:round; stroke-linejoin:round; }
  .ico-sm { width:15px; height:15px; }
  .ico-lg { width:22px; height:22px; }

  .card {
    background:var(--surface); backdrop-filter:blur(14px);
    border:1px solid var(--border); border-radius:var(--radius); padding:18px;
    animation:fadeUp .35s ease both;
  }
  .top { display:flex; align-items:center; justify-content:space-between; gap:12px; }
  .brand { display:flex; align-items:center; gap:12px; }
  .logo-box {
    width:46px; height:46px; border-radius:14px; display:grid; place-items:center;
    background:linear-gradient(135deg,var(--primary),var(--primary-2)); color:#fff; flex:none;
  }
  .brand-title { font-size:17px; font-weight:800; letter-spacing:-.01em; }
  .brand-sub { font-size:12px; color:var(--muted); }

  .btn {
    display:inline-flex; align-items:center; justify-content:center; gap:8px;
    min-height:44px; padding:10px 16px; border-radius:13px; border:none;
    background:linear-gradient(135deg,var(--primary),var(--primary-2));
    color:#fff; font-size:13.5px; font-weight:700; cursor:pointer;
    transition:transform .15s ease, opacity .15s ease;
  }
  .btn:active:not(:disabled) { transform:scale(.98); }
  .btn:disabled { opacity:.55; cursor:not-allowed; }
  .btn-ghost { background:var(--surface-2); color:var(--text); border:1px solid var(--border); }
  .btn-danger { background:rgba(239,68,68,.16); color:#fca5a5; border:1px solid rgba(239,68,68,.38); }
  .btn-ok { background:rgba(34,197,94,.16); color:#86efac; border:1px solid rgba(34,197,94,.38); }
  .btn-sm { min-height:34px; padding:6px 11px; font-size:12px; border-radius:10px; }

  /* ============ LANDING PAGE ============ */
  #landing { display:flex; flex-direction:column; gap:14px; }
  .landing-hero { text-align:center; padding:24px 18px; }
  .badge {
    display:inline-flex; align-items:center; gap:6px; padding:6px 12px; border-radius:999px;
    background:rgba(124,92,255,.18); border:1px solid rgba(124,92,255,.35);
    color:#c8bcff; font-size:12px; font-weight:600; margin-bottom:14px;
  }
  .landing-hero h1 { font-size:clamp(23px,6vw,31px); font-weight:800; line-height:1.16; margin-bottom:10px; }
  .grad {
    background:linear-gradient(135deg,#a78bfa,var(--primary-2));
    -webkit-background-clip:text; background-clip:text; color:transparent;
  }
  .landing-hero p { color:var(--muted); font-size:13.5px; margin-bottom:18px; }
  .landing-cta { display:flex; gap:10px; justify-content:center; flex-wrap:wrap; }

  .section-title {
    display:flex; align-items:center; gap:8px;
    font-size:14.5px; font-weight:700; margin-bottom:12px;
  }
  .dot { width:8px; height:8px; border-radius:50%; background:linear-gradient(135deg,var(--primary),var(--primary-2)); flex:none; }

  .stats { display:grid; grid-template-columns:repeat(3,1fr); gap:8px; }
  .stat-item { text-align:center; padding:12px 6px; background:var(--surface-2); border:1px solid var(--border); border-radius:13px; }
  .stat-num { font-size:19px; font-weight:800; color:#c4b5fd; }
  .stat-label { font-size:11px; color:var(--muted); margin-top:2px; }

  .feature-grid { display:grid; grid-template-columns:1fr 1fr; gap:10px; }
  .feature-item {
    background:var(--surface-2); border:1px solid var(--border); border-radius:14px; padding:14px;
    display:flex; flex-direction:column; gap:7px;
  }
  .feature-ico {
    width:36px; height:36px; border-radius:10px; display:grid; place-items:center;
    background:rgba(124,92,255,.2); color:#c4b5fd;
  }
  .feature-title { font-size:13px; font-weight:700; }
  .feature-desc { font-size:12px; color:var(--muted); line-height:1.5; }

  .trust-list { display:flex; flex-direction:column; gap:8px; }
  .trust-item {
    display:flex; gap:10px; align-items:flex-start; padding:11px 12px; border-radius:12px;
    background:var(--surface-2); border:1px solid var(--border); font-size:12.5px; color:var(--muted);
  }
  .chk {
    width:22px; height:22px; border-radius:7px; display:grid; place-items:center;
    background:rgba(34,197,94,.16); color:var(--ok); flex:none; margin-top:1px;
  }

  .faq-item { background:var(--surface-2); border:1px solid var(--border); border-radius:13px; margin-bottom:8px; overflow:hidden; }
  .faq-q {
    width:100%; text-align:left; background:transparent; border:none; color:var(--text);
    padding:13px 14px; font-size:13px; font-weight:600; cursor:pointer;
    display:flex; align-items:center; justify-content:space-between; gap:10px;
  }
  .faq-q .arrow { transition:transform .25s ease; color:var(--muted); }
  .faq-item.open .faq-q .arrow { transform:rotate(180deg); }
  .faq-a {
    max-height:0; overflow:hidden; transition:max-height .3s ease;
    padding:0 14px; color:var(--muted); font-size:12.5px; line-height:1.6;
  }
  .faq-item.open .faq-a { max-height:200px; padding-bottom:13px; }

  /* ============ DASHBOARD ============ */
  #dashboard { display:none; flex-direction:column; gap:14px; }
  .user-bar {
    display:flex; align-items:center; justify-content:space-between; gap:10px;
    padding:12px 15px; background:var(--surface); border:1px solid var(--border); border-radius:16px;
  }
  .user-info { display:flex; align-items:center; gap:10px; min-width:0; }
  .user-avatar {
    width:38px; height:38px; border-radius:12px; display:grid; place-items:center;
    background:linear-gradient(135deg,var(--primary),var(--primary-2)); color:#fff; font-weight:800; flex:none;
  }
  .user-name { font-size:13.5px; font-weight:700; }
  .user-role { font-size:11px; color:var(--muted); }
  .bar-actions { display:flex; align-items:center; gap:7px; flex-wrap:wrap; }

  .tools-grid { display:grid; grid-template-columns:1fr 1fr; gap:10px; }
  .tool-card {
    position:relative; background:var(--surface-2); border:1px solid var(--border); border-radius:14px;
    padding:14px; cursor:pointer; transition:transform .15s ease, border-color .15s ease;
  }
  .tool-card:active { transform:scale(.98); }
  .tool-card:hover, .tool-card.active-tool { border-color:var(--primary); }
  .tool-ico {
    width:38px; height:38px; border-radius:11px; display:grid; place-items:center;
    background:rgba(124,92,255,.2); color:#c4b5fd; margin-bottom:9px;
  }
  .tool-title { font-size:13.5px; font-weight:700; margin-bottom:2px; }
  .tool-desc { font-size:11.5px; color:var(--muted); line-height:1.4; }
  .unread-dot {
    position:absolute; top:12px; right:12px; padding:2px 7px; border-radius:999px;
    background:var(--primary-2); color:#fff; font-size:10.5px; font-weight:700;
  }

  .quota-pill {
    display:inline-flex; align-items:center; gap:6px; padding:7px 11px; border-radius:999px;
    background:var(--surface-2); border:1px solid var(--border); font-size:12px; font-weight:600; white-space:nowrap;
  }
  .quota-pill strong { color:#c4b5fd; }

  .field-label { display:flex; align-items:center; justify-content:space-between; gap:8px; font-size:13px; font-weight:600; margin:13px 0 7px; }
  .field-label span.left { display:inline-flex; align-items:center; gap:6px; }
  .input {
    width:100%; min-height:43px; padding:10px 13px; border-radius:12px;
    border:1px solid var(--border); background:var(--surface-2); color:var(--text);
    font-size:13.5px; outline:none; transition:border-color .16s ease;
  }
  .input:focus { border-color:var(--primary); }
  textarea.input { min-height:84px; resize:vertical; }

  .presets { display:flex; flex-wrap:wrap; gap:6px; margin-top:8px; }
  .preset-chip {
    min-height:32px; padding:4px 10px; border-radius:999px;
    border:1px solid var(--border); background:transparent; color:var(--muted); font-size:12px; cursor:pointer;
  }
  .preset-chip:hover { color:var(--text); background:var(--surface-2); }

  .emoji-grid { display:grid; grid-template-columns:repeat(6,1fr); gap:7px; margin-top:8px; }
  .emoji-btn {
    min-height:43px; border-radius:12px; border:1px solid var(--border); background:var(--surface-2);
    font-size:18px; display:grid; place-items:center; cursor:pointer; transition:transform .15s ease, border-color .15s ease;
  }
  .emoji-btn.active { background:rgba(124,92,255,.24); border-color:var(--primary); animation:iconPop .2s ease; }

  .selected-bar {
    margin-top:10px; min-height:36px; padding:6px 10px; border-radius:12px;
    background:var(--surface-2); border:1px dashed var(--border);
    display:flex; align-items:center; justify-content:space-between; gap:8px; font-size:12px;
  }
  .selected-list { display:flex; flex-wrap:wrap; align-items:center; gap:5px; }
  .tag { padding:2px 8px; border-radius:8px; background:rgba(124,92,255,.25); font-size:14px; }
  .clear-link { background:none; border:none; color:var(--muted); font-size:12px; cursor:pointer; padding:4px; }

  .submit-btn {
    width:100%; min-height:46px; margin-top:14px; border:none; border-radius:14px;
    background:linear-gradient(135deg,var(--primary),var(--primary-2));
    color:#fff; font-size:14.5px; font-weight:700;
    display:flex; align-items:center; justify-content:center; gap:8px; cursor:pointer;
  }
  .submit-btn:disabled { opacity:.55; cursor:not-allowed; }
  .spinner { width:17px; height:17px; border:2.5px solid rgba(255,255,255,.35); border-top-color:#fff; border-radius:50%; animation:spin .75s linear infinite; }

  .result { display:none; margin-top:12px; padding:12px; border-radius:13px; border:1px solid var(--border); background:var(--surface-2); font-size:12.5px; }
  .result.ok { display:block; border-color:rgba(34,197,94,.45); background:rgba(34,197,94,.1); }
  .result.bad { display:block; border-color:rgba(239,68,68,.45); background:rgba(239,68,68,.1); }
  .result pre { margin-top:8px; padding:8px; border-radius:9px; background:rgba(0,0,0,.3); font-size:11px; white-space:pre-wrap; word-break:break-word; color:var(--muted); }

  .mail-list, .user-list, .history-list { display:flex; flex-direction:column; gap:8px; }
  .mail-item {
    padding:12px; border-radius:13px; background:var(--surface-2); border:1px solid var(--border); cursor:pointer;
  }
  .mail-item.unread { border-color:rgba(124,92,255,.6); background:rgba(124,92,255,.11); }
  .mail-top { display:flex; justify-content:space-between; align-items:center; gap:8px; }
  .mail-title { font-size:13px; font-weight:700; }
  .mail-time { font-size:11px; color:var(--muted); }
  .mail-body { font-size:12px; color:var(--muted); margin-top:6px; white-space:pre-line; }

  .user-row {
    display:flex; align-items:center; justify-content:space-between; gap:8px; flex-wrap:wrap;
    padding:11px 12px; border-radius:12px; background:var(--surface-2); border:1px solid var(--border); font-size:12.5px;
  }
  .pill-ban { padding:2px 7px; border-radius:999px; font-size:10.5px; font-weight:700; background:rgba(239,68,68,.2); color:#fca5a5; }
  .pill-ok { padding:2px 7px; border-radius:999px; font-size:10.5px; font-weight:700; background:rgba(34,197,94,.2); color:#86efac; }

  .history-item {
    display:flex; align-items:center; justify-content:space-between; gap:10px;
    padding:10px 12px; border-radius:12px; background:var(--surface-2); border:1px solid var(--border); font-size:12px; cursor:pointer;
  }
  .empty-state { font-size:12px; color:var(--muted); text-align:center; padding:12px 0; }
  .foot { text-align:center; font-size:11px; color:var(--muted); }

  /* ============ AUTH MODAL ============ */
  .auth-backdrop {
    position:fixed; inset:0; z-index:1000; display:none; align-items:center; justify-content:center; padding:18px;
    background:rgba(0,0,0,.72); backdrop-filter:blur(6px);
  }
  .auth-backdrop.show { display:flex; animation:fadeUp .2s ease; }
  .auth-box { position:relative; width:100%; max-width:400px; background:#141b2e; border:1px solid var(--border); border-radius:20px; padding:22px; }
  .auth-close { position:absolute; top:14px; right:14px; background:none; border:none; color:var(--muted); font-size:18px; cursor:pointer; }
  .auth-tabs { display:flex; gap:6px; margin:12px 0; }
  .auth-tab { flex:1; min-height:38px; border-radius:10px; border:1px solid var(--border); background:transparent; color:var(--muted); font-size:12.5px; font-weight:600; cursor:pointer; }
  .auth-tab.active { background:rgba(124,92,255,.22); border-color:var(--primary); color:var(--text); }
  .auth-field { margin-bottom:10px; }
  .auth-field label { display:block; font-size:12px; color:var(--muted); margin-bottom:4px; }
  .auth-msg { margin-top:10px; font-size:12px; padding:9px 11px; border-radius:10px; display:none; }
  .auth-msg.show { display:block; }
  .auth-msg.bad { background:rgba(239,68,68,.15); border:1px solid rgba(239,68,68,.4); color:#fca5a5; }
  .auth-msg.ok { background:rgba(34,197,94,.15); border:1px solid rgba(34,197,94,.4); color:#86efac; }

  /* ============ MODAL SUKSES/GAGAL ============ */
  .rc-modal {
    position:fixed; inset:0; z-index:999999; display:none; align-items:center; justify-content:center; padding:20px;
    background:rgba(0,0,0,.68); backdrop-filter:blur(5px);
  }
  .rc-modal.show { display:flex; }
  .rc-box {
    width:100%; max-width:420px; background:#ffffff; border-radius:16px;
    padding:36px 24px 28px; text-align:center; color:#334155;
  }
  .rc-icon { width:96px; height:96px; margin:0 auto 18px; }
  .rc-icon circle { fill:none; stroke-width:5; }
  .rc-icon path { fill:none; stroke-width:6; stroke-linecap:round; stroke-linejoin:round; }
  .rc-success circle { stroke:#dcfce7; }
  .rc-success path { stroke:#22c55e; }
  .rc-failed circle { stroke:#fee2e2; }
  .rc-failed path { stroke:#ef4444; }
  .rc-title { font-size:26px; font-weight:800; margin-bottom:8px; color:#0f172a; }
  .rc-message { color:#64748b; font-size:15px; line-height:1.5; margin-bottom:22px; }
  .rc-ok {
    min-width:120px; min-height:46px; padding:0 24px; border:0; border-radius:12px;
    background:linear-gradient(135deg,#7c5cff,#ff4fa3); color:#fff; font-size:16px; font-weight:700; cursor:pointer;
  }
</style>
</head>
<body>
<div class="app">

  <!-- ================= LANDING PAGE ================= -->
  <div id="landing">
    <section class="card landing-hero">
      <div class="badge">
        <span class="anim-pulse">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M13 2 3 14h9l-1 8 10-12h-9l1-8z"/></svg>
        </span>
        Renclouds Tools • Reset 00:00 WIB
      </div>
      <h1>Auto React Channel <span class="grad">WhatsApp</span> Instan</h1>
      <p>Kirim reaction ke channel WhatsApp publik dengan cepat, dilengkapi inbox info admin, riwayat lokal, dan panel kontrol.</p>
      <div class="landing-cta">
        <button class="btn" id="openLogin">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M15 3h4a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2h-4"/><path d="m10 17 5-5-5-5"/><path d="M15 12H3"/></svg>
          Masuk Akun
        </button>
        <button class="btn btn-ghost" id="openRegister">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2"/><circle cx="9" cy="7" r="4"/><path d="M19 8v6M22 11h-6"/></svg>
          Daftar Gratis
        </button>
      </div>
    </section>

    <section class="card">
      <div class="stats">
        <div class="stat-item"><div class="stat-num">5 Max</div><div class="stat-label">Emoji / Kirim</div></div>
        <div class="stat-item"><div class="stat-num">00:00</div><div class="stat-label">Reset WIB</div></div>
        <div class="stat-item"><div class="stat-num">24/7</div><div class="stat-label">Layanan Aktif</div></div>
      </div>
    </section>

    <section class="card">
      <div class="section-title"><span class="dot"></span> Keunggulan Platform</div>
      <div class="feature-grid">
        <div class="feature-item">
          <div class="feature-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><path d="M13 2 3 14h9l-1 8 10-12h-9l1-8z"/></svg></div>
          <div class="feature-title">Eksekusi Cepat</div>
          <div class="feature-desc">Terhubung langsung ke proxy API dengan validasi link channel otomatis.</div>
        </div>
        <div class="feature-item">
          <div class="feature-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><rect x="2" y="4" width="20" height="16" rx="2"/><path d="m22 7-8.97 5.7a1.94 1.94 0 0 1-2.06 0L2 7"/></svg></div>
          <div class="feature-title">Mail Box Info</div>
          <div class="feature-desc">Terima pengumuman, update limit, dan siaran penting langsung di inbox.</div>
        </div>
        <div class="feature-item">
          <div class="feature-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><circle cx="12" cy="12" r="10"/><path d="M8 14s1.5 2 4 2 4-2 4-2"/><line x1="9" y1="9" x2="9.01" y2="9"/><line x1="15" y1="9" x2="15.01" y2="9"/></svg></div>
          <div class="feature-title">Emoji & Preset</div>
          <div class="feature-desc">Pilih manual atau pakai preset pack, maksimal 5 emoji per react.</div>
        </div>
        <div class="feature-item">
          <div class="feature-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/></svg></div>
          <div class="feature-title">Admin Control</div>
          <div class="feature-desc">Kelola limit harian user, status ban, dan broadcast pengumuman.</div>
        </div>
      </div>
    </section>

    <section class="card">
      <div class="section-title"><span class="dot"></span> Keamanan & Aturan Layanan</div>
      <div class="trust-list">
        <div class="trust-item"><span class="chk"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg></span><div><b>HTTPS SSL Terenkripsi</b> — seluruh trafik dilindungi sertifikat Let's Encrypt.</div></div>
        <div class="trust-item"><span class="chk"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg></span><div><b>Tanpa Login WhatsApp</b> — cukup masukkan link channel publik, tanpa scan QR.</div></div>
        <div class="trust-item"><span class="chk"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg></span><div><b>Reset Otomatis 00:00 WIB</b> — kuota harian diperbarui setiap pergantian hari WIB.</div></div>
      </div>
    </section>

    <section class="card">
      <div class="section-title"><span class="dot"></span> Pertanyaan Umum (FAQ)</div>
      <div class="faq-item">
        <button class="faq-q">Kapan kuota harian direset? <span class="arrow">▾</span></button>
        <div class="faq-a">Kuota harian direset otomatis setiap pukul 00:00 WIB.</div>
      </div>
      <div class="faq-item">
        <button class="faq-q">Apakah butuh login WhatsApp atau nomor HP? <span class="arrow">▾</span></button>
        <div class="faq-a">Tidak perlu. Hanya link channel WhatsApp publik yang valid.</div>
      </div>
      <div class="faq-item">
        <button class="faq-q">Bagaimana cara mendapatkan info atau broadcast dari admin? <span class="arrow">▾</span></button>
        <div class="faq-a">Setelah masuk ke dashboard, buka menu Mail Box untuk membaca info dan siaran terbaru dari admin.</div>
      </div>
    </section>

    <footer class="foot">Renclouds Tools • Limit $DAILY_LIMIT react/hari • Reset 00:00 WIB</footer>
  </div>

  <!-- ================= DASHBOARD ================= -->
  <div id="dashboard">
    <div class="user-bar">
      <div class="user-info">
        <div class="user-avatar" id="userAvatar">U</div>
        <div>
          <div class="user-name" id="userName">User</div>
          <div class="user-role" id="userRole">Member</div>
        </div>
      </div>
      <div class="bar-actions">
        <button class="btn btn-ghost btn-sm" id="btnGoAdmin" style="display:none;">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M12 15a3 3 0 1 0 0-6 3 3 0 0 0 0 6z"/><path d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 1 1-2.83 2.83l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 1 1-4 0v-.09A1.65 1.65 0 0 0 9 19.4a1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 1 1-2.83-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 1 1 0-4h.09A1.65 1.65 0 0 0 4.6 9a1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 1 1 2.83-2.83l.06.06a1.65 1.65 0 0 0 1.82.33H9a1.65 1.65 0 0 0 1-1.51V3a2 2 0 1 1 4 0v.09a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 1 1 2.83 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82V9a1.65 1.65 0 0 0 1.51 1H21a2 2 0 1 1 0 4h-.09a1.65 1.65 0 0 0-1.51 1z"/></svg>
          Admin Panel
        </button>
        <button class="btn btn-ghost btn-sm" id="logoutBtn">Keluar</button>
      </div>
    </div>

    <section class="card">
      <div class="top">
        <div class="brand">
          <div class="logo-box anim-float">
            <svg class="ico" viewBox="0 0 24 24"><path d="M13 2 3 14h9l-1 8 10-12h-9l1-8z"/></svg>
          </div>
          <div>
            <div class="brand-title">Renclouds Tools</div>
            <div class="brand-sub">Workspace & Multi Tools</div>
          </div>
        </div>
        <div class="quota-pill">
          <span class="anim-pulse"><svg class="ico ico-sm" viewBox="0 0 24 24"><circle cx="12" cy="12" r="10"/><path d="M12 6v6l4 2"/></svg></span>
          <span id="quotaText">Kuota: <strong>2/2</strong></span>
        </div>
      </div>
    </section>

    <section class="card">
      <div class="section-title"><span class="dot"></span> Menu Utama</div>
      <div class="tools-grid">
        <div class="tool-card active-tool" data-tool="react">
          <div class="tool-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><path d="m22 2-7 20-4-9-9-4 20-7z"/><path d="M22 2 11 13"/></svg></div>
          <div class="tool-title">RCH React</div>
          <div class="tool-desc">Kirim reaction ke channel WhatsApp (max 5 emoji).</div>
        </div>
        <div class="tool-card" data-tool="mailbox">
          <span class="unread-dot" id="unreadBadge" style="display:none;">0</span>
          <div class="tool-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><rect x="2" y="4" width="20" height="16" rx="2"/><path d="m22 7-8.97 5.7a1.94 1.94 0 0 1-2.06 0L2 7"/></svg></div>
          <div class="tool-title">Mail Box</div>
          <div class="tool-desc">Info & broadcast pengumuman dari admin.</div>
        </div>
        <div class="tool-card" data-tool="history">
          <div class="tool-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/></svg></div>
          <div class="tool-title">Riwayat Lokal</div>
          <div class="tool-desc">Lihat & pakai ulang link serta emoji terakhir.</div>
        </div>
        <div class="tool-card" data-tool="about">
          <div class="tool-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><circle cx="12" cy="12" r="10"/><path d="M12 16v-4"/><path d="M12 8h.01"/></svg></div>
          <div class="tool-title">Status & Info</div>
          <div class="tool-desc">Cek sisa kuota, waktu reset WIB & info layanan.</div>
        </div>
      </div>
    </section>

    <!-- ====== TOOL: RCH REACT ====== -->
    <section class="card" id="tool-react">
      <div class="section-title"><span class="dot"></span> RCH React</div>
      <div class="field-label">
        <span class="left"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M10 13a5 5 0 0 0 7.54.54l3-3a5 5 0 0 0-7.07-7.07l-1.72 1.71"/><path d="M14 11a5 5 0 0 0-7.54-.54l-3 3a5 5 0 0 0 7.07 7.07l1.71-1.71"/></svg> Link Channel WhatsApp</span>
        <button type="button" class="btn btn-ghost btn-sm" id="pasteBtn">Tempel</button>
      </div>
      <input id="link" class="input" type="url" inputmode="url" autocomplete="off" placeholder="https://whatsapp.com/channel/xxxxx/185">

      <div class="field-label">
        <span class="left">Pilih Emoji (<span id="countLabel">0</span>/5)</span>
      </div>
      <div class="presets">
        <button type="button" class="preset-chip" data-preset="🔥,⚡,💯,🗿,✨">Hype Pack</button>
        <button type="button" class="preset-chip" data-preset="😂,😹,🗿,😎,🥳">Fun Pack</button>
        <button type="button" class="preset-chip" data-preset="❤️,🥰,✨,👍,🔥">Love Pack</button>
      </div>
      <div class="emoji-grid" id="emojiGrid"></div>
      <div class="selected-bar">
        <div class="selected-list" id="selected"></div>
        <button type="button" class="clear-link" id="clearBtn">Reset</button>
      </div>
      <button class="submit-btn" id="sendBtn" type="button">
        <svg class="ico" viewBox="0 0 24 24"><path d="m22 2-7 20-4-9-9-4 20-7z"/><path d="M22 2 11 13"/></svg>
        Kirim React
      </button>
      <div class="result" id="result" role="status" aria-live="polite"></div>
    </section>

    <!-- ====== TOOL: MAIL BOX USER ====== -->
    <section class="card" id="tool-mailbox" style="display:none;">
      <div class="top" style="margin-bottom:10px;">
        <div class="section-title" style="margin:0;"><span class="dot"></span> Mail Box Admin</div>
        <button type="button" class="btn btn-ghost btn-sm" id="markAllReadBtn">Tandai Semua Dibaca</button>
      </div>
      <div class="mail-list" id="mailList"></div>
    </section>

    <!-- ====== TOOL: HISTORY ====== -->
    <section class="card" id="tool-history" style="display:none;">
      <div class="top" style="margin-bottom:10px;">
        <div class="section-title" style="margin:0;"><span class="dot"></span> Riwayat Lokal</div>
        <button type="button" class="btn btn-ghost btn-sm" id="clearHistoryBtn">Hapus</button>
      </div>
      <div class="history-list" id="historyList"></div>
    </section>

    <!-- ====== TOOL: ABOUT & QUOTA ====== -->
    <section class="card" id="tool-about" style="display:none;">
      <div class="section-title"><span class="dot"></span> Status Kuota & Info Layanan</div>
      <div class="result ok" style="display:block;margin-top:0;margin-bottom:12px;">
        <div id="quotaDetail" style="font-size:13px;">Memuat kuota...</div>
      </div>
      <button type="button" class="btn btn-ghost btn-sm" id="refreshQuotaBtn" style="margin-bottom:12px;">Refresh Kuota</button>
      <div class="trust-list">
        <div class="trust-item"><span class="chk"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg></span><div>Reset Kuota: <b>00:00 WIB</b></div></div>
        <div class="trust-item"><span class="chk"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg></span><div>Creator: <b>Ren Clouds</b></div></div>
      </div>
    </section>

    <!-- ====== ADMIN PANEL ====== -->
    <section class="card" id="tool-admin" style="display:none;">
      <div class="top" style="margin-bottom:12px;">
        <div class="section-title" style="margin:0;"><span class="dot"></span> Admin Control Panel</div>
        <button type="button" class="btn btn-ghost btn-sm" id="backFromAdminBtn">Kembali ke React</button>
      </div>

      <div class="field-label" style="margin-top:0;">Kirim Broadcast ke Mail Box User</div>
      <input id="bcTitle" class="input" type="text" placeholder="Judul pengumuman (contoh: Info Update & Limit)" style="margin-bottom:8px;">
      <textarea id="bcBody" class="input" placeholder="Tulis pesan info atau pengumuman untuk semua user..."></textarea>
      <button type="button" class="btn" id="sendBroadcastBtn" style="width:100%;margin-top:8px;">
        <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="m22 2-7 20-4-9-9-4 20-7z"/><path d="M22 2 11 13"/></svg>
        Kirim Broadcast ke Mail Box
      </button>
      <div id="adminFeedback" style="font-size:12px;color:#86efac;margin-top:8px;"></div>

      <div class="field-label" style="margin-top:16px;">Kelola User (Tambah Limit & Ban/Unban)</div>
      <div class="user-list" id="adminUserList"></div>
    </section>

    <footer class="foot">Renclouds Tools • Reset 00:00 WIB • Creator: Ren Clouds</footer>
  </div>
</div>

<!-- ================= AUTH MODAL ================= -->
<div class="auth-backdrop" id="authModal">
  <div class="auth-box">
    <button class="auth-close" id="authClose" aria-label="Tutup">✕</button>
    <h2 id="authTitle" style="font-size:18px;font-weight:800;">Masuk</h2>
    <p id="authSub" style="font-size:12px;color:var(--muted);margin-top:3px;">Masuk ke akun Renclouds Tools kamu.</p>
    <div class="auth-tabs">
      <button class="auth-tab active" data-mode="login">Masuk</button>
      <button class="auth-tab" data-mode="register">Daftar</button>
    </div>
    <div id="registerOnly" style="display:none;">
      <div class="auth-field">
        <label>Username Baru</label>
        <input class="input" id="regUser" type="text" placeholder="contoh: rendzz_user" autocomplete="username">
      </div>
    </div>
    <div class="auth-field" id="loginUserField">
      <label>Username</label>
      <input class="input" id="loginUser" type="text" placeholder="username atau admin" autocomplete="username">
    </div>
    <div class="auth-field">
      <label>Password</label>
      <input class="input" id="authPass" type="password" placeholder="••••••••" autocomplete="current-password">
    </div>
    <button class="btn" id="authSubmit" style="width:100%;margin-top:4px;">Masuk</button>
    <div class="auth-msg" id="authMsg"></div>
  </div>
</div>

<!-- ================= MODAL SUKSES/GAGAL ================= -->
<div class="rc-modal" id="rcModal">
  <div class="rc-box" role="alertdialog" aria-modal="true" aria-labelledby="rcTitle">
    <svg id="rcIcon" class="rc-icon rc-success" viewBox="0 0 100 100">
      <circle cx="50" cy="50" r="43"/>
      <path id="rcPath" d="M26 51 L42 67 L75 33"/>
    </svg>
    <div class="rc-title" id="rcTitle">Berhasil!</div>
    <div class="rc-message" id="rcMessage">Berhasil</div>
    <button class="rc-ok" id="rcOkBtn">OK</button>
  </div>
</div>

<script>
const $ = id => document.getElementById(id);
const EMOJIS = ["🔥","❤️","😂","😹","🗿","👍","⚡","✨","💯","😎","🥰","🥳"];
const MAX = 5;

const HISTORY_KEY = "renclouds_rch_history_v2";
const AUTH_KEY = "renclouds_auth_v2";
const USERS_KEY = "renclouds_users_v2";
const MAIL_KEY = "renclouds_mailbox_v2";
const READ_KEY = "renclouds_mail_read_v2";

const ADMIN_CRED = {
  username: "${ADMIN_USER}",
  password: "${ADMIN_PASS}"
};

let picked = [];
let currentUser = null;
let isAdmin = false;

function escapeHtml(s) {
  return String(s).replace(/[&<>"']/g, c => ({ "&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;" }[c]));
}

function nowWibString() {
  try {
    return new Date().toLocaleString("id-ID", { timeZone: "Asia/Jakarta", hour: "2-digit", minute: "2-digit", day: "2-digit", month: "short" }) + " WIB";
  } catch {
    return new Date().toLocaleTimeString("id-ID", { hour: "2-digit", minute: "2-digit" }) + " WIB";
  }
}

/* ================== MODAL SUKSES/GAGAL ================== */
function showRCStatus(type, info = "User") {
  const modal = $("rcModal");
  const icon = $("rcIcon");
  const path = $("rcPath");
  const title = $("rcTitle");
  const message = $("rcMessage");
  if (!modal || !icon || !path || !title || !message) return;

  if (type === "success") {
    icon.className = "rc-icon rc-success";
    path.setAttribute("d", "M26 51 L42 67 L75 33");
    title.textContent = "Berhasil!";
    message.textContent = "Berhasil " + info;
  } else {
    icon.className = "rc-icon rc-failed";
    path.setAttribute("d", "M34 34 L66 66 M66 34 L34 66");
    title.textContent = "Gagal!";
    message.textContent = "Maaf " + info + " gagal diproses.";
  }
  modal.classList.add("show");
}
function closeRCModal() { $("rcModal").classList.remove("show"); }
$("rcOkBtn").onclick = closeRCModal;
$("rcModal").addEventListener("click", e => { if (e.target.id === "rcModal") closeRCModal(); });

/* ================== STORAGE HELPERS ================== */
function loadUsers() {
  try { return JSON.parse(localStorage.getItem(USERS_KEY) || "{}"); } catch { return {}; }
}
function saveUsers(u) { localStorage.setItem(USERS_KEY, JSON.stringify(u)); }

function loadMails() {
  try {
    const arr = JSON.parse(localStorage.getItem(MAIL_KEY) || "null");
    if (Array.isArray(arr) && arr.length) return arr;
    const init = [{
      id: "welcome-1",
      title: "Selamat Datang di Renclouds Tools",
      body: "Limit harian direset otomatis pukul 00:00 WIB. Cek Mail Box ini secara berkala untuk info & broadcast dari admin.",
      time: nowWibString()
    }];
    localStorage.setItem(MAIL_KEY, JSON.stringify(init));
    return init;
  } catch { return []; }
}
function saveMails(arr) { localStorage.setItem(MAIL_KEY, JSON.stringify(arr)); }

function loadReadIds() {
  try { return JSON.parse(localStorage.getItem(READ_KEY) || "[]"); } catch { return []; }
}
function saveReadIds(arr) { localStorage.setItem(READ_KEY, JSON.stringify([...new Set(arr)])); }

/* ================== AUTH ================== */
function openAuth(mode = "login") {
  $("authModal").classList.add("show");
  setAuthMode(mode);
  $("authMsg").className = "auth-msg";
}
function closeAuth() { $("authModal").classList.remove("show"); }

function setAuthMode(mode) {
  document.querySelectorAll(".auth-tab").forEach(t => t.classList.toggle("active", t.dataset.mode === mode));
  const isReg = mode === "register";
  $("authTitle").textContent = isReg ? "Daftar Akun" : "Masuk";
  $("authSub").textContent = isReg ? "Buat akun baru untuk mulai menggunakan tools." : "Masuk menggunakan akun user atau admin.";
  $("registerOnly").style.display = isReg ? "block" : "none";
  $("loginUserField").style.display = isReg ? "none" : "block";
  $("authSubmit").textContent = isReg ? "Daftar" : "Masuk";
  $("authSubmit").dataset.mode = mode;
}

document.querySelectorAll(".auth-tab").forEach(t => { t.onclick = () => setAuthMode(t.dataset.mode); });
$("authClose").onclick = closeAuth;
$("openLogin").onclick = () => openAuth("login");
$("openRegister").onclick = () => openAuth("register");
$("authModal").addEventListener("click", e => { if (e.target.id === "authModal") closeAuth(); });

function showAuthMsg(type, text) {
  const m = $("authMsg");
  m.className = "auth-msg show " + (type === "ok" ? "ok" : "bad");
  m.textContent = text;
}

$("authSubmit").onclick = () => {
  const mode = $("authSubmit").dataset.mode;
  const pass = $("authPass").value;
  if (mode === "register") {
    const username = $("regUser").value.trim();
    if (!/^[a-zA-Z0-9_]{3,20}$/.test(username)) return showAuthMsg("bad", "Username 3-20 karakter (huruf, angka, _).");
    if (username.toLowerCase() === ADMIN_CRED.username.toLowerCase()) return showAuthMsg("bad", "Username tidak tersedia.");
    if (pass.length < 4) return showAuthMsg("bad", "Password minimal 4 karakter.");
    const users = loadUsers();
    if (users[username]) return showAuthMsg("bad", "Username sudah terdaftar.");
    users[username] = { pass, banned: false, joined: nowWibString() };
    saveUsers(users);
    localStorage.setItem(AUTH_KEY, JSON.stringify({ user: username, admin: false }));
    currentUser = username;
    isAdmin = false;
    closeAuth();
    enterDashboard();
    showRCStatus("success", username);
    return;
  }

  const username = $("loginUser").value.trim();
  if (username === ADMIN_CRED.username && pass === ADMIN_CRED.password) {
    localStorage.setItem(AUTH_KEY, JSON.stringify({ user: username, admin: true }));
    currentUser = username;
    isAdmin = true;
    closeAuth();
    enterDashboard();
    showRCStatus("success", "Admin");
    return;
  }

  const users = loadUsers();
  if (!users[username]) return showAuthMsg("bad", "Akun tidak ditemukan. Silakan daftar dulu.");
  if (users[username].pass !== pass) return showAuthMsg("bad", "Password salah.");
  if (users[username].banned) return showAuthMsg("bad", "Akun ini sedang di-ban oleh admin.");

  localStorage.setItem(AUTH_KEY, JSON.stringify({ user: username, admin: false }));
  currentUser = username;
  isAdmin = false;
  closeAuth();
  enterDashboard();
  showRCStatus("success", username);
};

function enterDashboard() {
  $("landing").style.display = "none";
  $("dashboard").style.display = "flex";
  $("userName").textContent = currentUser;
  $("userRole").textContent = isAdmin ? "Administrator" : "Member";
  $("userAvatar").textContent = (currentUser || "U").charAt(0).toUpperCase();
  $("btnGoAdmin").style.display = isAdmin ? "inline-flex" : "none";
  showTool("react");
  fetchQuota();
  renderHistory();
  renderMailbox();
  if (isAdmin) renderAdminUsers();
}

function showLanding() {
  $("landing").style.display = "flex";
  $("dashboard").style.display = "none";
  currentUser = null;
  isAdmin = false;
}

$("logoutBtn").onclick = () => {
  localStorage.removeItem(AUTH_KEY);
  showLanding();
  window.scrollTo({ top: 0, behavior: "smooth" });
};

/* ================== NAVIGATION ================== */
function showTool(name) {
  ["react","mailbox","history","about","admin"].forEach(t => {
    const el = $("tool-" + t);
    if (el) el.style.display = (t === name) ? "block" : "none";
  });
  document.querySelectorAll(".tool-card").forEach(c => {
    c.classList.toggle("active-tool", c.dataset.tool === name);
  });
  if (name === "mailbox") renderMailbox();
  if (name === "history") renderHistory();
  if (name === "about") fetchQuota();
  if (name === "admin" && isAdmin) renderAdminUsers();
}

document.querySelectorAll(".tool-card").forEach(c => {
  c.onclick = () => showTool(c.dataset.tool);
});
$("btnGoAdmin").onclick = () => { if (isAdmin) showTool("admin"); };
$("backFromAdminBtn").onclick = () => showTool("react");

/* ================== EMOJI PICKER ================== */
const grid = $("emojiGrid");
const selectedBox = $("selected");
const countLabel = $("countLabel");
const btnMap = new Map();

EMOJIS.forEach(e => {
  const b = document.createElement("button");
  b.type = "button";
  b.className = "emoji-btn";
  b.textContent = e;
  b.setAttribute("aria-label", "Emoji " + e);
  b.onclick = () => toggleEmoji(e);
  grid.appendChild(b);
  btnMap.set(e, b);
});

function syncButtons() {
  btnMap.forEach((b, e) => b.classList.toggle("active", picked.includes(e)));
  countLabel.textContent = String(picked.length);
  selectedBox.innerHTML = picked.length
    ? picked.map(e => `<span class="tag">${escapeHtml(e)}</span>`).join("")
    : `<span style="color:var(--muted)">Belum ada emoji dipilih</span>`;
}

function toggleEmoji(e) {
  if (picked.includes(e)) {
    picked = picked.filter(x => x !== e);
  } else {
    if (picked.length >= MAX) { showRCStatus("failed", "maksimal 5 emoji"); return; }
    picked.push(e);
  }
  syncButtons();
}

document.querySelectorAll(".preset-chip").forEach(chip => {
  chip.onclick = () => {
    picked = chip.dataset.preset.split(",").filter(Boolean).slice(0, MAX);
    syncButtons();
  };
});

$("clearBtn").onclick = () => { picked = []; syncButtons(); };
$("pasteBtn").onclick = async () => {
  try {
    const t = await navigator.clipboard.readText();
    if (t) { $("link").value = t.trim(); $("link").focus(); }
  } catch { showRCStatus("failed", "akses clipboard"); }
};

/* ================== SEND REACT ================== */
const resultBox = $("result");
function showResult(ok, message, rawObj = null) {
  resultBox.className = "result " + (ok ? "ok" : "bad");
  const pre = rawObj ? `<pre>${escapeHtml(JSON.stringify(rawObj, null, 2))}</pre>` : "";
  resultBox.innerHTML = `<b>${ok ? "Sukses:" : "Gagal:"}</b> ${escapeHtml(message)}${pre}`;
}

$("sendBtn").onclick = async () => {
  const users = loadUsers();
  if (!isAdmin && currentUser && users[currentUser] && users[currentUser].banned) {
    showResult(false, "Akun kamu sedang di-ban oleh admin.");
    return showRCStatus("failed", currentUser);
  }

  const link = $("link").value.trim();
  if (!link) return showRCStatus("failed", currentUser || "User");
  if (!picked.length) return showRCStatus("failed", currentUser || "User");

  $("sendBtn").disabled = true;
  const prev = $("sendBtn").innerHTML;
  $("sendBtn").innerHTML = `<span class="spinner"></span> Mengirim...`;

  try {
    const res = await fetch("/api/react", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ link, emojis: picked, username: currentUser || "" })
    });
    const data = await res.json();
    if (data && data.quota) updateQuotaUI(data.quota);
    if (data && data.status) {
      const r = data.result || {};
      const total = r.sukses ?? r.total ?? "OK";
      showResult(true, `React terkirim (${total}) • ${picked.join(" ")}`, data);
      saveHistory({ link, emojis: [...picked], time: nowWibString() });
      showRCStatus("success", currentUser || "User");
    } else {
      showResult(false, (data && data.message) || "Gagal mengirim react.", data);
      showRCStatus("failed", currentUser || "User");
    }
  } catch (err) {
    showResult(false, "Kesalahan jaringan: " + err.message);
    showRCStatus("failed", currentUser || "User");
  } finally {
    $("sendBtn").disabled = false;
    $("sendBtn").innerHTML = prev;
  }
};

/* ================== QUOTA ================== */
function updateQuotaUI(q) {
  if (!q || typeof q.remaining !== "number" || typeof q.limit !== "number") return;
  $("quotaText").innerHTML = `Kuota: <strong>${q.remaining}/${q.limit}</strong>`;
  const d = $("quotaDetail");
  if (d) d.innerHTML = `Sisa kuota: <b>${q.remaining}/${q.limit}</b> • Terpakai: <b>${q.used}</b> • Reset: <b>${escapeHtml(q.reset || "00:00 WIB")}</b>`;
}

async function fetchQuota() {
  try {
    const qUser = encodeURIComponent(currentUser || "");
    const res = await fetch(`/api/quota?user=${qUser}`, { cache: "no-store" });
    const data = await res.json();
    if (data && data.status) updateQuotaUI(data);
  } catch {}
}

$("refreshQuotaBtn").onclick = () => {
  $("quotaDetail").textContent = "Memuat kuota...";
  fetchQuota();
};

/* ================== MAIL BOX USER ================== */
function renderMailbox() {
  const mails = loadMails();
  const readIds = loadReadIds();
  const unreadCount = mails.filter(m => !readIds.includes(m.id)).length;
  const badge = $("unreadBadge");
  if (badge) {
    badge.style.display = unreadCount > 0 ? "inline-block" : "none";
    badge.textContent = String(unreadCount);
  }

  const list = $("mailList");
  if (!mails.length) {
    list.innerHTML = `<div class="empty-state">Belum ada pesan info dari admin.</div>`;
    return;
  }
  list.innerHTML = "";
  mails.forEach(m => {
    const isUnread = !readIds.includes(m.id);
    const el = document.createElement("div");
    el.className = "mail-item" + (isUnread ? " unread" : "");
    el.innerHTML = `
      <div class="mail-top">
        <div class="mail-title">${isUnread ? "[BARU] " : ""}${escapeHtml(m.title)}</div>
        <div class="mail-time">${escapeHtml(m.time || "")}</div>
      </div>
      <div class="mail-body">${escapeHtml(m.body)}</div>
    `;
    el.onclick = () => {
      const next = loadReadIds();
      if (!next.includes(m.id)) {
        next.push(m.id);
        saveReadIds(next);
      }
      renderMailbox();
    };
    list.appendChild(el);
  });
}

$("markAllReadBtn").onclick = () => {
  const mails = loadMails();
  saveReadIds(mails.map(m => m.id));
  renderMailbox();
};

/* ================== ADMIN PANEL ================== */
$("sendBroadcastBtn").onclick = () => {
  const title = $("bcTitle").value.trim();
  const body = $("bcBody").value.trim();
  if (!title || !body) {
    $("adminFeedback").style.color = "#fca5a5";
    $("adminFeedback").textContent = "Judul dan isi broadcast wajib diisi.";
    return;
  }
  const mails = loadMails();
  mails.unshift({
    id: "bc-" + Date.now(),
    title,
    body,
    time: nowWibString()
  });
  saveMails(mails);
  $("bcTitle").value = "";
  $("bcBody").value = "";
  $("adminFeedback").style.color = "#86efac";
  $("adminFeedback").textContent = "Broadcast berhasil dikirim ke Mail Box user.";
  renderMailbox();
  showRCStatus("success", "Broadcast");
};

function renderAdminUsers() {
  const users = loadUsers();
  const names = Object.keys(users);
  const box = $("adminUserList");
  if (!names.length) {
    box.innerHTML = `<div class="empty-state">Belum ada user terdaftar di browser ini.</div>`;
    return;
  }
  box.innerHTML = "";
  names.forEach(uName => {
    const uData = users[uName] || {};
    const row = document.createElement("div");
    row.className = "user-row";
    row.innerHTML = `
      <div>
        <b>${escapeHtml(uName)}</b>
        <span class="${uData.banned ? "pill-ban" : "pill-ok"}" style="margin-left:6px;">${uData.banned ? "BANNED" : "AKTIF"}</span>
        <div style="font-size:11px;color:var(--muted);">Daftar: ${escapeHtml(uData.joined || "-")}</div>
      </div>
      <div style="display:flex;gap:6px;flex-wrap:wrap;">
        <button type="button" class="btn btn-ok btn-sm add-lim-btn">+2 Limit</button>
        <button type="button" class="btn btn-danger btn-sm ban-btn">${uData.banned ? "Unban" : "Ban"}</button>
      </div>
    `;
    row.querySelector(".add-lim-btn").onclick = async () => {
      try {
        const res = await fetch("/api/admin/add-limit", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ username: uName, add: 2 })
        });
        const out = await res.json();
        if (out && out.status) {
          $("adminFeedback").style.color = "#86efac";
          $("adminFeedback").textContent = `Limit ${uName} ditambah +2 (total hari ini: ${out.newLimit}).`;
          showRCStatus("success", "Limit +2");
        }
      } catch {
        showRCStatus("failed", "update limit");
      }
    };
    row.querySelector(".ban-btn").onclick = () => {
      const latest = loadUsers();
      if (!latest[uName]) return;
      latest[uName].banned = !latest[uName].banned;
      saveUsers(latest);
      renderAdminUsers();
    };
    box.appendChild(row);
  });
}

/* ================== HISTORY ================== */
function loadHistory() {
  try { return JSON.parse(localStorage.getItem(HISTORY_KEY) || "[]"); } catch { return []; }
}
function saveHistory(entry) {
  const list = loadHistory();
  list.unshift(entry);
  localStorage.setItem(HISTORY_KEY, JSON.stringify(list.slice(0, 8)));
  renderHistory();
}
function renderHistory() {
  const list = loadHistory();
  const box = $("historyList");
  if (!list.length) {
    box.innerHTML = `<div class="empty-state">Belum ada riwayat pengiriman.</div>`;
    return;
  }
  box.innerHTML = "";
  list.forEach(item => {
    const row = document.createElement("div");
    row.className = "history-item";
    row.innerHTML = `
      <div style="min-width:0;flex:1;">
        <div style="white-space:nowrap;overflow:hidden;text-overflow:ellipsis;font-weight:600;">${escapeHtml(item.link)}</div>
        <div style="font-size:11px;color:var(--muted);margin-top:2px;">${escapeHtml((item.emojis || []).join(" "))} • ${escapeHtml(item.time || "")}</div>
      </div>
      <span style="font-size:11px;color:#c4b5fd;font-weight:700;">Pakai</span>
    `;
    row.onclick = () => {
      $("link").value = item.link;
      picked = (item.emojis || []).slice(0, MAX);
      syncButtons();
      showTool("react");
      window.scrollTo({ top: 0, behavior: "smooth" });
    };
    box.appendChild(row);
  });
}
$("clearHistoryBtn").onclick = () => {
  localStorage.removeItem(HISTORY_KEY);
  renderHistory();
};

/* ================== FAQ ACCORDION ================== */
document.querySelectorAll(".faq-q").forEach(q => {
  q.onclick = () => q.parentElement.classList.toggle("open");
});

/* ================== INIT ================== */
syncButtons();
renderHistory();
renderMailbox();

(function initAuth() {
  try {
    const raw = localStorage.getItem(AUTH_KEY);
    if (!raw) return showLanding();
    const sess = JSON.parse(raw);
    if (sess && sess.admin && sess.user === ADMIN_CRED.username) {
      currentUser = sess.user;
      isAdmin = true;
      enterDashboard();
      return;
    }
    const users = loadUsers();
    if (sess && sess.user && users[sess.user] && !users[sess.user].banned) {
      currentUser = sess.user;
      isAdmin = false;
      enterDashboard();
      return;
    }
  } catch {}
  showLanding();
})();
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
    location / { try_files \$uri \$uri/ /index.html; }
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

log "Memasang SSL Let's Encrypt..."
certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos -m "$EMAIL" --redirect
systemctl reload nginx

ok "=========================================="
ok " RENCLOUDS TOOLS BERHASIL DIINSTALL!"
ok " URL     : https://$DOMAIN"
ok " API     : https://$DOMAIN/api/react"
ok " QUOTA   : https://$DOMAIN/api/quota"
ok " PORT    : $PORT (backend)"
ok " LIMIT   : $DAILY_LIMIT react/hari (reset 00:00 WIB)"
ok " ADMIN   : $ADMIN_USER"
ok "=========================================="
