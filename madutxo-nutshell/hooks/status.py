#!/usr/bin/env python3
"""Read-only status endpoint for NutShell Mint.

Serves a small dashboard at /status and JSON at /api/status. It never writes
state and never receives admin credentials: it uses the mint's least-privilege
macaroon with info:read/offchain:read only.
"""

import json
import os
import re
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import httpx

LND_URL = os.environ.get("MINT_LND_REST_ENDPOINT", "").rstrip("/")
LND_CERT = os.environ.get("MINT_LND_REST_CERT", "/lnd/tls.cert")
LND_MACAROON = os.environ.get("MINT_LND_REST_MACAROON", "/data/mint.macaroon")
MINT_URL = os.environ.get("MINT_URL", "http://mint:3338").rstrip("/")
MIN_INBOUND = int(os.environ.get("MINT_MIN_INBOUND_SAT", "10000"))
ONION_FILE = os.environ.get("ONION_FILE", "/data/onion")
QR_JS_FILE = os.environ.get("QR_JS_FILE", "/qr.js")

ONION_RE = re.compile(r"\b[a-z2-7]{16,56}\.onion\b", re.IGNORECASE)
ONION_FULL_RE = re.compile(r"^[a-z2-7]{16,56}\.onion$")


def onion_url():
    """Return the mint's own onion URL, or None.

    The address is read from the file the pre-start hook copies out of Tor, so
    the page never has to trust a value from the network. It is the operator's
    own address, the same one the mint publishes in /v1/info for wallets; this
    page sits behind the Umbrel login.
    """
    try:
        with open(ONION_FILE, "r", encoding="utf-8") as handle:
            candidate = handle.read(256).strip().lower()
    except OSError:
        return None
    if not ONION_FULL_RE.match(candidate):
        return None
    return f"http://{candidate}"


def redact(value):
    if isinstance(value, str):
        return ONION_RE.sub("<redacted>.onion", value)
    if isinstance(value, list):
        return [redact(v) for v in value]
    if isinstance(value, dict):
        return {k: redact(v) for k, v in value.items()}
    return value


def macaroon_header():
    with open(LND_MACAROON, "rb") as handle:
        return handle.read().hex()


def sat_amount(value):
    """Read an lnd amount: {"sat": "30000", "msat": ...}, or a bare number/string.

    lnd 0.21 returns local_balance/remote_balance as Amount messages, so reading
    them as a number raised TypeError and hid the real liquidity (NS-16).
    """
    if isinstance(value, dict):
        value = value.get("sat", 0)
    try:
        return int(value or 0)
    except (TypeError, ValueError):
        return 0


def lnd_status():
    headers = {"Grpc-Metadata-macaroon": macaroon_header()}
    with httpx.Client(base_url=LND_URL, verify=LND_CERT, headers=headers, timeout=10) as client:
        info = client.get("/v1/getinfo")
        info.raise_for_status()
        balances = client.get("/v1/balance/channels")
        balances.raise_for_status()
        info_data = info.json()
        balance_data = balances.json()

    synced = bool(info_data.get("synced_to_chain"))
    active_channels = int(info_data.get("num_active_channels", 0) or 0)
    peers = int(info_data.get("num_peers", 0) or 0)
    outbound = sat_amount(balance_data.get("local_balance", balance_data.get("balance", 0)))
    inbound = sat_amount(balance_data.get("remote_balance", 0))

    return {
        "synced_to_chain": synced,
        "block_height": info_data.get("block_height"),
        "alias": redact(info_data.get("alias", "")),
        "version": info_data.get("version", ""),
        "active_channels": active_channels,
        "peers": peers,
        "outbound_sat": outbound,
        "inbound_sat": inbound,
        "ready": synced and active_channels >= 1 and inbound >= MIN_INBOUND,
        "min_inbound_sat": MIN_INBOUND,
    }


