#!/usr/bin/env bash
# ============================================================
#  RENCLOUDS TOOLS v4.0 — FULL ONE-SHOT INSTALL
#  Landing + Auth + Multi Tools + Admin + Mailbox + TikTok + WebToPrompt
#  Emoji max 5 | Limit 2 react/hari | Reset 00:00 WIB
#  Creator: Ren Clouds
# ============================================================
set -euo pipefail

# ================= AUTO CONFIG =================
DOMAIN_OVERRIDE="tools.rendzzclouds.my.id"
EMAIL_OVERRIDE="adminpanel@gmail.com"
APIKEY=""
PORT=8080
DAILY_LIMIT=2
ADMIN_USER="renn"
ADMIN_PASS="renn11"
# ===============================================

RED='\033[1;31m'; GRN='\033[1;32m'; YEL='\033[1;33m'
CYN='\033[1;36m'; NC='\033[0m'
log(){ echo -e "${CYN}[*]${NC} $1"; }
ok(){  echo -e "${GRN}[✓]${NC} $1"; }
warn(){echo -e "${YEL}[!]${NC} $1"; }
err(){ echo -e "${RED}[✗]${NC} $1"; }

[[ $EUID -ne 0 ]] && { err "Jalankan sebagai root: sudo bash $0"; exit 1; }

# ---------- AUTO DOMAIN ----------
log "Auto-detect domain..."
CANDIDATE="$(hostname -f 2>/dev/null || true)"
if [[ -z "$CANDIDATE" || "$CANDIDATE" != *.* || "$CANDIDATE" == *localhost* ]]; then
  CANDIDATE="$(cat /etc/hostname 2>/dev/null | tr -d '[:space:]' || true)"
fi
if [[ -n "$DOMAIN_OVERRIDE" ]]; then
  DOMAIN="$DOMAIN_OVERRIDE"
  ok "Domain override: $DOMAIN"
elif [[ -n "$CANDIDATE" && "$CANDIDATE" == *.* && "$CANDIDATE" != *localhost* ]]; then
  DOMAIN="$CANDIDATE"
  ok "Domain dari hostname: $DOMAIN"
else
  PUBIP="$(curl -fsS --max-time 8 https://api.ipify.org 2>/dev/null || curl -fsS --max-time 8 https://ifconfig.me 2>/dev/null || true)"
  [[ -z "$PUBIP" ]] && { err "Gagal detect IP publik."; exit 1; }
  DOMAIN="srv.${PUBIP}.nip.io"
  warn "Fallback nip.io: $DOMAIN"
fi
EMAIL="${EMAIL_OVERRIDE:-admin@${DOMAIN}}"
ok "Email: $EMAIL"

WEBROOT="/var/www/$DOMAIN"
APIDIR="/opt/rch-api"

if ss -tlnp 2>/dev/null | grep -q ":8080 "; then
  warn "Port 8080 dipakai. Pindah ke 8787..."; PORT=8787
fi

# ---------- INSTALL ----------
log "Install dependensi..."
apt-get update -y
apt-get install -y nginx certbot python3-certbot-nginx curl jq nodejs npm

NODE_VER=$(node -v 2>/dev/null | sed 's/v//' | cut -d. -f1 || echo 0)
if [[ "$NODE_VER" -lt 18 ]]; then
  warn "Node v$NODE_VER < 18. Update..."
  curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
  apt-get remove -y libnode-dev libnode72 nodejs 2>/dev/null || true
  apt-get install -y nodejs
fi
ok "Node.js: $(node -v)"
mkdir -p "$WEBROOT" "$APIDIR"

# ============================================================
#  BACKEND — Node.js (Proxy + Admin + Auth + Mailbox + TikTok + WebToPrompt)
# ============================================================
cat > "$APIDIR/server.js" <<'EOF'
const http = require('http');
const fs = require('fs');
const path = require('path');
const { URL } = require('url');

const API_BASE = "https://api-cloud.my.id/tools/rchv2";
const TIKTOK_BASE = "https://api-cloud.my.id/downloader/tiktok";
const WEBTOPROMPT_BASE = "https://api-cloud.my.id/tools/webtoprompt";
const APIKEY = process.env.APIKEY || "";
const DAILY_LIMIT = Number(process.env.DAILY_LIMIT || 2);
const ADMIN_USER = process.env.ADMIN_USER || "renn";
const ADMIN_PASS = process.env.ADMIN_PASS || "renn11";
const DATA_FILE = path.join(__dirname, 'data.json');
const WIB_OFFSET = 7 * 3600 * 1000;

let store = {
  users: {}, banned: [], limitOverrides: {},
  mailbox: {}, broadcasts: [],
  stats: { totalReact: 0, totalUsers: 0, totalTiktok: 0, totalWebto: 0 },
  daily: {}
};
function loadStore() {
  try { if (fs.existsSync(DATA_FILE)) store = { ...store, ...JSON.parse(fs.readFileSync(DATA_FILE,'utf8')) }; }
  catch(e){ console.error("load:", e.message); }
}
function saveStore() {
  try { fs.writeFileSync(DATA_FILE, JSON.stringify(store)); }
  catch(e){ console.error("save:", e.message); }
}
loadStore();

function todayKey() {
  const d = new Date(Date.now() + WIB_OFFSET);
  return `${d.getUTCFullYear()}-${String(d.getUTCMonth()+1).padStart(2,'0')}-${String(d.getUTCDate()).padStart(2,'0')}`;
}
function nowWIB() {
  const d = new Date(Date.now() + WIB_OFFSET);
  return d.toISOString().replace('T',' ').substring(0,19) + ' WIB';
}
function getClientIp(req) {
  const xff = req.headers['x-forwarded-for'];
  if (typeof xff === 'string' && xff.trim()) return xff.split(',')[0].trim();
  return (req.socket && req.socket.remoteAddress) ? req.socket.remoteAddress.trim() : 'unknown';
}
function getUserLimit(u){ return store.limitOverrides[u] !== undefined ? Number(store.limitOverrides[u]) : DAILY_LIMIT; }
function getCount(ip){ return store.daily[`${ip}|${todayKey()}`] || 0; }
function incCount(ip){ const k=`${ip}|${todayKey()}`; store.daily[k]=(store.daily[k]||0)+1; saveStore(); }
function isValidChannelLink(link) {
  try {
    const p = new URL(link);
    return p.protocol==='https:' && /(^|\.)whatsapp\.com$/i.test(p.hostname) && p.pathname.includes('/channel/');
  } catch { return false; }
}
function jsonRes(res, code, obj) {
  res.writeHead(code, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify(obj));
}
function readBody(req) {
  return new Promise((resolve) => {
    let b=''; req.on('data', c => { b+=c; if (b.length>131072) req.destroy(); });
    req.on('end', () => resolve(b));
  });
}
function isAdmin(req){
  return req.headers['x-admin-user'] === ADMIN_USER && req.headers['x-admin-pass'] === ADMIN_PASS;
}
async function safeFetchJson(url, timeoutMs = 15000) {
  try {
    const r = await fetch(url, { signal: AbortSignal.timeout(timeoutMs) });
    const text = await r.text();
    let data;
    try { data = JSON.parse(text); }
    catch { data = { status: false, message: "Respons bukan JSON valid", raw: text.slice(0, 400) }; }
    return { ok: r.ok, status: r.status, data };
  } catch (e) {
    return { ok: false, status: 0, data: { status: false, message: "Network error: " + e.message } };
  }
}

