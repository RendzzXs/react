#!/usr/bin/env bash
# ============================================================
#  RENCLOUDS TOOLS v2 — LANDING + AUTH + MULTI TOOLS
#  Node.js + SQLite + Nginx + Let's Encrypt
# ============================================================
set -euo pipefail

RED='\033[1;31m'; GRN='\033[1;32m'; YEL='\033[1;33m'
CYN='\033[1;36m'; NC='\033[0m'
log(){ echo -e "${CYN}[*]${NC} $1"; }
ok(){  echo -e "${GRN}[✓]${NC} $1"; }
err(){ echo -e "${RED}[✗]${NC} $1"; }

[[ $EUID -ne 0 ]] && { err "Jalankan sebagai root: sudo bash $0"; exit 1; }

read -rp "Domain (contoh: tools.domainmu.com): " DOMAIN
read -rp "Email Let's Encrypt: " EMAIL
read -rp "API Key RCH (kosongkan jika free): " APIKEY
APIKEY="${APIKEY:-}"

[[ -z "$DOMAIN" || -z "$EMAIL" ]] && { err "Domain & email wajib!"; exit 1; }

WEBROOT="/var/www/$DOMAIN"
APIDIR="/opt/rch-api"
PORT=8080
DAILY_LIMIT=2

# ---------- DEPENDENSI ----------
log "Install dependensi..."
apt-get update -y
apt-get install -y nginx certbot python3-certbot-nginx curl jq \
  nodejs npm build-essential python3

mkdir -p "$APIDIR/data" "$WEBROOT"

# ---------- NPM INIT BACKEND ----------
cd "$APIDIR"
cat > package.json <<'EOF'
{
  "name": "renclouds-tools",
  "version": "2.0.0",
  "main": "server.js",
  "dependencies": {
    "bcryptjs": "^2.4.3",
    "better-sqlite3": "^11.3.0"
  }
}
EOF

log "Install npm (bcryptjs + better-sqlite3)..."
npm install --no-audit --no-fund

# ============================================================
#  BACKEND (Node.js) — Auth + Quota + RCH Proxy
# ============================================================
cat > "$APIDIR/server.js" <<'EOF'
const http = require('http');
const { URL } = require('url');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const Database = require('better-sqlite3');
const bcrypt = require('bcryptjs');

const API_BASE = "https://api-cloud.my.id/tools/rchv2";
const APIKEY = process.env.APIKEY || "";
const DAILY_LIMIT = Number(process.env.DAILY_LIMIT || 2);
const DB_PATH = path.join(__dirname, 'data', 'app.db');

fs.mkdirSync(path.dirname(DB_PATH), { recursive: true });
const db = new Database(DB_PATH);
db.pragma('journal_mode = WAL');

db.exec(`
  CREATE TABLE IF NOT EXISTS users (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    username TEXT UNIQUE NOT NULL,
    email TEXT UNIQUE NOT NULL,
    password TEXT NOT NULL,
    created_at INTEGER NOT NULL
  );
  CREATE TABLE IF NOT EXISTS sessions (
    token TEXT PRIMARY KEY,
    user_id INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    FOREIGN KEY(user_id) REFERENCES users(id)
  );
  CREATE TABLE IF NOT EXISTS react_log (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    user_id INTEGER NOT NULL,
    link TEXT NOT NULL,
    emojis TEXT NOT NULL,
    ok INTEGER NOT NULL,
    created_at INTEGER NOT NULL
  );
`);

// ---------- Helper ----------
const daily = new Map();
const WITA_OFFSET = 8 * 3600 * 1000;
function todayKey() {
  const d = new Date(Date.now() + WITA_OFFSET);
  return `${d.getUTCFullYear()}-${String(d.getUTCMonth()+1).padStart(2,'0')}-${String(d.getUTCDate()).padStart(2,'0')}`;
}
function getClientIp(req) {
  const xff = req.headers['x-forwarded-for'];
  if (typeof xff === 'string' && xff.trim()) return xff.split(',')[0].trim();
  return (req.socket?.remoteAddress) || 'unknown';
}
function getCount(ip){ return daily.get(`${ip}|${todayKey()}`) || 0; }
function incCount(ip){ const k=`${ip}|${todayKey()}`; daily.set(k,(daily.get(k)||0)+1); }

function isValidChannelLink(link) {
  try {
    const p = new URL(link);
    return p.protocol === 'https:' && /(^|\.)whatsapp\.com$/i.test(p.hostname)
      && p.pathname.includes('/channel/');
  } catch { return false; }
}

function json(res, code, obj) {
  res.writeHead(code, { 'Content-Type': 'application/json; charset=utf-8' });
  res.end(JSON.stringify(obj));
}
function readBody(req) {
  return new Promise((resolve, reject) => {
    let body = '';
    req.on('data', c => { body += c; if (body.length > 65536) req.destroy(); });
    req.on('end', () => resolve(body));
    req.on('error', reject);
  });
}
function parseCookies(req) {
  const c = req.headers.cookie || '';
  const out = {};
  c.split(';').forEach(p => {
    const i = p.indexOf('=');
    if (i > -1) out[p.slice(0,i).trim()] = decodeURIComponent(p.slice(i+1).trim());
  });
  return out;
}
function getUserBySession(req) {
  const token = parseCookies(req).rc_sid;
  if (!token) return null;
  const s = db.prepare('SELECT * FROM sessions WHERE token = ?').get(token);
  if (!s || s.expires_at < Date.now()) return null;
  return db.prepare('SELECT id, username, email FROM users WHERE id = ?').get(s.user_id);
}
function makeSession(res, userId) {
  const token = crypto.randomBytes(32).toString('hex');
  const exp = Date.now() + 7*24*3600*1000;
  db.prepare('INSERT INTO sessions (token, user_id, expires_at) VALUES (?,?,?)')
    .run(token, userId, exp);
  res.setHeader('Set-Cookie',
    `rc_sid=${token}; HttpOnly; SameSite=Lax; Path=/; Max-Age=${7*24*3600}; Secure`);
  return token;
}
function clearSession(req, res) {
  const token = parseCookies(req).rc_sid;
  if (token) db.prepare('DELETE FROM sessions WHERE token = ?').run(token);
  res.setHeader('Set-Cookie', 'rc_sid=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0');
}