def mint_status():
    with httpx.Client(base_url=MINT_URL, timeout=10) as client:
        response = client.get("/v1/info")
        response.raise_for_status()
        data = response.json()
    # NUT-04/05 publish the effective caps, so the page can show whether the
    # App Settings actually reached the mint. JSON object keys are strings.
    nuts = data.get("nuts") or {}
    limits = {}
    for nut, key in ((4, "mint"), (5, "melt")):
        nut_data = nuts.get(str(nut)) or nuts.get(nut) or {}
        methods = nut_data.get("methods") or []
        entry = next(
            (
                m
                for m in methods
                if m.get("method") == "bolt11" and m.get("unit") == "sat"
            ),
            methods[0] if methods else None,
        )
        amount = entry.get("max_amount") if entry else None
        limits[key] = int(amount) if amount else None
    contacts = []
    for contact in data.get("contact") or []:
        method = redact(str(contact.get("method", "")))[:32]
        info = redact(str(contact.get("info", "")))[:256]
        if method and info:
            contacts.append({"method": method, "info": info})
    return {
        "name": redact(data.get("name", "")),
        "description": redact(data.get("description", "")),
        "version": data.get("version", ""),
        "urls": redact(data.get("urls", []) or []),
        "contact": contacts,
        "limits": limits,
    }


def payload():
    result = {
        "checked_at": datetime.now(timezone.utc).isoformat(),
        "onion": onion_url(),
        "lnd": None,
        "mint": None,
        "lnd_error": None,
        "mint_error": None,
        "ready": False,
    }
    try:
        result["lnd"] = lnd_status()
    except Exception as exc:  # no secrets in the error string
        result["lnd_error"] = f"{type(exc).__name__}: {str(exc)[:160]}"
    try:
        result["mint"] = mint_status()
    except Exception as exc:
        result["mint_error"] = f"{type(exc).__name__}: {str(exc)[:160]}"
    if result["lnd"] and result["mint"] and result["lnd"]["ready"]:
        result["ready"] = True
    return result