const server = http.createServer(async (req, res) => {
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Methods', 'GET,POST,PUT,DELETE,OPTIONS');
  res.setHeader('Access-Control-Allow-Headers', 'Content-Type,X-Admin-User,X-Admin-Pass');
  if (req.method === 'OPTIONS') { res.writeHead(204); return res.end(); }

  const u = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  const ip = getClientIp(req);

  /* ========== QUOTA ========== */
  if (u.pathname === '/api/quota' && req.method === 'GET') {
    const username = u.searchParams.get('user') || '';
    const limit = username ? getUserLimit(username) : DAILY_LIMIT;
    const used = getCount(ip);
    return jsonRes(res, 200, {
      status: true, limit, used,
      remaining: Math.max(0, limit - used), reset: '00:00 WIB'
    });
  }

  /* ========== REACT ========== */
  if (u.pathname === '/api/react' && req.method === 'POST') {
    try {
      const parsed = JSON.parse(await readBody(req) || '{}');
      const link = typeof parsed.link === 'string' ? parsed.link.trim() : '';
      const username = typeof parsed.user === 'string' ? parsed.user.trim() : '';
      let emojis = Array.isArray(parsed.emojis) ? parsed.emojis : [];
      emojis = [...new Set(emojis.filter(e=>typeof e==='string'&&e.trim()).map(e=>e.trim()))].slice(0,5);

      if (username && store.banned.includes(username)) {
        return jsonRes(res, 403, { status:false, message:"Akun kamu dibanned admin." });
      }
      if (!link || !isValidChannelLink(link)) {
        return jsonRes(res, 400, { status:false, message:"Masukkan link channel WhatsApp yang valid" });
      }
      if (emojis.length === 0) {
        return jsonRes(res, 400, { status:false, message:"Pilih minimal 1 emoji (maksimal 5)." });
      }

      const limit = username ? getUserLimit(username) : DAILY_LIMIT;
      const usedBefore = getCount(ip);
      if (usedBefore >= limit) {
        return jsonRes(res, 429, {
          status: false,
          message: `Limit ${limit} react/hari habis. Reset pukul 00:00 WIB.`,
          remaining: 0, reset: "00:00 WIB"
        });
      }

      const emojiParam = encodeURIComponent(emojis.join(','));
      const apiUrl = `${API_BASE}?link=${encodeURIComponent(link)}&emoji=${emojiParam}${APIKEY ? '&apikey=' + encodeURIComponent(APIKEY) : ''}`;
      const r = await safeFetchJson(apiUrl);
      const data = r.data;

      if (data && data.status) {
        incCount(ip);
        store.stats.totalReact = (store.stats.totalReact || 0) + 1;
        saveStore();
      }

      const usedAfter = getCount(ip);
      return jsonRes(res, r.ok ? 200 : (r.status || 500), {
        ...data,
        quota: { limit, used: usedAfter, remaining: Math.max(0, limit - usedAfter), reset: "00:00 WIB" }
      });
    } catch (e) {
      return jsonRes(res, 500, { status: false, message: "Server error: " + e.message });
    }
  }

  /* ========== TIKTOK DOWNLOADER ========== */
  if (u.pathname === '/api/tiktok' && req.method === 'POST') {
    try {
      const parsed = JSON.parse(await readBody(req) || '{}');
      const link = typeof parsed.link === 'string' ? parsed.link.trim() : '';
      if (!link) return jsonRes(res, 400, { status:false, message:"Masukkan link TikTok yang valid" });
      if (!/^https?:\/\/(www\.|vm\.|vt\.|m\.)?tiktok\.com/i.test(link)) {
        return jsonRes(res, 400, { status:false, message:"Link harus dari tiktok.com" });
      }
      const apiUrl = `${TIKTOK_BASE}?url=${encodeURIComponent(link)}${APIKEY ? '&apikey=' + encodeURIComponent(APIKEY) : ''}`;
      const r = await safeFetchJson(apiUrl, 25000);
      if (r.data && r.data.status) {
        store.stats.totalTiktok = (store.stats.totalTiktok || 0) + 1;
        saveStore();
      }
      return jsonRes(res, r.ok ? 200 : (r.status || 500), r.data);
    } catch (e) {
      return jsonRes(res, 500, { status: false, message: "Server error: " + e.message });
    }
  }

  /* ========== WEB TO PROMPT ========== */
  if (u.pathname === '/api/webtoprompt' && req.method === 'POST') {
    try {
      const parsed = JSON.parse(await readBody(req) || '{}');
      const link = typeof parsed.link === 'string' ? parsed.link.trim() : '';
      if (!link) return jsonRes(res, 400, { status:false, message:"Masukkan URL website" });
      if (!/^https?:\/\//i.test(link)) {
        return jsonRes(res, 400, { status:false, message:"URL harus diawali http:// atau https://" });
      }
      const apiUrl = `${WEBTOPROMPT_BASE}?url=${encodeURIComponent(link)}${APIKEY ? '&apikey=' + encodeURIComponent(APIKEY) : ''}`;
      const r = await safeFetchJson(apiUrl, 25000);
      if (r.data && r.data.status) {
        store.stats.totalWebto = (store.stats.totalWebto || 0) + 1;
        saveStore();
      }
      return jsonRes(res, r.ok ? 200 : (r.status || 500), r.data);
    } catch (e) {
      return jsonRes(res, 500, { status: false, message: "Server error: " + e.message });
    }
  }

  /* ========== REGISTER ========== */
  if (u.pathname === '/api/register' && req.method === 'POST') {
    try {
      const parsed = JSON.parse(await readBody(req) || '{}');
      const username = (parsed.username || '').trim();
      if (!username) return jsonRes(res, 400, { status:false, message:"Username wajib" });
      if (!store.users[username]) {
        store.users[username] = { joined: Date.now(), role: 'free' };
        store.stats.totalUsers = Object.keys(store.users).length;
        saveStore();
      }
      return jsonRes(res, 200, { status:true });
    } catch(e) { return jsonRes(res, 500, { status:false, message:e.message }); }
  }

  /* ========== MAILBOX ========== */
  if (u.pathname === '/api/mailbox' && req.method === 'GET') {
    const user = u.searchParams.get('user') || '';
    const msgs = (store.mailbox[user] || []).slice().reverse();
    const bcast = (store.broadcasts || []).slice().reverse();
    return jsonRes(res, 200, { status:true, messages: msgs, broadcasts: bcast });
  }

  /* ========== ADMIN ========== */
  if (u.pathname === '/api/admin/login' && req.method === 'POST') {
    try {
      const parsed = JSON.parse(await readBody(req) || '{}');
      if (parsed.user === ADMIN_USER && parsed.pass === ADMIN_PASS) {
        return jsonRes(res, 200, { status:true, message:"Login admin sukses" });
      }
      return jsonRes(res, 401, { status:false, message:"Kredensial admin salah" });
    } catch(e) { return jsonRes(res, 500, { status:false, message:e.message }); }
  }
  if (u.pathname === '/api/admin/stats' && req.method === 'GET' && isAdmin(req)) {
    return jsonRes(res, 200, {
      status: true,
      stats: {
        totalUsers: Object.keys(store.users).length,
        totalReact: store.stats.totalReact || 0,
        totalTiktok: store.stats.totalTiktok || 0,
        totalWebto: store.stats.totalWebto || 0,
        banned: store.banned.length,
        broadcasts: (store.broadcasts || []).length,
        dailyLimit: DAILY_LIMIT,
        serverTime: nowWIB()
      }
    });
  }
  if (u.pathname === '/api/admin/users' && req.method === 'GET' && isAdmin(req)) {
    const list = Object.keys(store.users).map(u => ({
      username: u,
      joined: store.users[u].joined,
      banned: store.banned.includes(u),
      limit: getUserLimit(u),
      messages: (store.mailbox[u] || []).length
    }));
    return jsonRes(res, 200, { status:true, users: list });
  }
  if (u.pathname === '/api/admin/limit' && req.method === 'POST' && isAdmin(req)) {
    try {
      const p = JSON.parse(await readBody(req) || '{}');
      const { username, limit } = p;
      if (!username) return jsonRes(res, 400, { status:false, message:"username wajib" });
      const n = Number(limit);
      if (!Number.isFinite(n) || n < 0) return jsonRes(res, 400, { status:false, message:"limit tidak valid" });
      store.limitOverrides[username] = n;
      saveStore();
      return jsonRes(res, 200, { status:true, message:`Limit ${username} → ${n}` });
    } catch(e) { return jsonRes(res, 500, { status:false, message:e.message }); }
  }
  if (u.pathname === '/api/admin/ban' && req.method === 'POST' && isAdmin(req)) {
    try {
      const p = JSON.parse(await readBody(req) || '{}');
      const { username, action } = p;
      if (!username) return jsonRes(res, 400, { status:false, message:"username wajib" });
      if (action === 'ban') {
        if (!store.banned.includes(username)) store.banned.push(username);
      } else if (action === 'unban') {
        store.banned = store.banned.filter(x => x !== username);
      } else {
        return jsonRes(res, 400, { status:false, message:"action: ban|unban" });
      }
      saveStore();
      return jsonRes(res, 200, { status:true, message:`${username} ${action}ed` });
    } catch(e) { return jsonRes(res, 500, { status:false, message:e.message }); }
  }
  if (u.pathname === '/api/admin/broadcast' && req.method === 'POST' && isAdmin(req)) {
    try {
      const p = JSON.parse(await readBody(req) || '{}');
      const text = (p.message || '').trim();
      if (!text) return jsonRes(res, 400, { status:false, message:"message wajib" });
      store.broadcasts.push({ text, time: nowWIB() });
      saveStore();
      return jsonRes(res, 200, { status:true, message:"Broadcast terkirim ke semua user" });
    } catch(e) { return jsonRes(res, 500, { status:false, message:e.message }); }
  }
  if (u.pathname === '/api/admin/mail' && req.method === 'POST' && isAdmin(req)) {
    try {
      const p = JSON.parse(await readBody(req) || '{}');
      const { username, message } = p;
      if (!username || !message) return jsonRes(res, 400, { status:false, message:"username & message wajib" });
      if (!store.mailbox[username]) store.mailbox[username] = [];
      store.mailbox[username].push({ text: message, time: nowWIB(), read: false });
      saveStore();
      return jsonRes(res, 200, { status:true, message:`Mail terkirim ke ${username}` });
    } catch(e) { return jsonRes(res, 500, { status:false, message:e.message }); }
  }
  if (u.pathname === '/api/admin/reset-daily' && req.method === 'POST' && isAdmin(req)) {
    store.daily = {};
    saveStore();
    return jsonRes(res, 200, { status:true, message:"Kuota harian direset" });
  }

  return jsonRes(res, 200, { status: true, service: "renclouds-rch-v4" });
});

const listenPort = Number(process.env.PORT || 8080);
server.listen(listenPort, '127.0.0.1', () => {
  console.log("Renclouds RCH v4 running on 127.0.0.1:" + listenPort);
});
EOF

cat > /etc/systemd/system/rch-api.service <<EOF
[Unit]
Description=Renclouds Tools v4 API
After=network.target

[Service]
Type=simple
WorkingDirectory=$APIDIR
Environment=PORT=$PORT
Environment=DAILY_LIMIT=$DAILY_LIMIT
Environment=APIKEY=$APIKEY
Environment=ADMIN_USER=$ADMIN_USER
Environment=ADMIN_PASS=$ADMIN_PASS
ExecStart=/usr/bin/node $APIDIR/server.js
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now rch-api
ok "Backend aktif di port $PORT"