// ---------- Server ----------
const server = http.createServer(async (req, res) => {
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Methods', 'GET,POST,OPTIONS');
  res.setHeader('Access-Control-Allow-Headers', 'Content-Type');
  if (req.method === 'OPTIONS') { res.writeHead(204); return res.end(); }

  const u = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  const p = u.pathname;
  const ip = getClientIp(req);

  // ---------- AUTH ----------
  if (p === '/api/auth/register' && req.method === 'POST') {
    try {
      const b = JSON.parse(await readBody(req) || '{}');
      const username = String(b.username || '').trim();
      const email = String(b.email || '').trim().toLowerCase();
      const password = String(b.password || '');

      if (username.length < 3) return json(res, 400, { status:false, message:'Username minimal 3 karakter.' });
      if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) return json(res,400,{status:false,message:'Email tidak valid.'});
      if (password.length < 6) return json(res,400,{status:false,message:'Password minimal 6 karakter.'});

      const dup = db.prepare('SELECT 1 FROM users WHERE username=? OR email=?').get(username,email);
      if (dup) return json(res, 409, { status:false, message:'Username/email sudah terdaftar.' });

      const hash = bcrypt.hashSync(password, 10);
      const info = db.prepare('INSERT INTO users (username,email,password,created_at) VALUES (?,?,?,?)')
        .run(username, email, hash, Date.now());
      makeSession(res, info.lastInsertRowid);
      return json(res, 201, { status:true, message:'Registrasi berhasil!', user:{ id:info.lastInsertRowid, username, email }});
    } catch(e) { return json(res,500,{status:false,message:'Error: '+e.message}); }
  }

  if (p === '/api/auth/login' && req.method === 'POST') {
    try {
      const b = JSON.parse(await readBody(req) || '{}');
      const id = String(b.username || b.email || '').trim();
      const pw = String(b.password || '');
      const user = db.prepare('SELECT * FROM users WHERE username=? OR email=?').get(id, id.toLowerCase());
      if (!user || !bcrypt.compareSync(pw, user.password))
        return json(res, 401, { status:false, message:'Username/email atau password salah.' });
      makeSession(res, user.id);
      return json(res, 200, { status:true, message:'Login berhasil!', user:{ id:user.id, username:user.username, email:user.email }});
    } catch(e) { return json(res,500,{status:false,message:'Error: '+e.message}); }
  }

  if (p === '/api/auth/logout' && req.method === 'POST') {
    clearSession(req, res);
    return json(res, 200, { status:true, message:'Logout berhasil.' });
  }

  if (p === '/api/auth/me' && req.method === 'GET') {
    const user = getUserBySession(req);
    return json(res, 200, { status:true, user });
  }

  // ---------- QUOTA ----------
  if (p === '/api/quota' && req.method === 'GET') {
    const used = getCount(ip);
    return json(res, 200, {
      status:true, limit:DAILY_LIMIT, used,
      remaining: Math.max(0, DAILY_LIMIT - used),
      reset: '00:00 WITA'
    });
  }

  // ---------- RCH REACT ----------
  if (p === '/api/react' && req.method === 'POST') {
    try {
      const user = getUserBySession(req);
      if (!user) return json(res, 401, { status:false, message:'Silakan login terlebih dahulu.' });

      const b = JSON.parse(await readBody(req) || '{}');
      const link = typeof b.link === 'string' ? b.link.trim() : '';
      let emojis = Array.isArray(b.emojis) ? b.emojis : [];
      emojis = [...new Set(emojis.filter(e => typeof e === 'string' && e.trim()).map(e => e.trim()))].slice(0,5);

      if (!link || !isValidChannelLink(link))
        return json(res,400,{status:false,message:'Link channel WhatsApp tidak valid (https://whatsapp.com/channel/...)'});
      if (!emojis.length)
        return json(res,400,{status:false,message:'Pilih minimal 1 emoji (maks 5).'});

      const usedBefore = getCount(ip);
      if (usedBefore >= DAILY_LIMIT)
        return json(res,429,{status:false,message:`Limit ${DAILY_LIMIT} react/hari habis. Reset 00:00 WITA.`,remaining:0,reset:'00:00 WITA'});

      const emojiParam = encodeURIComponent(emojis.join(','));
      const apiUrl = `${API_BASE}?link=${encodeURIComponent(link)}&emoji=${emojiParam}${APIKEY?'&apikey='+encodeURIComponent(APIKEY):''}`;

      let apiRes, apiText;
      try {
        apiRes = await fetch(apiUrl, {
          method: 'GET',
          headers: { 'Content-Type': 'application/json', 'Accept': 'application/json' },
          signal: AbortSignal.timeout(15000)
        });
        apiText = await apiRes.text();
      } catch(e) {
        return json(res, 502, { status:false, message:'API provider tidak dapat dihubungi: '+e.message });
      }

      let data;
      try { data = JSON.parse(apiText); }
      catch { data = { status:false, message:'Respons API bukan JSON valid', _raw: apiText.slice(0,300) }; }

      const sukses = apiRes.ok && data && data.status === true;
      if (sukses) incCount(ip);

      db.prepare('INSERT INTO react_log (user_id,link,emojis,ok,created_at) VALUES (?,?,?,?,?)')
        .run(user.id, link, emojis.join(','), sukses?1:0, Date.now());

      const usedAfter = getCount(ip);
      return json(res, 200, {
        ...data,
        quota: { limit:DAILY_LIMIT, used:usedAfter, remaining:Math.max(0,DAILY_LIMIT-usedAfter), reset:'00:00 WITA' }
      });
    } catch(e) { return json(res,500,{status:false,message:'Server error: '+e.message}); }
  }

  // ---------- HISTORY ----------
  if (p === '/api/history' && req.method === 'GET') {
    const user = getUserBySession(req);
    if (!user) return json(res,401,{status:false,message:'Login dulu.'});
    const rows = db.prepare('SELECT id,link,emojis,ok,created_at FROM react_log WHERE user_id=? ORDER BY id DESC LIMIT 20').all(user.id);
    return json(res, 200, { status:true, items: rows });
  }

  // ---------- HEALTH ----------
  if (p === '/api/health') return json(res,200,{status:true,service:'renclouds-tools-v2'});

  return json(res, 404, { status:false, message:'Not found' });
});

const listenPort = Number(process.env.PORT || 8080);
server.listen(listenPort, '127.0.0.1', () => {
  console.log("Renclouds Tools v2 running on 127.0.0.1:" + listenPort);
});
EOF

# ---------- SYSTEMD ----------
cat > /etc/systemd/system/rch-api.service <<EOF
[Unit]
Description=Renclouds Tools v2 API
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
#  FRONTEND — index.html (Landing + Auth + Dashboard + Tools)
# ============================================================
cat > "$WEBROOT/index.html" <<'HTML'
<!DOCTYPE html>
<html lang="id">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover">
<meta name="theme-color" content="#0d101b">
<title>Renclouds Tools • Channel React & Tools</title>
<style>
:root{
  --bg:#0d101b; --surface:#151a2c; --surface-2:#1c233b;
  --border:rgba(255,255,255,.11); --text:#f3f5fc; --muted:#98a2b8;
  --primary:#7c5cff; --primary-2:#ff4fa3; --ok:#22c55e; --bad:#ef4444;
  --radius:18px;
}
*{margin:0;padding:0;box-sizing:border-box;-webkit-tap-highlight-color:transparent}
html,body{min-height:100dvh;background:var(--bg);color:var(--text);
  font-family:system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;line-height:1.5}
body{
  padding:14px;
  background-image:
    radial-gradient(circle at 50% -10%,rgba(124,92,255,.22),transparent 55%),
    radial-gradient(circle at 100% 100%,rgba(255,79,163,.12),transparent 50%);
}
.hide{display:none!important}
.app{width:100%;max-width:480px;margin:0 auto;display:flex;flex-direction:column;gap:14px;padding-bottom:env(safe-area-inset-bottom,12px)}