PAGE = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>NutShell status</title>
<style>
:root{color-scheme:dark;font-family:system-ui,-apple-system,sans-serif;background:#0d1117;color:#e6edf3}
body{margin:0;padding:2rem;max-width:52rem}
h1{font-size:1.4rem;margin:0 0 .25rem}
p.sub{color:#8b949e;margin:0 0 1.5rem}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(15rem,1fr));gap:1rem}
.card{background:#161b22;border:1px solid #30363d;border-radius:10px;padding:1rem}
.card h2{font-size:.8rem;text-transform:uppercase;letter-spacing:.08em;color:#8b949e;margin:0 0 .75rem}
.row{display:flex;justify-content:space-between;gap:1rem;padding:.2rem 0;font-size:.9rem}
.row span:first-child{color:#8b949e}
.ok{color:#3fb950}.warn{color:#d29922}.bad{color:#f85149}
#banner{margin-bottom:1rem;padding:.75rem 1rem;border-radius:8px;background:#161b22;border:1px solid #30363d}
code{font-family:ui-monospace,monospace;font-size:.85rem}
.connect{display:flex;gap:1.25rem;align-items:center;flex-wrap:wrap}
.connect .qr{background:#fff;padding:8px;border-radius:8px;line-height:0}
.connect .qr canvas{display:block;width:180px;height:180px}
.connect .addr{flex:1 1 15rem;min-width:0}
.connect .addr .label{color:#8b949e;font-size:.8rem;text-transform:uppercase;letter-spacing:.08em;margin-bottom:.4rem}
.addr-text{display:block;font-family:ui-monospace,monospace;font-size:.8rem;line-height:1.45;
  overflow-wrap:anywhere;word-break:break-all;white-space:normal;color:#e6edf3;
  background:#0d1117;border:1px solid #30363d;border-radius:6px;padding:.55rem .65rem}
.actions{display:flex;gap:.5rem;margin-top:.6rem;flex-wrap:wrap}
button.copy{font:inherit;font-size:.8rem;color:#e6edf3;background:#21262d;border:1px solid #30363d;
  border-radius:6px;padding:.4rem .7rem;cursor:pointer}
button.copy:hover{background:#30363d}
.row .npub{font-family:ui-monospace,monospace;overflow-wrap:anywhere;word-break:break-all}
.row button.copy{flex:none;margin-left:.5rem}
.muted{color:#8b949e;font-size:.85rem}
</style>
</head>
<body>
<h1 id="title">NutShell Mint</h1>
<p class="sub">This is your mint's address for wallets, with its live Lightning status. The Cashu API is public; this page is behind the Umbrel login.</p>
<div id="banner">Checking…</div>
<div class="card" style="margin-bottom:1rem">
  <h2>Wallet connection</h2>
  <div id="connect" class="connect"></div>
</div>
<div class="grid">
  <div class="card"><h2>Mint</h2><div id="mint"></div></div>
  <div class="card"><h2>LND backend</h2><div id="lnd"></div></div>
</div>
<script src="/qr.js"></script>
<script>
const el = (id) => document.getElementById(id);
function row(k, v, cls) {
  const d = document.createElement('div'); d.className = 'row';
  const a = document.createElement('span'); a.textContent = k;
  const b = document.createElement('span'); if (cls) b.className = cls;
  b.textContent = v === undefined || v === null ? '-' : String(v);
  d.append(a, b); return d;
}
function ownerRow(value) {
  if (!value) return row('Owner (Nostr)', 'not published', 'muted');
  const d = row('Owner (Nostr)', value, 'npub');
  const b = document.createElement('button');
  b.className = 'copy'; b.type = 'button'; b.textContent = 'Copy npub';
  b.addEventListener('click', () => copyText(value, b, 'Copy npub'));
  d.append(b); return d;
}
function limitText(v) {
  return v ? Number(v).toLocaleString() + ' sat' : 'no cap - check App Settings';
}
function copyText(text, button, label) {
  const reset = label || 'Copy address';
  const done = () => { button.textContent = 'Copied'; setTimeout(() => { button.textContent = reset; }, 1500); };
  if (navigator.clipboard && window.isSecureContext) {
    navigator.clipboard.writeText(text).then(done).catch(() => fallbackCopy(text, done));
  } else fallbackCopy(text, done);
}
function fallbackCopy(text, done) {
  const ta = document.createElement('textarea');
  ta.value = text; ta.setAttribute('readonly', '');
  ta.style.position = 'fixed'; ta.style.opacity = '0';
  document.body.append(ta); ta.select();
  try { document.execCommand('copy'); done(); } catch (e) {}
  ta.remove();
}
function drawQR(text) {
  if (typeof QRCode === 'undefined') return null;
  const qr = new QRCode(0, 2);           // 0 = auto type, 2 = error correction H
  qr.addData(text); qr.make();
  const canvas = document.createElement('canvas');
  const size = 360, cell = size / qr.moduleCount;   // 2x for crisp rendering
  canvas.width = size; canvas.height = size;
  canvas.setAttribute('aria-label', 'QR code for the mint address');
  const ctx = canvas.getContext('2d');
  ctx.fillStyle = '#ffffff'; ctx.fillRect(0, 0, size, size);
  ctx.fillStyle = '#000000';
  for (let r = 0; r < qr.moduleCount; r++)
    for (let c = 0; c < qr.moduleCount; c++)
      if (qr.getModule(r, c)) ctx.fillRect(c * cell, r * cell, cell + 0.5, cell + 0.5);
  return canvas;
}
function renderConnection(onion) {
  const box = el('connect'); box.replaceChildren();
  if (!onion) {
    const p = document.createElement('p'); p.className = 'muted';
    p.textContent = 'The onion address is not available yet. It appears after the app has started once.';
    box.append(p); return;
  }
  const qrw = document.createElement('div'); qrw.className = 'qr';
  const canvas = drawQR(onion);
  if (canvas) qrw.append(canvas);
  const addr = document.createElement('div'); addr.className = 'addr';
  const label = document.createElement('div'); label.className = 'label'; label.textContent = 'Tor address';
  const text = document.createElement('code'); text.className = 'addr-text'; text.textContent = onion;
  const actions = document.createElement('div'); actions.className = 'actions';
  const copy = document.createElement('button'); copy.className = 'copy'; copy.type = 'button';
  copy.textContent = 'Copy address';
  copy.addEventListener('click', () => copyText(onion, copy));
  actions.append(copy);
  addr.append(label, text, actions);
  box.append(qrw, addr);
}
async function refresh() {
  try {
    const r = await fetch('/api/status', {cache: 'no-store'});
    const d = await r.json();
    el('banner').textContent = d.ready
      ? 'Ready: Mint and LND are available.'
      : 'Not ready: check LND channels and inbound liquidity.';
    el('banner').className = d.ready ? 'ok' : 'warn';
    renderConnection(d.onion);
    if (d.mint && d.mint.name) el('title').textContent = d.mint.name;
    const m = el('mint'); m.replaceChildren();
    if (d.mint) {
      m.append(row('Name', d.mint.name), row('Version', d.mint.version));
      if (d.mint.description) m.append(row('Description', d.mint.description));
      const contacts = d.mint.contact || [];
      const nostr = contacts.find((c) => (c.method || '').toLowerCase() === 'nostr');
      m.append(ownerRow(nostr ? nostr.info : ''));
      for (const c of contacts) {
        if (nostr && c === nostr) continue;
        m.append(row('Contact (' + (c.method || 'other') + ')', c.info));
      }
      const lim = d.mint.limits || {};
      m.append(row('Mint limit', limitText(lim.mint), lim.mint ? '' : 'warn'));
      m.append(row('Melt limit', limitText(lim.melt), lim.melt ? '' : 'warn'));
    } else m.append(row('Error', d.mint_error || 'unavailable', 'bad'));
    const l = el('lnd'); l.replaceChildren();
    if (d.lnd) {
      l.append(row('Synced', d.lnd.synced_to_chain ? 'yes' : 'no', d.lnd.synced_to_chain ? 'ok' : 'bad'));
      l.append(row('Block height', d.lnd.block_height));
      l.append(row('Active channels', d.lnd.active_channels, d.lnd.active_channels > 0 ? 'ok' : 'bad'));
      l.append(row('Peers', d.lnd.peers));
      l.append(row('Inbound', d.lnd.inbound_sat + ' sats', d.lnd.inbound_sat >= d.lnd.min_inbound_sat ? 'ok' : 'warn'));
      l.append(row('Outbound', d.lnd.outbound_sat + ' sats'));
      l.append(row('Minimum inbound', d.lnd.min_inbound_sat + ' sats'));
    } else l.append(row('Error', d.lnd_error || 'unavailable', 'bad'));
  } catch (e) {
    el('banner').textContent = 'Status request failed.'; el('banner').className = 'bad';
  }
}
refresh(); setInterval(refresh, 15000);
</script>
</body>
</html>
"""


class Handler(BaseHTTPRequestHandler):
    server_version = "NutShellStatus/1"

    def _send(self, code, body, content_type, cache="no-store"):
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", cache)
        self.send_header(
            "Content-Security-Policy",
            "default-src 'self'; style-src 'unsafe-inline'; "
            "script-src 'self' 'unsafe-inline'; connect-src 'self'",
        )
        self.end_headers()
        self.wfile.write(body)

    def _send_qr_js(self):
        try:
            with open(QR_JS_FILE, "rb") as handle:
                body = handle.read()
        except OSError:
            self._send(404, b"Not found", "text/plain")
            return
        self._send(200, body, "text/javascript; charset=utf-8", cache="public, max-age=3600")

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path == "/api/status":
            body = json.dumps(payload(), sort_keys=True).encode()
            self._send(200, body, "application/json")
        elif path == "/qr.js":
            self._send_qr_js()
        elif path == "/status" or path == "/":
            self._send(200, PAGE.encode(), "text/html; charset=utf-8")
        else:
            self._send(404, b"Not found", "text/plain")

    def log_message(self, fmt, *args):
        pass


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