# ============================================================
#  FRONTEND — v4.0
# ============================================================
cat > "$WEBROOT/index.html" <<'EOF'
<!DOCTYPE html>
<html lang="id">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover">
<meta name="theme-color" content="#0d101b">
<title>Renclouds Tools • Auto React Channel</title>
<style>
  :root {
    --bg:#0d101b; --surface:#151a2c; --surface-2:#1c233b;
    --border:rgba(255,255,255,.11); --text:#f3f5fc; --muted:#98a2b8;
    --primary:#7c5cff; --primary-2:#ff4fa3;
    --ok:#22c55e; --bad:#ef4444; --warn:#f59e0b;
    --radius:18px;
  }
  * { margin:0; padding:0; box-sizing:border-box; -webkit-tap-highlight-color:transparent; }
  html, body { min-height:100dvh; background:var(--bg); color:var(--text);
    font-family: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; line-height:1.45; }
  body { display:flex; justify-content:center; padding:14px;
    background-image: radial-gradient(circle at 50% -10%, rgba(124,92,255,.22), transparent 55%); }
  .app { width:100%; max-width:540px; display:flex; flex-direction:column; gap:14px; }

  @keyframes iconFloat { 0%,100%{transform:translateY(0) rotate(0)} 50%{transform:translateY(-2px) rotate(-3deg)} }
  @keyframes iconPop { 0%{transform:scale(.86)} 60%{transform:scale(1.14)} 100%{transform:scale(1)} }
  @keyframes iconPulse { 0%,100%{transform:scale(1);opacity:1} 50%{transform:scale(1.08);opacity:.85} }
  @keyframes spin { to{transform:rotate(360deg)} }
  @keyframes fadeUp { from{opacity:0;transform:translateY(8px)} to{opacity:1;transform:translateY(0)} }
  @keyframes countUp { from{opacity:0;transform:translateY(8px)} to{opacity:1;transform:translateY(0)} }
  .anim-float{display:inline-flex;animation:iconFloat 2.8s ease-in-out infinite}
  .anim-pulse{display:inline-flex;animation:iconPulse 2.2s ease-in-out infinite}
  .ico{width:18px;height:18px;flex:none;stroke:currentColor;fill:none;stroke-width:2;stroke-linecap:round;stroke-linejoin:round}
  .ico-sm{width:15px;height:15px}.ico-lg{width:24px;height:24px}

  .card{background:var(--surface);border:1px solid var(--border);border-radius:var(--radius);padding:18px}
  .top{display:flex;align-items:center;justify-content:space-between;gap:12px}
  .brand{display:flex;align-items:center;gap:12px}
  .logo-box{width:46px;height:46px;border-radius:14px;display:grid;place-items:center;
    background:linear-gradient(135deg,var(--primary),var(--primary-2));color:#fff;flex:none}
  .brand-title{font-size:17px;font-weight:700}.brand-sub{font-size:12px;color:var(--muted)}

  .btn{display:inline-flex;align-items:center;justify-content:center;gap:8px;min-height:46px;
    padding:10px 16px;border-radius:13px;border:none;
    background:linear-gradient(135deg,var(--primary),var(--primary-2));
    color:#fff;font-size:14px;font-weight:700;cursor:pointer;
    transition:transform .16s ease,opacity .16s ease}
  .btn:active:not(:disabled){transform:scale(.98)}
  .btn:disabled{opacity:.55;cursor:not-allowed}
  .btn-ghost{background:var(--surface-2);color:var(--text);border:1px solid var(--border)}
  .btn-danger{background:linear-gradient(135deg,#ef4444,#dc2626)}

  /* LANDING */
  #landing{display:block}
  .landing-hero{text-align:center;padding:24px 18px 20px}
  .landing-hero .badge{display:inline-flex;align-items:center;gap:6px;padding:6px 12px;
    border-radius:999px;background:rgba(124,92,255,.18);border:1px solid rgba(124,92,255,.35);
    color:#c3b6ff;font-size:12px;font-weight:600;margin-bottom:14px}
  .landing-hero h1{font-size:clamp(22px,6vw,30px);font-weight:800;margin-bottom:8px;line-height:1.15}
  .landing-hero h1 .grad{background:linear-gradient(135deg,var(--primary),var(--primary-2));
    -webkit-background-clip:text;background-clip:text;color:transparent}
  .landing-hero p{color:var(--muted);font-size:14px;margin-bottom:16px}
  .landing-cta{display:flex;gap:10px;justify-content:center;flex-wrap:wrap}

  .section-title{display:flex;align-items:center;gap:8px;font-size:15px;font-weight:700;margin-bottom:12px}
  .section-title .dot{width:8px;height:8px;border-radius:50%;
    background:linear-gradient(135deg,var(--primary),var(--primary-2))}

  .feature-grid{display:grid;grid-template-columns:1fr 1fr;gap:10px}
  .feature-item{background:var(--surface-2);border:1px solid var(--border);
    border-radius:14px;padding:14px;display:flex;flex-direction:column;gap:8px;
    animation:fadeUp .5s ease both}
  .feature-item:nth-child(2){animation-delay:.06s}
  .feature-item:nth-child(3){animation-delay:.12s}
  .feature-item:nth-child(4){animation-delay:.18s}
  .feature-ico{width:38px;height:38px;border-radius:11px;display:grid;place-items:center;
    background:rgba(124,92,255,.2);color:#b8a4ff}
  .feature-title{font-size:13px;font-weight:700}
  .feature-desc{font-size:12px;color:var(--muted);line-height:1.5}

  .faq-item{background:var(--surface-2);border:1px solid var(--border);border-radius:13px;
    margin-bottom:8px;overflow:hidden}
  .faq-q{width:100%;text-align:left;background:transparent;border:none;color:var(--text);
    padding:13px 14px;font-size:13px;font-weight:600;cursor:pointer;
    display:flex;align-items:center;justify-content:space-between;gap:10px}
  .faq-q .arrow{transition:transform .25s ease;color:var(--muted)}
  .faq-item.open .faq-q .arrow{transform:rotate(180deg)}
  .faq-a{max-height:0;overflow:hidden;transition:max-height .3s ease;
    padding:0 14px;color:var(--muted);font-size:12.5px;line-height:1.6}
  .faq-item.open .faq-a{max-height:200px;padding-bottom:13px}

  /* STATS ANIMATED */
  .stats{display:grid;grid-template-columns:repeat(3,1fr);gap:8px}
  .stat-item{text-align:center;padding:14px 6px;background:var(--surface-2);
    border:1px solid var(--border);border-radius:12px;position:relative;overflow:hidden}
  .stat-item::before{
    content:"";position:absolute;inset:0;
    background:linear-gradient(135deg,rgba(124,92,255,.15),transparent 60%);
    opacity:0;transition:opacity .3s ease;
  }
  .stat-item:hover::before{opacity:1}
  .stat-num{font-size:22px;font-weight:800;color:#b8a4ff;letter-spacing:-.02em;
    display:inline-flex;align-items:center;gap:3px;font-variant-numeric:tabular-nums}
  .stat-num .unit{font-size:14px;font-weight:700;color:#a895ff}
  .stat-label{font-size:11px;color:var(--muted);margin-top:3px;
    display:inline-flex;align-items:center;gap:4px}
  .stat-dot{display:inline-block;width:6px;height:6px;border-radius:50%;
    background:var(--ok);box-shadow:0 0 8px var(--ok);animation:iconPulse 1.8s ease-in-out infinite}

  .trust-list{display:flex;flex-direction:column;gap:9px}
  .trust-item{display:flex;gap:10px;align-items:flex-start;padding:12px;border-radius:12px;
    background:var(--surface-2);border:1px solid var(--border);font-size:12.5px;
    color:var(--muted);line-height:1.55}
  .trust-item .chk{width:24px;height:24px;border-radius:8px;display:grid;place-items:center;
    background:rgba(34,197,94,.18);color:var(--ok);flex:none;margin-top:1px}

  /* AUTH MODAL */
  .auth-backdrop{position:fixed;inset:0;z-index:1000;display:none;align-items:center;
    justify-content:center;padding:20px;background:rgba(0,0,0,.7);backdrop-filter:blur(6px)}
  .auth-backdrop.show{display:flex;animation:fadeUp .25s ease}
  .auth-box{width:100%;max-width:400px;background:var(--surface);border:1px solid var(--border);
    border-radius:22px;padding:24px}
  .auth-box h2{font-size:18px;font-weight:800;margin-bottom:4px}
  .auth-box p.sub{font-size:12.5px;color:var(--muted);margin-bottom:16px}
  .auth-tabs{display:flex;gap:6px;margin-bottom:14px}
  .auth-tab{flex:1;min-height:40px;border-radius:10px;border:1px solid var(--border);
    background:transparent;color:var(--muted);font-size:13px;font-weight:600;cursor:pointer}
  .auth-tab.active{background:rgba(124,92,255,.2);border-color:var(--primary);color:var(--text)}
  .auth-field{margin-bottom:10px}
  .auth-field label{display:block;font-size:12px;margin-bottom:5px;color:var(--muted)}
  .input{width:100%;min-height:44px;padding:10px 13px;border-radius:12px;
    border:1px solid var(--border);background:var(--surface-2);color:var(--text);
    font-size:14px;outline:none;transition:border-color .18s ease}
  .input:focus{border-color:var(--primary)}
  .input::placeholder{color:var(--muted)}
  .auth-msg{margin-top:10px;font-size:12.5px;padding:9px 12px;border-radius:10px;display:none}
  .auth-msg.show{display:block}
  .auth-msg.bad{background:rgba(239,68,68,.15);border:1px solid rgba(239,68,68,.4);color:#ffb3b3}
  .auth-msg.ok{background:rgba(34,197,94,.15);border:1px solid rgba(34,197,94,.4);color:#b6f0c8}
  .auth-close{position:absolute;top:14px;right:14px;background:none;border:none;
    color:var(--muted);font-size:20px;cursor:pointer}

  /* DASHBOARD */
  #dashboard{display:none}
  .user-bar{display:flex;align-items:center;justify-content:space-between;padding:12px 16px;
    background:var(--surface);border:1px solid var(--border);border-radius:16px}
  .user-info{display:flex;align-items:center;gap:10px}
  .user-avatar{width:38px;height:38px;border-radius:12px;display:grid;place-items:center;
    background:linear-gradient(135deg,var(--primary),var(--primary-2));color:#fff;font-weight:700}
  .user-name{font-size:13px;font-weight:700}
  .user-role{font-size:11px;color:var(--muted)}
  .logout-btn{background:none;border:1px solid var(--border);color:var(--muted);
    padding:7px 11px;border-radius:9px;font-size:12px;cursor:pointer}
  .logout-btn:hover{color:var(--text);border-color:var(--primary)}

  .tools-grid{display:grid;grid-template-columns:1fr 1fr;gap:10px}
  .tool-card{background:var(--surface-2);border:1px solid var(--border);border-radius:14px;
    padding:14px;cursor:pointer;transition:transform .16s ease,border-color .16s ease;position:relative}
  .tool-card:active{transform:scale(.97)}
  .tool-card:hover{border-color:var(--primary)}
  .tool-ico{width:40px;height:40px;border-radius:11px;display:grid;place-items:center;
    background:rgba(124,92,255,.2);color:#b8a4ff;margin-bottom:10px}
  .tool-title{font-size:13.5px;font-weight:700;margin-bottom:3px}
  .tool-desc{font-size:11.5px;color:var(--muted);line-height:1.45}
  .tool-card .badge-dot{position:absolute;top:10px;right:10px;width:8px;height:8px;
    border-radius:50%;background:var(--bad);display:none}
  .tool-card .badge-dot.show{display:block}
  .tool-card .tag-new{position:absolute;top:8px;right:8px;padding:2px 7px;
    border-radius:999px;background:linear-gradient(135deg,var(--primary),var(--primary-2));
    color:#fff;font-size:9.5px;font-weight:700;letter-spacing:.02em}

  .quota-pill{display:inline-flex;align-items:center;gap:6px;padding:7px 11px;
    border-radius:999px;background:var(--surface-2);border:1px solid var(--border);
    font-size:12px;font-weight:600;white-space:nowrap}
  .quota-pill strong{color:#a895ff}

  .field-label{display:flex;align-items:center;justify-content:space-between;gap:8px;
    font-size:13px;font-weight:600;margin:14px 0 7px}
  .field-label span.left{display:inline-flex;align-items:center;gap:6px}
  .mini-btn{display:inline-flex;align-items:center;gap:5px;min-height:32px;padding:4px 10px;
    border-radius:9px;border:1px solid var(--border);background:var(--surface-2);
    color:var(--text);font-size:12px;font-weight:500;cursor:pointer}
  .mini-btn:active{transform:scale(.96)}

  .presets{display:flex;flex-wrap:wrap;gap:6px;margin-top:8px}
  .preset-chip{min-height:32px;padding:4px 10px;border-radius:999px;
    border:1px solid var(--border);background:transparent;color:var(--muted);
    font-size:12px;cursor:pointer}
  .preset-chip:hover{color:var(--text);background:var(--surface-2)}

  .emoji-grid{display:grid;grid-template-columns:repeat(6,1fr);gap:7px;margin-top:4px}
  .emoji-btn{min-height:44px;border-radius:12px;border:1px solid var(--border);
    background:var(--surface-2);font-size:19px;display:grid;place-items:center;
    cursor:pointer;transition:transform .16s ease,border-color .16s ease,background .16s ease}
  .emoji-btn:active{transform:scale(.92)}
  .emoji-btn.active{background:rgba(124,92,255,.22);border-color:var(--primary);
    animation:iconPop .24s ease}

  .selected-bar{margin-top:10px;min-height:36px;padding:6px 10px;border-radius:12px;
    background:var(--surface-2);border:1px dashed var(--border);
    display:flex;align-items:center;justify-content:space-between;gap:8px;font-size:12px}
  .selected-list{display:flex;flex-wrap:wrap;align-items:center;gap:5px}
  .tag{display:inline-flex;align-items:center;gap:4px;padding:2px 8px;
    border-radius:8px;background:rgba(124,92,255,.25);font-size:15px;animation:iconPop .2s ease}
  .clear-link{background:none;border:none;color:var(--muted);font-size:12px;cursor:pointer;padding:4px}

  .submit-btn{width:100%;min-height:48px;margin-top:16px;border:none;border-radius:14px;
    background:linear-gradient(135deg,var(--primary),var(--primary-2));
    color:#fff;font-size:15px;font-weight:700;display:flex;align-items:center;
    justify-content:center;gap:8px;cursor:pointer;transition:transform .16s ease,opacity .16s ease}
  .submit-btn:active:not(:disabled){transform:scale(.98)}
  .submit-btn:disabled{opacity:.55;cursor:not-allowed}
  .spinner{width:17px;height:17px;border:2.5px solid rgba(255,255,255,.35);
    border-top-color:#fff;border-radius:50%;animation:spin .75s linear infinite}

  .result{display:none;margin-top:14px;padding:13px;border-radius:14px;
    border:1px solid var(--border);background:var(--surface-2);font-size:13px}
  .result.ok{display:block;border-color:rgba(34,197,94,.45);background:rgba(34,197,94,.1)}
  .result.bad{display:block;border-color:rgba(239,68,68,.45);background:rgba(239,68,68,.1)}
  .result-head{display:flex;align-items:center;gap:7px;font-weight:700;margin-bottom:4px}
  .result pre{margin-top:8px;padding:9px;border-radius:10px;background:rgba(0,0,0,.28);
    font-size:11px;white-space:pre-wrap;word-break:break-word;color:var(--muted);max-height:280px;overflow:auto}
  .result .json-key{color:#a895ff}
  .result .json-str{color:#b6f0c8}
  .result .json-num{color:#ffd699}

  .sec-head{display:flex;align-items:center;justify-content:space-between;margin-bottom:10px}
  .sec-title{display:inline-flex;align-items:center;gap:7px;font-size:13px;font-weight:700}
  .history-list{display:flex;flex-direction:column;gap:8px}
  .history-item{display:flex;align-items:center;justify-content:space-between;gap:10px;
    padding:10px 12px;border-radius:12px;background:var(--surface-2);
    border:1px solid var(--border);font-size:12px;cursor:pointer}
  .history-meta{min-width:0;flex:1}
  .history-url{white-space:nowrap;overflow:hidden;text-overflow:ellipsis;font-weight:500}
  .history-sub{color:var(--muted);font-size:11px;margin-top:2px}
  .empty-state{font-size:12px;color:var(--muted);text-align:center;padding:10px 0}

  /* MAILBOX */
  .mail-item{display:flex;gap:10px;padding:12px;border-radius:12px;background:var(--surface-2);
    border:1px solid var(--border);margin-bottom:8px;font-size:12.5px;line-height:1.55}
  .mail-ico{width:34px;height:34px;border-radius:10px;display:grid;place-items:center;
    flex:none;background:rgba(124,92,255,.2);color:#b8a4ff}
  .mail-body{flex:1;min-width:0}
  .mail-from{font-size:11px;color:#a895ff;font-weight:600;margin-bottom:2px}
  .mail-text{color:var(--text);word-break:break-word}
  .mail-time{font-size:10.5px;color:var(--muted);margin-top:3px}

  /* ADMIN */
  #admin{display:none}
  .admin-tabs{display:flex;gap:6px;margin-bottom:12px;overflow-x:auto;padding-bottom:4px}
  .admin-tab{flex:none;min-height:38px;padding:6px 14px;border-radius:10px;
    border:1px solid var(--border);background:transparent;color:var(--muted);
    font-size:12.5px;font-weight:600;cursor:pointer;white-space:nowrap}
  .admin-tab.active{background:rgba(124,92,255,.2);border-color:var(--primary);color:var(--text)}
  .admin-section{display:none}
  .admin-section.show{display:block;animation:fadeUp .25s ease}

  .admin-user-row{display:flex;align-items:center;justify-content:space-between;gap:8px;
    padding:11px 12px;border-radius:12px;background:var(--surface-2);
    border:1px solid var(--border);margin-bottom:7px;font-size:12.5px}
  .admin-user-row .uname{font-weight:700}
  .admin-user-row .umeta{font-size:10.5px;color:var(--muted);margin-top:2px}
  .admin-user-actions{display:flex;gap:5px;flex:none}
  .admin-mini{min-height:30px;padding:3px 9px;border-radius:8px;border:1px solid var(--border);
    background:transparent;color:var(--text);font-size:11px;font-weight:600;cursor:pointer}
  .admin-mini.ban{color:#ffb3b3;border-color:rgba(239,68,68,.4)}
  .admin-mini.unban{color:#b6f0c8;border-color:rgba(34,197,94,.4)}
  .admin-mini.limit{color:#ffd699;border-color:rgba(245,158,11,.4)}

  .admin-stat-grid{display:grid;grid-template-columns:1fr 1fr;gap:9px;margin-bottom:12px}
  .admin-stat{padding:14px;border-radius:12px;background:var(--surface-2);
    border:1px solid var(--border);text-align:center}
  .admin-stat .num{font-size:22px;font-weight:800;color:#b8a4ff}
  .admin-stat .lbl{font-size:11px;color:var(--muted);margin-top:3px}

  .mailbox-badge{display:inline-block;min-width:18px;height:18px;line-height:18px;
    padding:0 5px;border-radius:9px;background:var(--bad);color:#fff;
    font-size:10.5px;font-weight:700;text-align:center;margin-left:6px}

  .foot{text-align:center;font-size:11px;color:var(--muted)}

  /* MODAL */
  .rc-modal{position:fixed;inset:0;z-index:999999;display:none;align-items:center;
    justify-content:center;padding:20px;background:rgba(0,0,0,.68);backdrop-filter:blur(5px)}
  .rc-modal.show{display:flex;animation:rcFade .2s ease}
  .rc-box{width:100%;max-width:480px;background:#fff;border-radius:10px;
    padding:65px 30px 32px;text-align:center;color:#555;animation:rcPop .3s ease}
  .rc-icon{width:140px;height:140px;margin:0 auto 45px}
  .rc-icon circle{fill:none;stroke-width:5}
  .rc-icon path{fill:none;stroke-width:6;stroke-linecap:round;stroke-linejoin:round}
  .rc-success circle{stroke:#eaf6e3}.rc-success path{stroke:#9bdb7c}
  .rc-failed circle{stroke:#fde5e5}.rc-failed path{stroke:#ed7777}
  .rc-title{font-size:clamp(27px,7vw,40px);font-weight:750;margin-bottom:30px}
  .rc-message{color:#888;font-size:19px;line-height:1.7;margin-bottom:35px}
  .rc-ok{width:178px;min-height:85px;border:0;border-radius:11px;background:#89d0ed;
    color:white;font-size:30px;cursor:pointer;transition:.2s}
  .rc-ok:active{transform:scale(.95)}
  @keyframes rcFade{from{opacity:0}to{opacity:1}}
  @keyframes rcPop{from{opacity:0;transform:scale(.88)}to{opacity:1;transform:scale(1)}}

  @media (prefers-reduced-motion:reduce){
    .anim-float,.anim-pulse,.emoji-btn.active,.tag,.spinner,.rc-modal.show,.rc-box,.feature-item,
    .stat-dot{animation:none}
  }
</style>
</head>
<body>
<div class="app">

  <!-- ================= LANDING ================= -->
  <div id="landing">
    <section class="card landing-hero">
      <div class="badge">
        <span class="anim-pulse"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M12 2c2.8 3.2 6 6.2 6 10.5a6 6 0 1 1-12 0c0-2.4 1.3-4.5 3-6.5-.2 1.8.8 3.2 2.2 3.2 1.2 0 1.8-1.4.8-7.2z"/></svg></span>
        Renclouds Tools • v4.0
      </div>
      <h1>Auto React Channel <span class="grad">WhatsApp</span> Tanpa Ribet</h1>
      <p>Kirim reaction ke channel WhatsApp favoritmu hanya dalam hitungan detik. Gratis, cepat, dan aman.</p>
      <div class="landing-cta">
        <button class="btn" id="openLogin"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M15 3h4a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2h-4"/><path d="m10 17 5-5-5-5"/><path d="M15 12H3"/></svg> Masuk</button>
        <button class="btn btn-ghost" id="openRegister"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2"/><circle cx="9" cy="7" r="4"/><path d="M19 8v6M22 11h-6"/></svg> Daftar</button>
      </div>
    </section>

    <section class="card">
      <div class="stats" id="statsBox">
        <div class="stat-item">
          <div class="stat-num"><span data-count="10000" data-suffix="+">0</span></div>
          <div class="stat-label">React Terkirim</div>
        </div>
        <div class="stat-item">
          <div class="stat-num"><span data-count="99.9" data-suffix="%">0</span></div>
          <div class="stat-label">Uptime</div>
        </div>
        <div class="stat-item">
          <div class="stat-num"><span data-count="24" data-suffix="/7">0</span></div>
          <div class="stat-label"><span class="stat-dot"></span> Online</div>
        </div>
      </div>
    </section>

    <section class="card">
      <div class="section-title"><span class="dot"></span> Kenapa Pilih Kami?</div>
      <div class="feature-grid">
        <div class="feature-item">
          <div class="feature-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><path d="M13 2 3 14h9l-1 8 10-12h-9l1-8z"/></svg></div>
          <div class="feature-title">Super Cepat</div>
          <div class="feature-desc">React terkirim dalam &lt; 5 detik. Server online 24/7.</div>
        </div>
        <div class="feature-item">
          <div class="feature-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><rect x="3" y="11" width="18" height="11" rx="2"/><path d="M7 11V7a5 5 0 0 1 10 0v4"/></svg></div>
          <div class="feature-title">Aman &amp; Privasi</div>
          <div class="feature-desc">Tidak menyimpan data channel atau nomor kamu.</div>
        </div>
        <div class="feature-item">
          <div class="feature-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><circle cx="12" cy="12" r="10"/><path d="M8 14s1.5 2 4 2 4-2 4-2"/><line x1="9" y1="9" x2="9.01" y2="9"/><line x1="15" y1="9" x2="15.01" y2="9"/></svg></div>
          <div class="feature-title">Emoji Custom</div>
          <div class="feature-desc">Pilih hingga 5 emoji favoritmu untuk tiap react.</div>
        </div>
        <div class="feature-item">
          <div class="feature-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><path d="M12 20V10"/><path d="M18 20V4"/><path d="M6 20v-4"/></svg></div>
          <div class="feature-title">Multi Tools</div>
          <div class="feature-desc">React WA, TikTok Downloader, Web to Prompt.</div>
        </div>
      </div>
    </section>

    <section class="card">
      <div class="section-title"><span class="dot"></span> Apakah Renclouds Tools Aman?</div>
      <div class="trust-list">
        <div class="trust-item"><span class="chk"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg></span><div><b>HTTPS / SSL Aktif</b> — semua data terenkripsi.</div></div>
        <div class="trust-item"><span class="chk"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg></span><div><b>Tidak Menyimpan Data</b> — link channel tidak disimpan.</div></div>
        <div class="trust-item"><span class="chk"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg></span><div><b>Rate Limit</b> — cegah penyalahgunaan &amp; jaga stabilitas.</div></div>
        <div class="trust-item"><span class="chk"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg></span><div><b>Admin Aktif</b> — bisa atur limit &amp; kirim broadcast.</div></div>
      </div>
    </section>

    <section class="card">
      <div class="section-title"><span class="dot"></span> Pertanyaan Umum (FAQ)</div>
      <div class="faq-item">
        <button class="faq-q">Apakah layanan ini gratis? <span class="arrow">▾</span></button>
        <div class="faq-a">Ya, 100% gratis. Cukup daftar akun dan langsung bisa pakai semua tools.</div>
      </div>
      <div class="faq-item">
        <button class="faq-q">Berapa limit react per hari? <span class="arrow">▾</span></button>
        <div class="faq-a">Default 2 react/hari per IP. Admin bisa atur per-user. Reset 00:00 WIB.</div>
      </div>
      <div class="faq-item">
        <button class="faq-q">Tools apa saja yang tersedia? <span class="arrow">▾</span></button>
        <div class="faq-a">RCH React (WA), TikTok Downloader, Web to Prompt, Cek Kuota, Riwayat Lokal, Mailbox.</div>
      </div>
      <div class="faq-item">
        <button class="faq-q">Kenapa react saya gagal? <span class="arrow">▾</span></button>
        <div class="faq-a">Biasanya karena link tidak valid, kuota habis, atau akun dibanned admin.</div>
      </div>
    </section>

    <footer class="foot">Renclouds Tools v4.0 • Limit 2 react / hari • Reset 00:00 WIB</footer>
  </div>

  <!-- ================= DASHBOARD ================= -->
  <div id="dashboard">
    <div class="user-bar">
      <div class="user-info">
        <div class="user-avatar" id="userAvatar">U</div>
        <div>
          <div class="user-name" id="userName">User</div>
          <div class="user-role" id="userRole">Free Member</div>
        </div>
      </div>
      <button class="logout-btn" id="logoutBtn">Keluar</button>
    </div>

    <section class="card">
      <div class="top">
        <div class="brand">
          <div class="logo-box anim-float" aria-hidden="true">
            <svg class="ico" viewBox="0 0 24 24"><path d="M12 2c2.8 3.2 6 6.2 6 10.5a6 6 0 1 1-12 0c0-2.4 1.3-4.5 3-6.5-.2 1.8.8 3.2 2.2 3.2 1.2 0 1.8-1.4.8-7.2z"/></svg>
          </div>
          <div>
            <div class="brand-title">Renclouds Tools</div>
            <div class="brand-sub">Pilih tool di bawah ini</div>
          </div>
        </div>
        <div class="quota-pill" title="Sisa kuota harian (reset 00:00 WIB)">
          <span class="anim-pulse" aria-hidden="true"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M13 2 3 14h9l-1 8 10-12h-9l1-8z"/></svg></span>
          <span id="quotaText">Kuota: <strong>2/2</strong></span>
        </div>
      </div>
    </section>

    <section class="card">
      <div class="section-title"><span class="dot"></span> Tools Tersedia</div>
      <div class="tools-grid">
        <div class="tool-card" data-tool="react">
          <div class="tool-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><path d="M12 2c2.8 3.2 6 6.2 6 10.5a6 6 0 1 1-12 0c0-2.4 1.3-4.5 3-6.5-.2 1.8.8 3.2 2.2 3.2 1.2 0 1.8-1.4.8-7.2z"/></svg></div>
          <div class="tool-title">RCH React</div>
          <div class="tool-desc">Kirim reaction ke channel WhatsApp (max 5 emoji).</div>
        </div>
        <div class="tool-card" data-tool="tiktok">
          <span class="tag-new">NEW</span>
          <div class="tool-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><path d="M9 12a4 4 0 1 0 4 4V4a5 5 0 0 0 5 5"/></svg></div>
          <div class="tool-title">TikTok Download</div>
          <div class="tool-desc">Download video TikTok tanpa watermark.</div>
        </div>
        <div class="tool-card" data-tool="webtoprompt">
          <span class="tag-new">NEW</span>
          <div class="tool-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><path d="m16 18 6-6-6-6"/><path d="m8 6-6 6 6 6"/><line x1="14" y1="4" x2="10" y2="20"/></svg></div>
          <div class="tool-title">Web to Prompt</div>
          <div class="tool-desc">Ubah URL website jadi prompt AI.</div>
        </div>
        <div class="tool-card" data-tool="quota">
          <div class="tool-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><path d="M13 2 3 14h9l-1 8 10-12h-9l1-8z"/></svg></div>
          <div class="tool-title">Cek Kuota</div>
          <div class="tool-desc">Lihat sisa kuota react kamu hari ini.</div>
        </div>
        <div class="tool-card" data-tool="history">
          <div class="tool-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/></svg></div>
          <div class="tool-title">Riwayat Lokal</div>
          <div class="tool-desc">Lihat &amp; pakai ulang riwayat.</div>
        </div>
        <div class="tool-card" data-tool="mailbox">
          <div class="tool-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><rect x="3" y="5" width="18" height="14" rx="2"/><path d="m3 7 9 6 9-6"/></svg></div>
          <div class="tool-title">Mailbox <span class="mailbox-badge" id="mailBadge" style="display:none;">0</span></div>
          <div class="tool-desc">Pesan &amp; info dari admin.</div>
        </div>
        <div class="tool-card" data-tool="about">
          <div class="tool-ico"><svg class="ico ico-lg" viewBox="0 0 24 24"><circle cx="12" cy="12" r="10"/><path d="M12 16v-4"/><path d="M12 8h.01"/></svg></div>
          <div class="tool-title">Tentang</div>
          <div class="tool-desc">Info layanan, kontak &amp; kebijakan.</div>
        </div>
      </div>
    </section>

    <!-- RCH REACT -->
    <section class="card" id="tool-react">
      <div class="section-title"><span class="dot"></span> RCH React</div>
      <div class="field-label">
        <span class="left"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M10 13a5 5 0 0 0 7.54.54l3-3a5 5 0 0 0-7.07-7.07l-1.72 1.71"/><path d="M14 11a5 5 0 0 0-7.54-.54l-3 3a5 5 0 0 0 7.07 7.07l1.71-1.71"/></svg> Link Channel WhatsApp</span>
        <button type="button" class="mini-btn" id="pasteBtn"><svg class="ico ico-sm" viewBox="0 0 24 24"><rect x="8" y="2" width="8" height="4" rx="1"/><path d="M16 4h2a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h2"/></svg> Tempel</button>
      </div>
      <input id="link" class="input" type="url" inputmode="url" autocomplete="off" placeholder="https://whatsapp.com/channel/xxxxx/185">

      <div class="field-label">
        <span class="left"><svg class="ico ico-sm" viewBox="0 0 24 24"><circle cx="12" cy="12" r="10"/><path d="M8 14s1.5 2 4 2 4-2 4-2"/><line x1="9" y1="9" x2="9.01" y2="9"/><line x1="15" y1="9" x2="15.01" y2="9"/></svg> Pilih Emoji (<span id="countLabel">0</span>/5)</span>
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
        <svg class="ico" viewBox="0 0 24 24"><path d="m22 2-7 20-4-9-9-4 20-7z"/><path d="M22 2 11 13"/></svg>
        Kirim React
      </button>
      <div class="result" id="result" role="status" aria-live="polite"></div>
    </section>

    <!-- TIKTOK DOWNLOADER -->
    <section class="card" id="tool-tiktok" style="display:none;">
      <div class="section-title"><span class="dot"></span> TikTok Downloader</div>
      <div class="field-label">
        <span class="left"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M9 12a4 4 0 1 0 4 4V4a5 5 0 0 0 5 5"/></svg> Link Video TikTok</span>
        <button type="button" class="mini-btn" id="ttPaste"><svg class="ico ico-sm" viewBox="0 0 24 24"><rect x="8" y="2" width="8" height="4" rx="1"/><path d="M16 4h2a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h2"/></svg> Tempel</button>
      </div>
      <input id="ttLink" class="input" type="url" inputmode="url" autocomplete="off" placeholder="https://www.tiktok.com/@user/video/123...">
      <button class="submit-btn" id="ttBtn" type="button">
        <svg class="ico" viewBox="0 0 24 24"><path d="M12 3v14"/><path d="m7 12 5 5 5-5"/><path d="M5 21h14"/></svg>
        Download TikTok
      </button>
      <div class="result" id="ttResult" role="status" aria-live="polite"></div>
    </section>

    <!-- WEB TO PROMPT -->
    <section class="card" id="tool-webtoprompt" style="display:none;">
      <div class="section-title"><span class="dot"></span> Web to Prompt</div>
      <div class="field-label">
        <span class="left"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="m16 18 6-6-6-6"/><path d="m8 6-6 6 6 6"/><line x1="14" y1="4" x2="10" y2="20"/></svg> URL Website</span>
        <button type="button" class="mini-btn" id="wtPaste"><svg class="ico ico-sm" viewBox="0 0 24 24"><rect x="8" y="2" width="8" height="4" rx="1"/><path d="M16 4h2a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h2"/></svg> Tempel</button>
      </div>
      <input id="wtLink" class="input" type="url" inputmode="url" autocomplete="off" placeholder="https://contoh.com">
      <button class="submit-btn" id="wtBtn" type="button">
        <svg class="ico" viewBox="0 0 24 24"><path d="m16 18 6-6-6-6"/><path d="m8 6-6 6 6 6"/></svg>
        Generate Prompt
      </button>
      <div class="result" id="wtResult" role="status" aria-live="polite"></div>
    </section>

    <!-- QUOTA -->
    <section class="card" id="tool-quota" style="display:none;">
      <div class="section-title"><span class="dot"></span> Cek Kuota</div>
      <div class="result ok" style="display:block;">
        <div class="result-head"><svg class="ico ico-sm" style="color:var(--ok)" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg> Kuota Harian Kamu</div>
        <div id="quotaDetail" style="font-size:13px;color:var(--muted);margin-top:6px;">Memuat...</div>
      </div>
      <button class="btn btn-ghost" id="refreshQuota" style="width:100%;margin-top:12px;">Refresh Kuota</button>
    </section>

    <!-- HISTORY -->
    <section class="card" id="tool-history" style="display:none;">
      <div class="sec-head">
        <div class="sec-title"><svg class="ico ico-sm" viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/></svg> Riwayat Lokal</div>
        <button type="button" class="mini-btn" id="clearHistoryBtn">Hapus</button>
      </div>
      <div class="history-list" id="historyList"></div>
    </section>

    <!-- MAILBOX -->
    <section class="card" id="tool-mailbox" style="display:none;">
      <div class="sec-head">
        <div class="sec-title"><svg class="ico ico-sm" viewBox="0 0 24 24"><rect x="3" y="5" width="18" height="14" rx="2"/><path d="m3 7 9 6 9-6"/></svg> Mailbox</div>
        <button type="button" class="mini-btn" id="refreshMail">Refresh</button>
      </div>
      <div id="mailList"></div>
    </section>

    <!-- ABOUT -->
    <section class="card" id="tool-about" style="display:none;">
      <div class="section-title"><span class="dot"></span> Tentang Renclouds Tools</div>
      <p style="font-size:13px;color:var(--muted);line-height:1.7;">
        Renclouds Tools adalah layanan gratis untuk mengirim reaction ke channel WhatsApp,
        download video TikTok, dan mengubah website jadi prompt AI.
        Dibuat dengan cinta oleh <b style="color:var(--text);">Ren Clouds</b>.
      </p>
      <div class="trust-list" style="margin-top:12px;">
        <div class="trust-item"><span class="chk"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg></span><div>Versi: <b>4.0</b></div></div>
        <div class="trust-item"><span class="chk"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg></span><div>Limit: <b>2 react/hari</b> (reset 00:00 WIB)</div></div>
        <div class="trust-item"><span class="chk"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg></span><div>Creator: <b>Ren Clouds</b></div></div>
      </div>
    </section>

    <footer class="foot">Renclouds Tools v4.0 • Limit 2 react / hari • Reset 00:00 WIB</footer>
  </div>

  <!-- ================= ADMIN PANEL ================= -->
  <div id="admin">
    <div class="user-bar" style="background:linear-gradient(135deg,#1a1436,#2a1a3e);border-color:rgba(245,158,11,.4);">
      <div class="user-info">
        <div class="user-avatar" style="background:linear-gradient(135deg,#f59e0b,#ef4444);">A</div>
        <div>
          <div class="user-name">Admin Panel</div>
          <div class="user-role" style="color:#ffd699;">Renclouds Tools v4.0</div>
        </div>
      </div>
      <button class="logout-btn" id="adminLogout">Keluar</button>
    </div>

    <section class="card">
      <div class="admin-tabs">
        <button class="admin-tab active" data-atab="stats">Statistik</button>
        <button class="admin-tab" data-atab="users">Users</button>
        <button class="admin-tab" data-atab="broadcast">Broadcast</button>
        <button class="admin-tab" data-atab="mail">Kirim Mail</button>
      </div>

      <div class="admin-section show" id="atab-stats">
        <div class="section-title"><span class="dot"></span> Statistik Server</div>
        <div class="admin-stat-grid">
          <div class="admin-stat"><div class="num" id="asTotalUsers">0</div><div class="lbl">Total User</div></div>
          <div class="admin-stat"><div class="num" id="asTotalReact">0</div><div class="lbl">Total React</div></div>
          <div class="admin-stat"><div class="num" id="asTotalTiktok">0</div><div class="lbl">TikTok DL</div></div>
          <div class="admin-stat"><div class="num" id="asTotalWebto">0</div><div class="lbl">Web to Prompt</div></div>
          <div class="admin-stat"><div class="num" id="asBanned">0</div><div class="lbl">Banned</div></div>
          <div class="admin-stat"><div class="num" id="asBcast">0</div><div class="lbl">Broadcast</div></div>
        </div>
        <div class="result ok" style="display:block;margin-top:6px;">
          <div class="result-head"><svg class="ico ico-sm" style="color:var(--ok)" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg> Info Server</div>
          <div id="asServerTime" style="font-size:12.5px;color:var(--muted);margin-top:6px;">-</div>
        </div>
        <button class="btn btn-ghost" id="asRefresh" style="width:100%;margin-top:12px;">Refresh Stats</button>
      </div>

      <div class="admin-section" id="atab-users">
        <div class="sec-head">
          <div class="sec-title"><svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2"/><circle cx="9" cy="7" r="4"/></svg> Kelola User</div>
          <button type="button" class="mini-btn" id="usersRefresh">Refresh</button>
        </div>
        <div id="usersList"><div class="empty-state">Memuat...</div></div>
      </div>

      <div class="admin-section" id="atab-broadcast">
        <div class="section-title"><span class="dot"></span> Broadcast ke Semua User</div>
        <textarea id="bcastMsg" class="input" rows="4" placeholder="Tulis pesan broadcast..." style="min-height:100px;resize:vertical;font-family:inherit;"></textarea>
        <button class="btn" id="bcastSend" style="width:100%;margin-top:10px;">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="m22 2-7 20-4-9-9-4 20-7z"/></svg> Kirim Broadcast
        </button>
        <div id="bcastResult" style="margin-top:10px;"></div>
      </div>

      <div class="admin-section" id="atab-mail">
        <div class="section-title"><span class="dot"></span> Kirim Pesan ke User</div>
        <div class="auth-field">
          <label>Username Tujuan</label>
          <input class="input" id="mailUser" type="text" placeholder="username">
        </div>
        <div class="auth-field">
          <label>Pesan</label>
          <textarea id="mailMsg" class="input" rows="3" placeholder="Tulis pesan..." style="min-height:90px;resize:vertical;font-family:inherit;"></textarea>
        </div>
        <button class="btn" id="mailSend" style="width:100%;">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><rect x="3" y="5" width="18" height="14" rx="2"/><path d="m3 7 9 6 9-6"/></svg> Kirim Mail
        </button>
        <div id="mailResult" style="margin-top:10px;"></div>
      </div>
    </section>

    <footer class="foot">Admin Panel • Renclouds Tools v4.0</footer>
  </div>
</div>

<!-- AUTH MODAL -->
<div class="auth-backdrop" id="authModal">
  <div class="auth-box" style="position:relative;">
    <button class="auth-close" id="authClose">✕</button>
    <h2 id="authTitle">Masuk</h2>
    <p class="sub" id="authSub">Selamat datang kembali di Renclouds Tools!</p>
    <div class="auth-tabs">
      <button class="auth-tab active" data-mode="login">Masuk</button>
      <button class="auth-tab" data-mode="register">Daftar</button>
    </div>
    <div id="registerOnly" style="display:none;">
      <div class="auth-field">
        <label>Username</label>
        <input class="input" id="regUser" type="text" placeholder="username" autocomplete="username">
      </div>
    </div>
    <div class="auth-field" id="loginUserField">
      <label>Username</label>
      <input class="input" id="loginUser" type="text" placeholder="username" autocomplete="username">
    </div>
    <div class="auth-field">
      <label>Password</label>
      <input class="input" id="authPass" type="password" placeholder="••••••••" autocomplete="current-password">
    </div>
    <button class="btn" id="authSubmit" style="width:100%;margin-top:6px;">Masuk</button>
    <div class="auth-msg" id="authMsg"></div>
  </div>
</div>

<!-- MODAL SUKSES/GAGAL -->
<div class="rc-modal" id="rcModal">
  <div class="rc-box" role="alertdialog" aria-modal="true" aria-labelledby="rcTitle">
    <svg id="rcIcon" class="rc-icon rc-success" viewBox="0 0 100 100">
      <circle cx="50" cy="50" r="43"/>
      <path id="rcPath" d="M26 51 L42 67 L75 33"/>
    </svg>
    <div class="rc-title" id="rcTitle">Berhasil!</div>
    <div class="rc-message" id="rcMessage">Berhasil Rendzz</div>
    <button class="rc-ok" onclick="closeRCModal()">OK</button>
  </div>
</div>

<script>
const $ = id => document.getElementById(id);
const EMOJIS = ["🔥","❤️","😂","😹","🗿","👍","⚡","✨","💯","😎","🥰","🥳"];
const MAX = 5;
const HISTORY_KEY = "renclouds_rch_history_v1";
const AUTH_KEY = "renclouds_auth_v1";
const USERS_KEY = "renclouds_users_v1";
const ADMIN_KEY = "renclouds_admin_v1";

let picked = [];
let currentUser = null;
let isAdminMode = false;

/* ---------- MODAL ---------- */
function showRCStatus(type, username = "User") {
  const modal = $("rcModal"), icon = $("rcIcon"), path = $("rcPath"),
        title = $("rcTitle"), message = $("rcMessage");
  if (type === "success") {
    icon.className = "rc-icon rc-success";
    path.setAttribute("d", "M26 51 L42 67 L75 33");
    title.textContent = "Berhasil!";
    message.textContent = "Berhasil " + username;
  } else {
    icon.className = "rc-icon rc-failed";
    path.setAttribute("d", "M34 34 L66 66 M66 34 L34 66");
    title.textContent = "Gagal!";
    message.textContent = "Aduh maaf " + username + " Gagal nih";
  }
  modal.classList.add("show");
}
function closeRCModal() { $("rcModal").classList.remove("show"); }
$("rcModal").addEventListener("click", e => { if (e.target.id === "rcModal") closeRCModal(); });

/* ---------- STATS COUNTER ANIMATION ---------- */
function animateCounters() {
  document.querySelectorAll("[data-count]").forEach(el => {
    const target = parseFloat(el.dataset.count);
    const suffix = el.dataset.suffix || "";
    const isFloat = target % 1 !== 0;
    const duration = 1400;
    const start = performance.now();
    function tick(now) {
      const t = Math.min(1, (now - start) / duration);
      const eased = 1 - Math.pow(1 - t, 3);
      const val = target * eased;
      if (isFloat) el.textContent = val.toFixed(1) + suffix;
      else if (target >= 1000) el.textContent = Math.floor(val).toLocaleString("id-ID") + suffix;
      else el.textContent = Math.floor(val) + suffix;
      if (t < 1) requestAnimationFrame(tick);
      else if (isFloat) el.textContent = target.toFixed(1) + suffix;
      else el.textContent = (target >= 1000 ? target.toLocaleString("id-ID") : target) + suffix;
    }
    requestAnimationFrame(tick);
  });
}

/* ---------- AUTH ---------- */
function loadUsers() {
  try { return JSON.parse(localStorage.getItem(USERS_KEY) || "{}"); }
  catch { return {}; }
}
function saveUsers(u) { localStorage.setItem(USERS_KEY, JSON.stringify(u)); }

function openAuth(mode = "login") {
  $("authModal").classList.add("show");
  setAuthMode(mode);
  $("authMsg").className = "auth-msg";
}
function closeAuth() { $("authModal").classList.remove("show"); }
function setAuthMode(mode) {
  document.querySelectorAll(".auth-tab").forEach(t => t.classList.toggle("active", t.dataset.mode === mode));
  if (mode === "register") {
    $("authTitle").textContent = "Daftar";
    $("authSub").textContent = "Buat akun gratis, langsung bisa pakai.";
    $("registerOnly").style.display = "block";
    $("loginUserField").style.display = "none";
    $("authSubmit").textContent = "Daftar";
  } else {
    $("authTitle").textContent = "Masuk";
    $("authSub").textContent = "Selamat datang kembali!";
    $("registerOnly").style.display = "none";
    $("loginUserField").style.display = "block";
    $("authSubmit").textContent = "Masuk";
  }
  $("authSubmit").dataset.mode = mode;
}
document.querySelectorAll(".auth-tab").forEach(t => t.onclick = () => setAuthMode(t.dataset.mode));
$("authClose").onclick = closeAuth;
$("openLogin").onclick = () => openAuth("login");
$("openRegister").onclick = () => openAuth("register");
$("authModal").addEventListener("click", e => { if (e.target.id === "authModal") closeAuth(); });

function showAuthMsg(type, text) {
  const m = $("authMsg");
  m.className = "auth-msg show " + (type === "ok" ? "ok" : "bad");
  m.textContent = text;
}

$("authSubmit").onclick = async () => {
  const mode = $("authSubmit").dataset.mode;
  const pass = $("authPass").value;
  let username;

  if (mode === "login" && $("loginUser").value.trim() === "renn" && pass === "renn11") {
    localStorage.setItem(ADMIN_KEY, "1");
    closeAuth();
    enterAdmin();
    return;
  }

  if (mode === "register") {
    username = $("regUser").value.trim();
    if (!username) return showAuthMsg("bad", "Username wajib diisi.");
    if (!/^[a-zA-Z0-9_]{3,20}$/.test(username)) return showAuthMsg("bad", "Username 3-20 karakter, huruf/angka/_.");
    if (pass.length < 4) return showAuthMsg("bad", "Password minimal 4 karakter.");
    const users = loadUsers();
    if (users[username]) return showAuthMsg("bad", "Username sudah dipakai.");
    users[username] = { pass, joined: Date.now() };
    saveUsers(users);
    localStorage.setItem(AUTH_KEY, username);
    currentUser = username;
    try {
      await fetch("/api/register", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ username })
      });
    } catch {}
    closeAuth();
    enterDashboard();
    showRCStatus("success", username);
  } else {
    username = $("loginUser").value.trim();
    const users = loadUsers();
    if (!users[username]) return showAuthMsg("bad", "Akun tidak ditemukan. Daftar dulu.");
    if (users[username].pass !== pass) return showAuthMsg("bad", "Password salah.");
    localStorage.setItem(AUTH_KEY, username);
    currentUser = username;
    closeAuth();
    enterDashboard();
    showRCStatus("success", username);
  }
};

/* ---------- NAVIGATION ---------- */
function enterDashboard() {
  $("landing").style.display = "none";
  $("admin").style.display = "none";
  $("dashboard").style.display = "block";
  $("userName").textContent = currentUser;
  $("userRole").textContent = "Free Member";
  $("userAvatar").textContent = currentUser.charAt(0).toUpperCase();
  showTool("react");
  fetchQuota();
  renderHistory();
  checkMailboxBadge();
}
function showLanding() {
  $("landing").style.display = "block";
  $("dashboard").style.display = "none";
  $("admin").style.display = "none";
  currentUser = null;
  isAdminMode = false;
}
function enterAdmin() {
  isAdminMode = true;
  $("landing").style.display = "none";
  $("dashboard").style.display = "none";
  $("admin").style.display = "block";
  adminRefreshStats();
  adminRefreshUsers();
}
$("logoutBtn").onclick = () => {
  localStorage.removeItem(AUTH_KEY);
  showLanding();
  window.scrollTo({ top: 0, behavior: "smooth" });
};
$("adminLogout").onclick = () => {
  localStorage.removeItem(ADMIN_KEY);
  showLanding();
  window.scrollTo({ top: 0, behavior: "smooth" });
};

/* ---------- TOOLS ---------- */
function showTool(name) {
  ["react","tiktok","webtoprompt","quota","history","mailbox","about"].forEach(t => {
    const el = $("tool-" + t);
    if (el) el.style.display = (t === name) ? "block" : "none";
  });
  if (name === "quota") refreshQuotaDetail();
  if (name === "history") renderHistory();
  if (name === "mailbox") loadMailbox();
}
document.querySelectorAll(".tool-card").forEach(c => c.onclick = () => showTool(c.dataset.tool));

/* ---------- EMOJI ---------- */
const grid = $("emojiGrid"), selectedBox = $("selected"), countLabel = $("countLabel");
const btnMap = new Map();
EMOJIS.forEach(e => {
  const b = document.createElement("button");
  b.type = "button"; b.className = "emoji-btn"; b.textContent = e;
  b.setAttribute("aria-label", "Emoji " + e);
  b.onclick = () => toggleEmoji(e);
  grid.appendChild(b);
  btnMap.set(e, b);
});
function syncButtons() {
  btnMap.forEach((b, e) => b.classList.toggle("active", picked.includes(e)));
  countLabel.textContent = String(picked.length);
  selectedBox.innerHTML = picked.length
    ? picked.map(e => `<span class="tag">${e}</span>`).join("")
    : `<span style="color:var(--muted)">Belum ada emoji dipilih</span>`;
}
function toggleEmoji(e) {
  if (picked.includes(e)) picked = picked.filter(x => x !== e);
  else {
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
  } catch { showRCStatus("failed", "clipboard"); }
};

/* ---------- RESULT RENDER ---------- */
function escapeHtml(s) {
  return String(s).replace(/[&<>"']/g, c => ({ "&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;" }[c]));
}
function colorizeJson(jsonStr) {
  return escapeHtml(jsonStr)
    .replace(/"([^"]+)":/g, '<span class="json-key">"$1"</span>:')
    .replace(/: "(.*?)"/g, ': <span class="json-str">"$1"</span>')
    .replace(/: (\d+\.?\d*)/g, ': <span class="json-num">$1</span>');
}
function showResult(boxId, ok, message, rawObj = null, customHtml = null) {
  const box = $(boxId);
  box.className = "result " + (ok ? "ok" : "bad");
  const icon = ok
    ? `<svg class="ico ico-sm" style="color:var(--ok)" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg>`
    : `<svg class="ico ico-sm" style="color:var(--bad)" viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="m15 9-6 6M9 9l6 6"/></svg>`;
  let body = customHtml || "";
  if (rawObj) {
    const json = JSON.stringify(rawObj, null, 2);
    body += `<pre>${colorizeJson(json)}</pre>`;
  }
  box.innerHTML = `<div class="result-head">${icon}<span>${escapeHtml(message)}</span></div>${body}`;
}

/* ---------- RCH REACT ---------- */
$("sendBtn").onclick = async () => {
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
      body: JSON.stringify({ link, emojis: picked, user: currentUser })
    });
    const data = await res.json();
    if (data && data.quota) updateQuotaUI(data.quota);
    if (data && data.status) {
      const r = data.result || {};
      const total = r.sukses ?? r.total ?? "OK";
      showResult("result", true, `Berhasil mengirim react (${total}) • ${picked.join(" ")}`, data);
      saveHistory({ link, emojis: [...picked], time: new Date().toLocaleTimeString("id-ID", { hour:"2-digit", minute:"2-digit" }) });
      showRCStatus("success", currentUser || "User");
    } else {
      showResult("result", false, (data && data.message) || "Gagal mengirim react.", data);
      showRCStatus("failed", currentUser || "User");
    }
  } catch (err) {
    showResult("result", false, "Kesalahan jaringan: " + err.message);
    showRCStatus("failed", currentUser || "User");
  } finally {
    $("sendBtn").disabled = false;
    $("sendBtn").innerHTML = prev;
  }
};

/* ---------- TIKTOK DOWNLOADER ---------- */
$("ttPaste").onclick = async () => {
  try {
    const t = await navigator.clipboard.readText();
    if (t) { $("ttLink").value = t.trim(); $("ttLink").focus(); }
  } catch { showRCStatus("failed", "clipboard"); }
};
$("ttBtn").onclick = async () => {
  const link = $("ttLink").value.trim();
  if (!link) return showRCStatus("failed", currentUser || "User");

  $("ttBtn").disabled = true;
  const prev = $("ttBtn").innerHTML;
  $("ttBtn").innerHTML = `<span class="spinner"></span> Mengunduh...`;

  try {
    const res = await fetch("/api/tiktok", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ link, user: currentUser })
    });
    const data = await res.json();
    if (data && data.status) {
      const d = data.data || data.result || {};
      const title = d.title || data.title || "Video TikTok";
      const author = d.author?.nickname || d.author || "";
      const downloadUrl = d.play || d.video || d.download || d.url || data.url || "";
      let html = "";
      if (downloadUrl) {
        html = `<div style="margin-top:10px;">
          <a href="${escapeHtml(downloadUrl)}" target="_blank" rel="noopener"
             style="display:inline-flex;align-items:center;gap:6px;padding:9px 14px;border-radius:10px;
                    background:linear-gradient(135deg,var(--primary),var(--primary-2));color:#fff;
                    font-size:13px;font-weight:700;text-decoration:none;">
            <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M12 3v14"/><path d="m7 12 5 5 5-5"/><path d="M5 21h14"/></svg>
            Download Video
          </a>
        </div>`;
      }
      if (d.audio || d.music) {
        html += `<div style="margin-top:8px;">
          <a href="${escapeHtml(d.audio || d.music)}" target="_blank" rel="noopener"
             style="display:inline-flex;align-items:center;gap:6px;padding:9px 14px;border-radius:10px;
                    background:var(--surface-2);border:1px solid var(--border);color:var(--text);
                    font-size:13px;font-weight:600;text-decoration:none;">
            🎵 Download Audio
          </a>
        </div>`;
      }
      showResult("ttResult", true, `Berhasil: ${title}${author ? " • @" + author : ""}`, data, html);
      showRCStatus("success", currentUser || "User");
    } else {
      showResult("ttResult", false, (data && data.message) || "Gagal download TikTok.", data);
      showRCStatus("failed", currentUser || "User");
    }
  } catch (err) {
    showResult("ttResult", false, "Kesalahan jaringan: " + err.message);
    showRCStatus("failed", currentUser || "User");
  } finally {
    $("ttBtn").disabled = false;
    $("ttBtn").innerHTML = prev;
  }
};

/* ---------- WEB TO PROMPT ---------- */
$("wtPaste").onclick = async () => {
  try {
    const t = await navigator.clipboard.readText();
    if (t) { $("wtLink").value = t.trim(); $("wtLink").focus(); }
  } catch { showRCStatus("failed", "clipboard"); }
};
$("wtBtn").onclick = async () => {
  const link = $("wtLink").value.trim();
  if (!link) return showRCStatus("failed", currentUser || "User");

  $("wtBtn").disabled = true;
  const prev = $("wtBtn").innerHTML;
  $("wtBtn").innerHTML = `<span class="spinner"></span> Generating...`;

  try {
    const res = await fetch("/api/webtoprompt", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ link, user: currentUser })
    });
    const data = await res.json();
    if (data && data.status) {
      const prompt = data.prompt || data.result?.prompt || data.data?.prompt || data.message || "";
      let html = "";
      if (prompt) {
        html = `<div style="margin-top:10px;">
          <div style="font-size:11.5px;color:var(--muted);margin-bottom:6px;">Prompt:</div>
          <pre style="max-height:340px;overflow:auto;">${escapeHtml(typeof prompt === "string" ? prompt : JSON.stringify(prompt, null, 2))}</pre>
          <button type="button" class="mini-btn" id="wtCopy" style="margin-top:8px;">
            <svg class="ico ico-sm" viewBox="0 0 24 24"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></svg>
            Copy Prompt
          </button>
        </div>`;
      }
      showResult("wtResult", true, "Berhasil generate prompt!", data, html);
      if (prompt && $("wtCopy")) {
        $("wtCopy").onclick = async () => {
          try {
            await navigator.clipboard.writeText(typeof prompt === "string" ? prompt : JSON.stringify(prompt, null, 2));
            $("wtCopy").textContent = "✓ Tersalin!";
            setTimeout(() => { if ($("wtCopy")) $("wtCopy").innerHTML = `<svg class="ico ico-sm" viewBox="0 0 24 24"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></svg> Copy Prompt`; }, 1500);
          } catch {}
        };
      }
      showRCStatus("success", currentUser || "User");
    } else {
      showResult("wtResult", false, (data && data.message) || "Gagal generate prompt.", data);
      showRCStatus("failed", currentUser || "User");
    }
  } catch (err) {
    showResult("wtResult", false, "Kesalahan jaringan: " + err.message);
    showRCStatus("failed", currentUser || "User");
  } finally {
    $("wtBtn").disabled = false;
    $("wtBtn").innerHTML = prev;
  }
};

/* ---------- QUOTA ---------- */
const quotaText = $("quotaText");
function updateQuotaUI(q) {
  if (!q || typeof q.remaining !== "number" || typeof q.limit !== "number") return;
  quotaText.innerHTML = `Kuota: <strong>${q.remaining}/${q.limit}</strong>`;
}
async function fetchQuota() {
  try {
    const res = await fetch(`/api/quota?user=${encodeURIComponent(currentUser || "")}`, { cache: "no-store" });
    const data = await res.json();
    if (data && data.status) {
      updateQuotaUI(data);
      const d = $("quotaDetail");
      if (d) d.innerHTML = `Sisa <b style="color:var(--text)">${data.remaining}/${data.limit}</b> react • Terpakai ${data.used} • Reset ${data.reset}`;
    }
  } catch {}
}
function refreshQuotaDetail() {
  $("quotaDetail").textContent = "Memuat...";
  fetchQuota();
}
$("refreshQuota").onclick = refreshQuotaDetail;

/* ---------- HISTORY ---------- */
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
  if (!list.length) {
    $("historyList").innerHTML = `<div class="empty-state">Belum ada riwayat pengiriman.</div>`;
    return;
  }
  $("historyList").innerHTML = "";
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
      $("link").value = item.link;
      picked = item.emojis.slice(0, MAX);
      syncButtons();
      showTool("react");
      window.scrollTo({ top: 0, behavior: "smooth" });
    };
    $("historyList").appendChild(row);
  });
}
$("clearHistoryBtn").onclick = () => {
  localStorage.removeItem(HISTORY_KEY);
  renderHistory();
};

/* ---------- MAILBOX ---------- */
async function loadMailbox() {
  const box = $("mailList");
  if (!currentUser) return;
  box.innerHTML = `<div class="empty-state">Memuat...</div>`;
  try {
    const res = await fetch(`/api/mailbox?user=${encodeURIComponent(currentUser)}`, { cache: "no-store" });
    const data = await res.json();
    const list = [];
    (data.messages || []).forEach(m => list.push({ ...m, from: "Admin", type: "personal" }));
    (data.broadcasts || []).forEach(m => list.push({ ...m, from: "Broadcast", type: "broadcast" }));
    if (!list.length) {
      box.innerHTML = `<div class="empty-state">Belum ada pesan.</div>`;
      return;
    }
    box.innerHTML = "";
    list.forEach(m => {
      const div = document.createElement("div");
      div.className = "mail-item";
      div.innerHTML = `
        <div class="mail-ico"><svg class="ico ico-sm" viewBox="0 0 24 24"><rect x="3" y="5" width="18" height="14" rx="2"/><path d="m3 7 9 6 9-6"/></svg></div>
        <div class="mail-body">
          <div class="mail-from">${escapeHtml(m.from)}</div>
          <div class="mail-text">${escapeHtml(m.text)}</div>
          <div class="mail-time">${escapeHtml(m.time || "")}</div>
        </div>
      `;
      box.appendChild(div);
    });
  } catch (e) {
    box.innerHTML = `<div class="empty-state">Gagal memuat: ${escapeHtml(e.message)}</div>`;
  }
}
$("refreshMail").onclick = loadMailbox;

async function checkMailboxBadge() {
  if (!currentUser) return;
  try {
    const res = await fetch(`/api/mailbox?user=${encodeURIComponent(currentUser)}`, { cache: "no-store" });
    const data = await res.json();
    const total = (data.messages || []).length + (data.broadcasts || []).length;
    const badge = $("mailBadge");
    if (total > 0) { badge.textContent = total; badge.style.display = "inline-block"; }
    else { badge.style.display = "none"; }
  } catch {}
}

/* ---------- ADMIN ---------- */
function adminHeaders() {
  return { "Content-Type": "application/json", "X-Admin-User": "renn", "X-Admin-Pass": "renn11" };
}
document.querySelectorAll(".admin-tab").forEach(t => {
  t.onclick = () => {
    document.querySelectorAll(".admin-tab").forEach(x => x.classList.toggle("active", x === t));
    document.querySelectorAll(".admin-section").forEach(s => s.classList.toggle("show", s.id === "atab-" + t.dataset.atab));
  };
});
async function adminRefreshStats() {
  try {
    const r = await fetch("/api/admin/stats", { headers: adminHeaders() });
    const d = await r.json();
    if (d.status) {
      $("asTotalUsers").textContent = d.stats.totalUsers;
      $("asTotalReact").textContent = d.stats.totalReact;
      $("asTotalTiktok").textContent = d.stats.totalTiktok;
      $("asTotalWebto").textContent = d.stats.totalWebto;
      $("asBanned").textContent = d.stats.banned;
      $("asBcast").textContent = d.stats.broadcasts;
      $("asServerTime").textContent = "Server time: " + d.stats.serverTime + " • Daily limit: " + d.stats.dailyLimit;
    }
  } catch {}
}
$("asRefresh").onclick = adminRefreshStats;

async function adminRefreshUsers() {
  const box = $("usersList");
  box.innerHTML = `<div class="empty-state">Memuat...</div>`;
  try {
    const r = await fetch("/api/admin/users", { headers: adminHeaders() });
    const d = await r.json();
    if (!d.users || !d.users.length) { box.innerHTML = `<div class="empty-state">Belum ada user.</div>`; return; }
    box.innerHTML = "";
    d.users.forEach(u => {
      const div = document.createElement("div");
      div.className = "admin-user-row";
      div.innerHTML = `
        <div>
          <div class="uname">${escapeHtml(u.username)} ${u.banned ? '🚫' : ''}</div>
          <div class="umeta">Limit: ${u.limit} • Mail: ${u.messages} • Join: ${new Date(u.joined).toLocaleDateString("id-ID")}</div>
        </div>
        <div class="admin-user-actions">
          ${u.banned
            ? `<button class="admin-mini unban" data-act="unban" data-u="${escapeHtml(u.username)}">Unban</button>`
            : `<button class="admin-mini ban" data-act="ban" data-u="${escapeHtml(u.username)}">Ban</button>`}
          <button class="admin-mini limit" data-act="limit" data-u="${escapeHtml(u.username)}">Limit</button>
        </div>
      `;
      box.appendChild(div);
    });
    box.querySelectorAll("button").forEach(btn => {
      btn.onclick = async () => {
        const act = btn.dataset.act, username = btn.dataset.u;
        if (act === "limit") {
          const n = prompt(`Set limit harian untuk ${username} (0-999):`, "2");
          if (n === null) return;
          const r = await fetch("/api/admin/limit", {
            method: "POST", headers: adminHeaders(),
            body: JSON.stringify({ username, limit: Number(n) })
          });
          const d = await r.json();
          if (d.status) { alert(d.message); adminRefreshUsers(); adminRefreshStats(); }
          else alert(d.message || "Gagal set limit");
        } else if (act === "ban" || act === "unban") {
          const r = await fetch("/api/admin/ban", {
            method: "POST", headers: adminHeaders(),
            body: JSON.stringify({ username, action: act })
          });
          const d = await r.json();
          if (d.status) { adminRefreshUsers(); adminRefreshStats(); }
          else alert(d.message || "Gagal");
        }
      };
    });
  } catch (e) {
    box.innerHTML = `<div class="empty-state">Gagal memuat: ${escapeHtml(e.message)}</div>`;
  }
}
$("usersRefresh").onclick = adminRefreshUsers;

$("bcastSend").onclick = async () => {
  const msg = $("bcastMsg").value.trim();
  const res = $("bcastResult");
  if (!msg) { res.innerHTML = `<div class="result bad" style="display:block;">Pesan broadcast wajib diisi.</div>`; return; }
  try {
    const r = await fetch("/api/admin/broadcast", {
      method: "POST", headers: adminHeaders(),
      body: JSON.stringify({ message: msg })
    });
    const d = await r.json();
    if (d.status) {
      res.innerHTML = `<div class="result ok" style="display:block;">${escapeHtml(d.message)}</div>`;
      $("bcastMsg").value = "";
      adminRefreshStats();
    } else {
      res.innerHTML = `<div class="result bad" style="display:block;">${escapeHtml(d.message || "Gagal")}</div>`;
    }
  } catch (e) {
    res.innerHTML = `<div class="result bad" style="display:block;">Error: ${escapeHtml(e.message)}</div>`;
  }
};

$("mailSend").onclick = async () => {
  const username = $("mailUser").value.trim();
  const message = $("mailMsg").value.trim();
  const res = $("mailResult");
  if (!username || !message) { res.innerHTML = `<div class="result bad" style="display:block;">Username &amp; pesan wajib diisi.</div>`; return; }
  try {
    const r = await fetch("/api/admin/mail", {
      method: "POST", headers: adminHeaders(),
      body: JSON.stringify({ username, message })
    });
    const d = await r.json();
    if (d.status) {
      res.innerHTML = `<div class="result ok" style="display:block;">${escapeHtml(d.message)}</div>`;
      $("mailMsg").value = "";
      adminRefreshStats();
    } else {
      res.innerHTML = `<div class="result bad" style="display:block;">${escapeHtml(d.message || "Gagal")}</div>`;
    }
  } catch (e) {
    res.innerHTML = `<div class="result bad" style="display:block;">Error: ${escapeHtml(e.message)}</div>`;
  }
};

/* ---------- FAQ ---------- */
document.querySelectorAll(".faq-q").forEach(q => q.onclick = () => q.parentElement.classList.toggle("open"));

/* ---------- INIT ---------- */
syncButtons();
renderHistory();
animateCounters();

(function initAuth() {
  if (localStorage.getItem(ADMIN_KEY) === "1") { enterAdmin(); return; }
  const saved = localStorage.getItem(AUTH_KEY);
  if (saved) {
    const users = loadUsers();
    if (users[saved]) { currentUser = saved; enterDashboard(); return; }
  }
  showLanding();
})();
</script>
</body>
</html>
EOF

# ============================================================
#  NGINX + SSL
# ============================================================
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
        proxy_read_timeout 60s;
    }
}
EOF

ln -sf "/etc/nginx/sites-available/$DOMAIN" "/etc/nginx/sites-enabled/$DOMAIN"
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl reload nginx

log "Pasang SSL Let's Encrypt..."
certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos -m "$EMAIL" --redirect || warn "SSL gagal, lanjut tanpa HTTPS."
systemctl reload nginx

ok "=========================================="
ok " RENCLOUDS TOOLS v4.0 BERHASIL!"
ok " URL       : https://$DOMAIN"
ok " Admin     : login renn / renn11"
ok " API react : /api/react"
ok " API tiktok: /api/tiktok"
ok " API webto : /api/webtoprompt"
ok " Backend   : port $PORT"
ok " Reset     : 00:00 WIB"
ok "=========================================="