@keyframes iconFloat{0%,100%{transform:translateY(0) rotate(0)}50%{transform:translateY(-3px) rotate(-3deg)}}
@keyframes iconPop{0%{transform:scale(.86)}60%{transform:scale(1.15)}100%{transform:scale(1)}}
@keyframes iconPulse{0%,100%{transform:scale(1);opacity:1}50%{transform:scale(1.09);opacity:.85}}
@keyframes spin{to{transform:rotate(360deg)}}
@keyframes slideUp{from{opacity:0;transform:translateY(14px)}to{opacity:1;transform:translateY(0)}}
@keyframes fadeIn{from{opacity:0}to{opacity:1}}

.anim-float{display:inline-flex;animation:iconFloat 2.8s ease-in-out infinite;will-change:transform}
.anim-pulse{display:inline-flex;animation:iconPulse 2.2s ease-in-out infinite;will-change:transform}
.ico{width:18px;height:18px;flex:none;stroke:currentColor;fill:none;stroke-width:2;stroke-linecap:round;stroke-linejoin:round}
.ico-sm{width:15px;height:15px}
.ico-md{width:22px;height:22px}

.card{background:var(--surface);border:1px solid var(--border);border-radius:var(--radius);padding:18px}
.card-2{background:var(--surface-2);border:1px solid var(--border);border-radius:14px;padding:14px}

.brand{display:flex;align-items:center;gap:12px}
.logo-box{width:46px;height:46px;border-radius:14px;display:grid;place-items:center;
  background:linear-gradient(135deg,var(--primary),var(--primary-2));color:#fff;flex:none}
.brand-title{font-size:17px;font-weight:700;letter-spacing:-.01em}
.brand-sub{font-size:12px;color:var(--muted)}

/* LANDING */
.hero{padding:26px 18px;text-align:center;background:linear-gradient(160deg,rgba(124,92,255,.22),rgba(255,79,163,.08));
  border:1px solid var(--border);border-radius:22px;position:relative;overflow:hidden}
.hero h1{font-size:24px;line-height:1.25;letter-spacing:-.02em;margin-bottom:10px}
.hero h1 span{background:linear-gradient(135deg,#a895ff,#ff7fc0);-webkit-background-clip:text;background-clip:text;color:transparent}
.hero p{color:var(--muted);font-size:14px;margin-bottom:18px}
.cta-row{display:flex;gap:10px;justify-content:center;flex-wrap:wrap}
.btn-primary,.btn-outline{min-height:46px;padding:0 20px;border-radius:14px;font-size:14px;font-weight:700;
  display:inline-flex;align-items:center;gap:8px;cursor:pointer;border:none;transition:transform .15s ease,opacity .15s ease}
.btn-primary{background:linear-gradient(135deg,var(--primary),var(--primary-2));color:#fff}
.btn-outline{background:transparent;color:var(--text);border:1px solid var(--border)}
.btn-primary:active,.btn-outline:active{transform:scale(.97)}
.btn-block{width:100%;justify-content:center}

.stats{display:grid;grid-template-columns:repeat(3,1fr);gap:10px;margin-top:6px}
.stat{background:var(--surface-2);border:1px solid var(--border);border-radius:14px;padding:12px 8px;text-align:center}
.stat b{display:block;font-size:18px;color:#a895ff}
.stat span{font-size:11px;color:var(--muted)}

.section-title{display:flex;align-items:center;gap:8px;font-size:15px;font-weight:700;margin-bottom:12px}
.section-title .dot{width:8px;height:8px;border-radius:50%;background:linear-gradient(135deg,var(--primary),var(--primary-2))}

.feature-grid{display:grid;grid-template-columns:1fr 1fr;gap:10px}
.feature{background:var(--surface-2);border:1px solid var(--border);border-radius:14px;padding:14px;transition:border-color .2s ease,transform .2s ease}
.feature:hover{border-color:var(--primary);transform:translateY(-2px)}
.feature .ico-md{color:#a895ff;margin-bottom:8px}
.feature h4{font-size:13px;font-weight:700;margin-bottom:4px}
.feature p{font-size:11.5px;color:var(--muted);line-height:1.45}

.faq-item{border:1px solid var(--border);border-radius:12px;margin-bottom:8px;overflow:hidden;background:var(--surface-2)}
.faq-q{width:100%;text-align:left;padding:13px 14px;background:none;border:none;color:var(--text);
  font-size:13px;font-weight:600;display:flex;justify-content:space-between;align-items:center;gap:10px;cursor:pointer}
.faq-q .ico{transition:transform .22s ease;color:var(--muted)}
.faq-item.open .faq-q .ico{transform:rotate(180deg);color:var(--primary)}
.faq-a{max-height:0;overflow:hidden;transition:max-height .3s ease;padding:0 14px}
.faq-item.open .faq-a{max-height:320px;padding:0 14px 13px}
.faq-a p{font-size:12.5px;color:var(--muted);line-height:1.6}

.badge-safe{display:inline-flex;align-items:center;gap:6px;padding:5px 10px;border-radius:999px;
  font-size:11px;font-weight:700;background:rgba(34,197,94,.15);color:#7ee2a5;border:1px solid rgba(34,197,94,.35)}
.badge-safe.warn{background:rgba(255,79,163,.14);color:#ff9ecb;border-color:rgba(255,79,163,.35)}

/* AUTH */
.tabs{display:flex;gap:6px;margin-bottom:16px;background:var(--surface-2);padding:5px;border-radius:13px}
.tab{flex:1;min-height:38px;border:none;border-radius:9px;background:transparent;color:var(--muted);
  font-size:13px;font-weight:600;cursor:pointer;transition:background .15s ease,color .15s ease}
.tab.active{background:var(--surface);color:var(--text)}
.input{width:100%;min-height:46px;padding:11px 14px;border-radius:13px;border:1px solid var(--border);
  background:var(--surface-2);color:var(--text);font-size:14px;outline:none;transition:border-color .18s ease;margin-bottom:10px}
.input:focus{border-color:var(--primary)}
.input::placeholder{color:var(--muted)}
.form-msg{font-size:12.5px;padding:9px 12px;border-radius:10px;margin-bottom:10px;display:none}
.form-msg.show{display:block;animation:fadeIn .2s ease}
.form-msg.bad{background:rgba(239,68,68,.12);color:#ff9b9b;border:1px solid rgba(239,68,68,.35)}
.form-msg.ok{background:rgba(34,197,94,.12);color:#8de6ab;border:1px solid rgba(34,197,94,.35)}

/* DASHBOARD */
.top{display:flex;align-items:center;justify-content:space-between;gap:12px}
.quota-pill{display:inline-flex;align-items:center;gap:6px;padding:7px 11px;border-radius:999px;
  background:var(--surface-2);border:1px solid var(--border);font-size:12px;font-weight:600;white-space:nowrap}
.quota-pill strong{color:#a895ff}

.tools-grid{display:grid;grid-template-columns:1fr 1fr;gap:10px}
.tool-btn{background:var(--surface-2);border:1px solid var(--border);border-radius:14px;padding:14px;
  text-align:left;color:var(--text);cursor:pointer;transition:border-color .18s ease,transform .18s ease;display:flex;gap:10px;align-items:flex-start}
.tool-btn:hover{border-color:var(--primary);transform:translateY(-2px)}
.tool-btn.active{border-color:var(--primary);background:rgba(124,92,255,.13)}
.tool-btn .ico-md{color:#a895ff;flex:none}
.tool-btn h4{font-size:12.5px;font-weight:700;margin-bottom:2px}
.tool-btn p{font-size:11px;color:var(--muted);line-height:1.35}

.field-label{display:flex;align-items:center;justify-content:space-between;gap:8px;font-size:13px;font-weight:600;margin:14px 0 7px}
.field-label span.left{display:inline-flex;align-items:center;gap:6px}
.mini-btn{display:inline-flex;align-items:center;gap:5px;min-height:32px;padding:4px 10px;border-radius:9px;
  border:1px solid var(--border);background:var(--surface-2);color:var(--text);font-size:12px;font-weight:500;cursor:pointer;transition:transform .15s ease}
.mini-btn:active{transform:scale(.96)}

.presets{display:flex;flex-wrap:wrap;gap:6px;margin-top:8px}
.preset-chip{min-height:32px;padding:4px 10px;border-radius:999px;border:1px solid var(--border);
  background:transparent;color:var(--muted);font-size:12px;cursor:pointer;transition:background .15s ease,color .15s ease,transform .15s ease}
.preset-chip:hover{color:var(--text);background:var(--surface-2)}
.preset-chip:active{transform:scale(.96)}

.emoji-grid{display:grid;grid-template-columns:repeat(6,1fr);gap:7px;margin-top:6px}
.emoji-btn{min-height:44px;border-radius:12px;border:1px solid var(--border);background:var(--surface-2);
  font-size:19px;display:grid;place-items:center;cursor:pointer;transition:transform .16s ease,border-color .16s ease,background .16s ease;will-change:transform}
.emoji-btn:active{transform:scale(.92)}
.emoji-btn.active{background:rgba(124,92,255,.24);border-color:var(--primary);animation:iconPop .24s ease}

.selected-bar{margin-top:10px;min-height:36px;padding:6px 10px;border-radius:12px;background:var(--surface-2);
  border:1px dashed var(--border);display:flex;align-items:center;justify-content:space-between;gap:8px;font-size:12px}
.selected-list{display:flex;flex-wrap:wrap;align-items:center;gap:5px}
.tag{display:inline-flex;align-items:center;gap:4px;padding:2px 8px;border-radius:8px;
  background:rgba(124,92,255,.25);font-size:15px;animation:iconPop .2s ease}
.clear-link{background:none;border:none;color:var(--muted);font-size:12px;cursor:pointer;padding:4px}
.clear-link:hover{color:var(--text)}

.submit-btn{width:100%;min-height:48px;margin-top:16px;border:none;border-radius:14px;
  background:linear-gradient(135deg,var(--primary),var(--primary-2));color:#fff;font-size:15px;font-weight:700;
  display:flex;align-items:center;justify-content:center;gap:8px;cursor:pointer;transition:transform .16s ease,opacity .16s ease}
.submit-btn:active:not(:disabled){transform:scale(.98)}
.submit-btn:disabled{opacity:.55;cursor:not-allowed}
.spinner{width:17px;height:17px;border:2.5px solid rgba(255,255,255,.35);border-top-color:#fff;border-radius:50%;animation:spin .75s linear infinite}

.result{display:none;margin-top:14px;padding:13px;border-radius:14px;border:1px solid var(--border);background:var(--surface-2);font-size:13px}
.result.ok{display:block;border-color:rgba(34,197,94,.45);background:rgba(34,197,94,.1)}
.result.bad{display:block;border-color:rgba(239,68,68,.45);background:rgba(239,68,68,.1)}
.result-head{display:flex;align-items:center;gap:7px;font-weight:700;margin-bottom:4px}
.result pre{margin-top:8px;padding:9px;border-radius:10px;background:rgba(0,0,0,.28);font-size:11px;
  white-space:pre-wrap;word-break:break-word;color:var(--muted)}

.sec-head{display:flex;align-items:center;justify-content:space-between;margin-bottom:10px}
.sec-title{display:inline-flex;align-items:center;gap:7px;font-size:13px;font-weight:700}
.history-list{display:flex;flex-direction:column;gap:8px}
.history-item{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:10px 12px;
  border-radius:12px;background:var(--surface-2);border:1px solid var(--border);font-size:12px;cursor:pointer;transition:border-color .15s ease}
.history-item:hover{border-color:var(--primary)}
.history-meta{min-width:0;flex:1}
.history-url{white-space:nowrap;overflow:hidden;text-overflow:ellipsis;color:var(--text);font-weight:500}
.history-sub{color:var(--muted);font-size:11px;margin-top:2px}
.empty-state{font-size:12px;color:var(--muted);text-align:center;padding:10px 0}
.foot{text-align:center;font-size:11px;color:var(--muted)}

/* ============ MODAL RENDZZ (SUCCESS/FAILED) ============ */
.rc-modal{position:fixed;inset:0;z-index:999999;display:none;align-items:center;justify-content:center;
  padding:20px;background:rgba(0,0,0,.68);backdrop-filter:blur(5px)}
.rc-modal.show{display:flex;animation:rcFade .2s ease}
.rc-box{width:100%;max-width:420px;background:#fff;border-radius:12px;padding:56px 26px 28px;
  text-align:center;color:#555;animation:rcPop .3s ease;box-shadow:0 24px 60px rgba(0,0,0,.45)}
.rc-icon{width:130px;height:130px;margin:0 auto 36px}
.rc-icon circle{fill:none;stroke-width:5}
.rc-icon path{fill:none;stroke-width:6;stroke-linecap:round;stroke-linejoin:round}
.rc-success circle{stroke:#eaf6e3}
.rc-success path{stroke:#9bdb7c}
.rc-failed circle{stroke:#fde5e5}
.rc-failed path{stroke:#ed7777}
.rc-title{font-size:clamp(26px,7vw,38px);font-weight:750;margin-bottom:22px;letter-spacing:-.01em}
.rc-message{color:#888;font-size:17px;line-height:1.65;margin-bottom:30px}
.rc-ok{width:170px;min-height:76px;border:0;border-radius:11px;background:#89d0ed;color:#fff;
  font-size:26px;font-weight:700;cursor:pointer;transition:.2s}
.rc-ok:active{transform:scale(.95)}
@keyframes rcFade{from{opacity:0}to{opacity:1}}
@keyframes rcPop{from{opacity:0;transform:scale(.88)}to{opacity:1;transform:scale(1)}}

@media(max-width:380px){
  .feature-grid,.tools-grid{grid-template-columns:1fr}
  .emoji-grid{grid-template-columns:repeat(5,1fr)}
}
@media(prefers-reduced-motion:reduce){
  .anim-float,.anim-pulse,.emoji-btn.active,.tag,.spinner,.rc-modal.show,.rc-box{animation:none}
}
</style>
</head>
<body>

<!-- ============ MODAL RENDZZ ============ -->
<div class="rc-modal" id="rcModal">
  <div class="rc-box" role="alertdialog" aria-modal="true" aria-labelledby="rcTitle">
    <svg id="rcIcon" class="rc-icon rc-success" viewBox="0 0 100 100">
      <circle cx="50" cy="50" r="43"/>
      <path id="rcPath" d="M26 51 L42 67 L75 33"/>
    </svg>
    <div class="rc-title" id="rcTitle">Berhasil!</div>
    <div class="rc-message" id="rcMessage">Berhasil</div>
    <button class="rc-ok" onclick="closeRCModal()">OK</button>
  </div>
</div>

<main class="app">

  <!-- ================= LANDING PAGE ================= -->
  <div id="landingView">
    <div class="hero">
      <div class="logo-box anim-float" style="margin:0 auto 14px" aria-hidden="true">
        <svg class="ico ico-md" viewBox="0 0 24 24">
          <path d="M12 2c2.8 3.2 6 6.2 6 10.5a6 6 0 1 1-12 0c0-2.4 1.3-4.5 3-6.5-.2 1.8.8 3.2 2.2 3.2 1.2 0 1.8-1.4.8-7.2z"/>
        </svg>
      </div>
      <h1>Tools Premium <span>Channel React</span><br>untuk WhatsApp</h1>
      <p>Kirim reaction massal ke channel WhatsApp dengan cepat, aman, dan gratis — cukup login lalu tempel link channel.</p>
      <div class="cta-row">
        <button class="btn-primary" onclick="showAuth('register')">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2"/><circle cx="9" cy="7" r="4"/><path d="M19 8v6M22 11h-6"/></svg>
          Daftar Gratis
        </button>
        <button class="btn-outline" onclick="showAuth('login')">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M15 3h4a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2h-4"/><path d="M10 17l5-5-5-5"/><path d="M15 12H3"/></svg>
          Masuk
        </button>
      </div>
      <div class="stats" style="margin-top:20px">
        <div class="stat"><b>12+</b><span>Fitur Tools</span></div>
        <div class="stat"><b>99%</b><span>Success Rate</span></div>
        <div class="stat"><b>24/7</b><span>Server Aktif</span></div>
      </div>
    </div>

    <!-- KENAPA PILIH KAMI -->
    <div class="card" style="margin-top:14px">
      <div class="section-title"><span class="dot"></span> Kenapa Pilih Kami?</div>
      <div class="feature-grid">
        <div class="feature">
          <svg class="ico ico-md" viewBox="0 0 24 24"><path d="M13 2 3 14h9l-1 8 10-12h-9l1-8z"/></svg>
          <h4>Super Cepat</h4>
          <p>Proses reaction langsung ke API dalam hitungan detik, tanpa antre lama.</p>
        </div>
        <div class="feature">
          <svg class="ico ico-md" viewBox="0 0 24 24"><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/></svg>
          <h4>Aman &amp; Privasi</h4>
          <p>Password di-hash bcrypt, sesi HttpOnly, data tidak dibagikan ke pihak ketiga.</p>
        </div>
        <div class="feature">
          <svg class="ico ico-md" viewBox="0 0 24 24"><rect x="2" y="3" width="20" height="14" rx="2"/><path d="M8 21h8M12 17v4"/></svg>
          <h4>Mobile Friendly</h4>
          <p>UI ringan cocok di HP kentang, animasi hanya pakai transform &amp; opacity.</p>
        </div>
        <div class="feature">
          <svg class="ico ico-md" viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/></svg>
          <h4>Limit Adil</h4>
          <p>2 reaction per hari per IP, reset pukul 00:00 WITA. Tanpa biaya tersembunyi.</p>
        </div>
      </div>
    </div>

    <!-- APAKAH TOOLS RENDZZ AMAN? -->
    <div class="card" style="margin-top:14px">
      <div class="section-title"><span class="dot"></span> Apakah Tools Rendzz Aman?</div>
      <div style="display:flex;flex-wrap:wrap;gap:8px;margin-bottom:12px">
        <span class="badge-safe">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg>
          Tanpa Simpan Password Asli
        </span>
        <span class="badge-safe">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg>
          Server SSL HTTPS
        </span>
        <span class="badge-safe">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg>
          Tidak Perlu Login WA
        </span>
        <span class="badge-safe warn">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="M12 8v4M12 16h.01"/></svg>
          Gunakan Secukupnya
        </span>
      </div>
      <p style="font-size:12.5px;color:var(--muted);line-height:1.7">
        Tools ini <b style="color:var(--text)">tidak meminta akun WhatsApp kamu</b> dan hanya memproses link channel publik.
        Password akun di website ini disimpan dalam bentuk <b>hash bcrypt</b> yang tidak bisa dibalikkan.
        Semua komunikasi memakai <b>HTTPS</b> dari Let's Encrypt.
        Namun perlu diingat: setiap layanan otomatisasi memiliki risiko pembatasan dari WhatsApp.
        Gunakan dengan bijak dan sesuai ketentuan yang berlaku.
      </p>
    </div>

    <!-- FAQ -->
    <div class="card" style="margin-top:14px">
      <div class="section-title"><span class="dot"></span> Pertanyaan Umum</div>

      <div class="faq-item">
        <button class="faq-q" onclick="toggleFaq(this)">
          Apakah saya perlu login akun WhatsApp?
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="m6 9 6 6 6-6"/></svg>
        </button>
        <div class="faq-a"><p>Tidak. Cukup daftar akun di website ini, lalu tempel link channel publik WhatsApp yang ingin diberi reaction.</p></div>
      </div>

      <div class="faq-item">
        <button class="faq-q" onclick="toggleFaq(this)">
          Berapa batas reaction per hari?
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="m6 9 6 6 6-6"/></svg>
        </button>
        <div class="faq-a"><p>2 reaction per hari per IP address. Kuota akan reset otomatis pukul 00:00 WITA (UTC+8).</p></div>
      </div>

      <div class="faq-item">
        <button class="faq-q" onclick="toggleFaq(this)">
          Kenapa reaction saya gagal?
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="m6 9 6 6 6-6"/></svg>
        </button>
        <div class="faq-a"><p>Beberapa penyebab umum: link channel tidak valid, kuota habis, API provider sedang down, atau emoji tidak didukung. Cek pesan error pada modal dan riwayat.</p></div>
      </div>

      <div class="faq-item">
        <button class="faq-q" onclick="toggleFaq(this)">
          Apakah data saya aman?
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="m6 9 6 6 6-6"/></svg>
        </button>
        <div class="faq-a"><p>Ya. Password disimpan sebagai hash bcrypt, sesi menggunakan cookie HttpOnly + Secure, dan tidak ada data sensitif yang dikirim ke pihak ketiga.</p></div>
      </div>
    </div>

    <footer class="foot" style="margin-top:16px">
      Renclouds Tools v2 • Dibuat dengan ❤️ untuk komunitas
    </footer>
  </div>

  <!-- ================= AUTH VIEW ================= -->
  <div id="authView" class="hide">
    <div class="card">
      <div class="brand" style="margin-bottom:16px;justify-content:center">
        <div class="logo-box anim-float" aria-hidden="true">
          <svg class="ico ico-md" viewBox="0 0 24 24">
            <path d="M12 2c2.8 3.2 6 6.2 6 10.5a6 6 0 1 1-12 0c0-2.4 1.3-4.5 3-6.5-.2 1.8.8 3.2 2.2 3.2 1.2 0 1.8-1.4.8-7.2z"/>
          </svg>
        </div>
        <div>
          <div class="brand-title">Renclouds Tools</div>
          <div class="brand-sub">Login / Register</div>
        </div>
      </div>

      <div class="tabs">
        <button class="tab active" id="tabLogin" onclick="switchTab('login')">Masuk</button>
        <button class="tab" id="tabRegister" onclick="switchTab('register')">Daftar</button>
      </div>

      <div class="form-msg" id="formMsg"></div>

      <!-- LOGIN FORM -->
      <div id="loginForm">
        <input id="loginId" class="input" type="text" placeholder="Username atau Email" autocomplete="username">
        <input id="loginPw" class="input" type="password" placeholder="Password" autocomplete="current-password">
        <button class="btn-primary btn-block" id="doLoginBtn" onclick="doLogin()">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M15 3h4a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2h-4"/><path d="M10 17l5-5-5-5"/><path d="M15 12H3"/></svg>
          Masuk
        </button>
      </div>

      <!-- REGISTER FORM -->
      <div id="registerForm" class="hide">
        <input id="regUser" class="input" type="text" placeholder="Username (min 3 karakter)" autocomplete="username">
        <input id="regEmail" class="input" type="email" placeholder="Email" autocomplete="email">
        <input id="regPw" class="input" type="password" placeholder="Password (min 6 karakter)" autocomplete="new-password">
        <button class="btn-primary btn-block" id="doRegBtn" onclick="doRegister()">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2"/><circle cx="9" cy="7" r="4"/><path d="M19 8v6M22 11h-6"/></svg>
          Daftar Sekarang
        </button>
      </div>

      <button class="mini-btn" style="width:100%;justify-content:center;margin-top:14px" onclick="goLanding()">
        <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="m15 18-6-6 6-6"/></svg>
        Kembali ke Beranda
      </button>
    </div>
  </div>

  <!-- ================= DASHBOARD VIEW ================= -->
  <div id="dashboardView" class="hide">

    <!-- Header -->
    <section class="card">
      <div class="top">
        <div class="brand">
          <div class="logo-box anim-float" aria-hidden="true">
            <svg class="ico" viewBox="0 0 24 24">
              <path d="M12 2c2.8 3.2 6 6.2 6 10.5a6 6 0 1 1-12 0c0-2.4 1.3-4.5 3-6.5-.2 1.8.8 3.2 2.2 3.2 1.2 0 1.8-1.4.8-7.2z"/>
            </svg>
          </div>
          <div>
            <div class="brand-title">Halo, <span id="userName">User</span>!</div>
            <div class="brand-sub">Renclouds Tools Dashboard</div>
          </div>
        </div>
        <div class="quota-pill" title="Sisa kuota harian">
          <span class="anim-pulse" aria-hidden="true">
            <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M13 2 3 14h9l-1 8 10-12h-9l1-8z"/></svg>
          </span>
          <span id="quotaText">Kuota: <strong>-</strong></span>
        </div>
      </div>
      <div style="display:flex;gap:8px;margin-top:12px">
        <button class="mini-btn" style="flex:1;justify-content:center" onclick="refreshAll()">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M21 12a9 9 0 1 1-3-6.7"/><path d="M21 3v6h-6"/></svg>
          Refresh
        </button>
        <button class="mini-btn" style="flex:1;justify-content:center" onclick="doLogout()">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4"/><path d="m16 17 5-5-5-5"/><path d="M21 12H9"/></svg>
          Logout
        </button>
      </div>
    </section>

    <!-- TOOLS GRID -->
    <section class="card">
      <div class="section-title"><span class="dot"></span> Pilih Tools</div>
      <div class="tools-grid" id="toolsGrid">
        <button class="tool-btn active" data-tool="react" onclick="openTool('react', this)">
          <svg class="ico ico-md" viewBox="0 0 24 24"><path d="M14 9V5a3 3 0 0 0-3-3l-4 9v11h11.28a2 2 0 0 0 2-1.7l1.38-9a2 2 0 0 0-2-2.3zM7 22H4a2 2 0 0 1-2-2v-7a2 2 0 0 1 2-2h3"/></svg>
          <div><h4>Channel React</h4><p>Kirim reaction ke channel WA</p></div>
        </button>
        <button class="tool-btn" data-tool="info" onclick="openTool('info', this)">
          <svg class="ico ico-md" viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="M12 16v-4M12 8h.01"/></svg>
          <div><h4>Info Kuota</h4><p>Cek sisa kuota harian</p></div>
        </button>
        <button class="tool-btn" data-tool="history" onclick="openTool('history', this)">
          <svg class="ico ico-md" viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/></svg>
          <div><h4>Riwayat</h4><p>Lihat riwayat react kamu</p></div>
        </button>
        <button class="tool-btn" data-tool="faq" onclick="openTool('faq', this)">
          <svg class="ico ico-md" viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="M9.1 9a3 3 0 0 1 5.8 1c0 2-3 3-3 3"/><path d="M12 17h.01"/></svg>
          <div><h4>Bantuan</h4><p>FAQ &amp; panduan singkat</p></div>
        </button>
      </div>
    </section>

    <!-- TOOL: REACT -->
    <section class="card" id="tool-react">
      <div class="section-title"><span class="dot"></span> Channel React</div>

      <div class="field-label">
        <span class="left">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M10 13a5 5 0 0 0 7.54.54l3-3a5 5 0 0 0-7.07-7.07l-1.72 1.71"/><path d="M14 11a5 5 0 0 0-7.54-.54l-3 3a5 5 0 0 0 7.07 7.07l1.71-1.71"/></svg>
          Link Channel WhatsApp
        </span>
        <button type="button" class="mini-btn" id="pasteBtn">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><rect x="8" y="2" width="8" height="4" rx="1"/><path d="M16 4h2a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h2"/></svg>
          Tempel
        </button>
      </div>
      <input id="link" class="input" type="url" inputmode="url" autocomplete="off" placeholder="https://whatsapp.com/channel/xxxxx/185">

      <div class="field-label">
        <span class="left">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><circle cx="12" cy="12" r="10"/><path d="M8 14s1.5 2 4 2 4-2 4-2"/><line x1="9" y1="9" x2="9.01" y2="9"/><line x1="15" y1="9" x2="15.01" y2="9"/></svg>
          Pilih Emoji (<span id="countLabel">0</span>/5)
        </span>
      </div>
      <div class="presets">
        <button type="button" class="preset-chip" data-preset="🔥,⚡,💯,🗿,✨">🔥 Hype Pack</button>
        <button type="button" class="preset-chip" data-preset="😂,😹,🗿,😎,🥳">😂 Fun Pack</button>
        <button type="button" class="preset-chip" data-preset="❤️,🥰,✨,👍,🔥">❤️ Love Pack</button>
      </div>
      <div class="emoji-grid" id="emojiGrid" style="margin-top:10px"></div>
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

    <!-- TOOL: INFO KUOTA -->
    <section class="card hide" id="tool-info">
      <div class="section-title"><span class="dot"></span> Info Kuota Harian</div>
      <div class="card-2" style="text-align:center">
        <div style="font-size:12px;color:var(--muted);margin-bottom:8px">Sisa kuota kamu saat ini</div>
        <div id="quotaBig" style="font-size:36px;font-weight:750;color:#a895ff">- / -</div>
        <div style="font-size:12px;color:var(--muted);margin-top:8px">Reset setiap pukul 00:00 WITA</div>
      </div>
      <div style="font-size:12px;color:var(--muted);line-height:1.7;margin-top:12px">
        Kuota dihitung per <b>IP address</b>, bukan per akun.
        Jika kamu dan temanmu satu jaringan, kuota akan berbagi.
      </div>
      <button class="mini-btn" style="margin-top:12px;width:100%;justify-content:center" onclick="fetchQuota()">
        <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M21 12a9 9 0 1 1-3-6.7"/><path d="M21 3v6h-6"/></svg>
        Cek Ulang
      </button>
    </section>

    <!-- TOOL: HISTORY -->
    <section class="card hide" id="tool-history">
      <div class="sec-head">
        <div class="sec-title">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/></svg>
          Riwayat React Kamu
        </div>
        <button type="button" class="mini-btn" onclick="loadHistory(true)">Refresh</button>
      </div>
      <div class="history-list" id="historyList">
        <div class="empty-state">Memuat...</div>
      </div>
    </section>

    <!-- TOOL: FAQ -->
    <section class="card hide" id="tool-faq">
      <div class="section-title"><span class="dot"></span> Bantuan &amp; Panduan</div>
      <div class="faq-item">
        <button class="faq-q" onclick="toggleFaq(this)">Cara pakai Channel React <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="m6 9 6 6 6-6"/></svg></button>
        <div class="faq-a"><p>1) Buka channel WhatsApp, salin link channel (bukan link grup). 2) Tempel di kolom. 3) Pilih 1–5 emoji. 4) Klik Kirim React. Tunggu sampai modal status muncul.</p></div>
      </div>
      <div class="faq-item">
        <button class="faq-q" onclick="toggleFaq(this)">Kenapa muncul "Limit habis"? <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="m6 9 6 6 6-6"/></svg></button>
        <div class="faq-a"><p>Karena kuota harian 2 reaction per IP sudah terpakai. Kuota reset pukul 00:00 WITA. Coba lagi besok atau gunakan jaringan lain.</p></div>
      </div>
      <div class="faq-item">
        <button class="faq-q" onclick="toggleFaq(this)">Aman nggak sih tools ini? <svg class="ico ico-sm" viewBox="0 0 24 24"><path d="m6 9 6 6 6-6"/></svg></button>
        <div class="faq-a"><p>Tools ini tidak meminta akun WhatsApp kamu dan hanya memproses link channel publik. Password akun website di-hash bcrypt, koneksi HTTPS. Tetap gunakan dengan bijak.</p></div>
      </div>
    </section>

    <footer class="foot">
      Renclouds Tools v2 • Limit 2 react/hari per IP • Reset 00:00 WITA
    </footer>
  </div>

</main>

<script>
/* ============ MODAL RENDZZ ============ */
function showRCStatus(type, username = "User") {
  const modal = document.getElementById("rcModal");
  const icon = document.getElementById("rcIcon");
  const path = document.getElementById("rcPath");
  const title = document.getElementById("rcTitle");
  const message = document.getElementById("rcMessage");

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
function closeRCModal() {
  document.getElementById("rcModal").classList.remove("show");
}
document.getElementById("rcModal").addEventListener("click", e => {
  if (e.target.id === "rcModal") closeRCModal();
});

/* ============ VIEW SWITCH ============ */
const landingView = document.getElementById("landingView");
const authView = document.getElementById("authView");
const dashboardView = document.getElementById("dashboardView");

function showLanding() {
  landingView.classList.remove("hide");
  authView.classList.add("hide");
  dashboardView.classList.add("hide");
}
function showAuth(mode) {
  landingView.classList.add("hide");
  authView.classList.remove("hide");
  dashboardView.classList.add("hide");
  switchTab(mode || "login");
}
function showDashboard(user) {
  landingView.classList.add("hide");
  authView.classList.add("hide");
  dashboardView.classList.remove("hide");
  document.getElementById("userName").textContent = user.username;
  fetchQuota();
  loadHistory();
  syncButtons();
}
function goLanding(){ showLanding(); }

function switchTab(mode) {
  const tabL = document.getElementById("tabLogin");
  const tabR = document.getElementById("tabRegister");
  const formL = document.getElementById("loginForm");
  const formR = document.getElementById("registerForm");
  hideFormMsg();
  if (mode === "login") {
    tabL.classList.add("active"); tabR.classList.remove("active");
    formL.classList.remove("hide"); formR.classList.add("hide");
  } else {
    tabR.classList.add("active"); tabL.classList.remove("active");
    formR.classList.remove("hide"); formL.classList.add("hide");
  }
}

function showFormMsg(type, text) {
  const el = document.getElementById("formMsg");
  el.className = "form-msg show " + (type === "ok" ? "ok" : "bad");
  el.textContent = text;
}
function hideFormMsg() {
  document.getElementById("formMsg").className = "form-msg";
}

/* ============ AUTH ============ */
async function doLogin() {
  const id = document.getElementById("loginId").value.trim();
  const pw = document.getElementById("loginPw").value;
  if (!id || !pw) return showFormMsg("bad", "Isi username/email dan password.");

  const btn = document.getElementById("doLoginBtn");
  btn.disabled = true;
  try {
    const res = await fetch("/api/auth/login", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ username: id, password: pw })
    });
    const data = await res.json();
    if (data.status) {
      showFormMsg("ok", data.message || "Login berhasil!");
      setTimeout(() => showDashboard(data.user), 400);
    } else {
      showFormMsg("bad", data.message || "Login gagal.");
    }
  } catch(e) {
    showFormMsg("bad", "Kesalahan jaringan: " + e.message);
  } finally {
    btn.disabled = false;
  }
}

async function doRegister() {
  const username = document.getElementById("regUser").value.trim();
  const email = document.getElementById("regEmail").value.trim();
  const password = document.getElementById("regPw").value;
  if (!username || !email || !password) return showFormMsg("bad", "Lengkapi semua field.");

  const btn = document.getElementById("doRegBtn");
  btn.disabled = true;
  try {
    const res = await fetch("/api/auth/register", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ username, email, password })
    });
    const data = await res.json();
    if (data.status) {
      showFormMsg("ok", data.message || "Registrasi berhasil!");
      setTimeout(() => showDashboard(data.user), 400);
    } else {
      showFormMsg("bad", data.message || "Registrasi gagal.");
    }
  } catch(e) {
    showFormMsg("bad", "Kesalahan jaringan: " + e.message);
  } finally {
    btn.disabled = false;
  }
}

async function doLogout() {
  try {
    await fetch("/api/auth/logout", { method: "POST" });
  } catch {}
  showLanding();
}

/* ============ TOOLS ============ */
function openTool(name, btnEl) {
  document.querySelectorAll("#toolsGrid .tool-btn").forEach(b => b.classList.remove("active"));
  if (btnEl) btnEl.classList.add("active");

  ["react","info","history","faq"].forEach(t => {
    const el = document.getElementById("tool-" + t);
    if (t === name) el.classList.remove("hide");
    else el.classList.add("hide");
  });

  if (name === "history") loadHistory(true);
  if (name === "info") fetchQuota();
}

/* ============ REACT TOOL ============ */
const EMOJIS = ["🔥","❤️","😂","😹","🗿","👍","⚡","✨","💯","😎","🥰","🥳"];
const MAX = 5;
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
  btnMap.forEach((btn, emoji) => btn.classList.toggle("active", picked.includes(emoji)));
  countLabel.textContent = String(picked.length);
  selectedBox.innerHTML = picked.length
    ? picked.map(e => `<span class="tag">${e}</span>`).join("")
    : `<span style="color:var(--muted)">Belum ada emoji dipilih</span>`;
}

function toggleEmoji(emoji) {
  if (picked.includes(emoji)) picked = picked.filter(x => x !== emoji);
  else {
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
    picked = chip.dataset.preset.split(",").filter(Boolean).slice(0, MAX);
    syncButtons();
  };
});
document.getElementById("clearBtn").onclick = () => { picked = []; syncButtons(); };
document.getElementById("pasteBtn").onclick = async () => {
  try {
    const text = await navigator.clipboard.readText();
    if (text) { linkInput.value = text.trim(); linkInput.focus(); }
  } catch {
    showResult(false, "Izin clipboard ditolak. Tempel manual di kolom link.");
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
    "&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"
  }[c]));
}

function updateQuotaUI(quota) {
  if (!quota || typeof quota.remaining !== "number" || typeof quota.limit !== "number") return;
  quotaText.innerHTML = `Kuota: <strong>${quota.remaining}/${quota.limit}</strong>`;
  const big = document.getElementById("quotaBig");
  if (big) big.textContent = `${quota.remaining} / ${quota.limit}`;
}

async function fetchQuota() {
  try {
    const res = await fetch("/api/quota", { cache: "no-store" });
    const data = await res.json();
    if (data && data.status) updateQuotaUI(data);
  } catch {}
}

async function loadHistory(force = false) {
  try {
    const res = await fetch("/api/history", { cache: "no-store" });
    const data = await res.json();
    if (!data.status) return;
    const items = data.items || [];
    if (!items.length) {
      historyList.innerHTML = `<div class="empty-state">Belum ada riwayat react.</div>`;
      return;
    }
    historyList.innerHTML = "";
    items.forEach(item => {
      const time = new Date(item.created_at).toLocaleString("id-ID", {
        day:"2-digit", month:"short", hour:"2-digit", minute:"2-digit"
      });
      const row = document.createElement("div");
      row.className = "history-item";
      row.innerHTML = `
        <div class="history-meta">
          <div class="history-url">${escapeHtml(item.link)}</div>
          <div class="history-sub">${escapeHtml(item.emojis)} • ${escapeHtml(time)} • ${item.ok ? "Berhasil" : "Gagal"}</div>
        </div>
        <span style="font-size:11px;color:#a895ff;font-weight:600">Pakai</span>
      `;
      row.onclick = () => {
        linkInput.value = item.link;
        picked = item.emojis.split(",").slice(0, MAX);
        syncButtons();
        openTool("react", document.querySelector('.tool-btn[data-tool="react"]'));
        window.scrollTo({ top: 0, behavior: "smooth" });
      };
      historyList.appendChild(row);
    });
  } catch {}
}

function refreshAll() {
  fetchQuota();
  loadHistory(true);
}

/* ============ SEND REACT (dengan modal Rendzz) ============ */
sendBtn.onclick = async () => {
  const link = linkInput.value.trim();
  if (!link) { showResult(false, "Link channel WhatsApp wajib diisi."); return; }
  if (!picked.length) { showResult(false, "Pilih minimal 1 emoji."); return; }

  sendBtn.disabled = true;
  const prevHtml = sendBtn.innerHTML;
  sendBtn.innerHTML = `<span class="spinner"></span> Mengirim...`;

  let username = document.getElementById("userName").textContent || "User";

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
      loadHistory(true);
      showRCStatus("success", username);
    } else {
      showResult(false, (data && data.message) || "Gagal mengirim react.", data);
      showRCStatus("failed", username);
    }
  } catch (err) {
    showResult(false, "Kesalahan jaringan: " + err.message);
    showRCStatus("failed", username);
  } finally {
    sendBtn.disabled = false;
    sendBtn.innerHTML = prevHtml;
  }
};

/* ============ FAQ TOGGLE ============ */
function toggleFaq(btn) {
  const item = btn.closest(".faq-item");
  if (item) item.classList.toggle("open");
}

/* ============ INIT ============ */
async function init() {
  try {
    const res = await fetch("/api/auth/me", { cache: "no-store" });
    const data = await res.json();
    if (data && data.status && data.user) {
      showDashboard(data.user);
      return;
    }
  } catch {}
  showLanding();
}
syncButtons();
init();
</script>
</body>
</html>
HTML

# ============================================================
#  NGINX CONFIG
# ============================================================
cat > "/etc/nginx/sites-available/$DOMAIN" <<EOF
server {
    listen 80;
    server_name $DOMAIN;

    root $WEBROOT;
    index index.html;

    client_max_body_size 2m;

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

# ---------- SSL ----------
log "Memasang SSL Let's Encrypt..."
certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos -m "$EMAIL" --redirect
systemctl reload nginx

ok "=========================================="
ok " RENCLOUDS TOOLS v2 BERHASIL DIINSTALL!"
ok " Landing  : https://$DOMAIN"
ok " Login    : https://$DOMAIN  (Daftar / Masuk)"
ok " Dashboard: https://$DOMAIN  (setelah login)"
ok " API      : https://$DOMAIN/api/react"
ok " Database : $APIDIR/data/app.db"
ok " Limit    : $DAILY_LIMIT react/hari per IP"
ok "=========================================="
