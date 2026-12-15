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

ONION_RE = re.compile(r"\b[a-z2-7]{16,56}\.onion\b", re.IGNORECASE)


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
    return {
        "name": redact(data.get("name", "")),
        "description": redact(data.get("description", "")),
        "version": data.get("version", ""),
        "urls": redact(data.get("urls", []) or []),
    }


def payload():
    result = {
        "checked_at": datetime.now(timezone.utc).isoformat(),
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
</style>
</head>
<body>
<h1>NutShell Mint</h1>
<p class="sub">Read-only status. The mint API is public; this page is behind the Umbrel login.</p>
<div id="banner">Checking…</div>
<div class="grid">
  <div class="card"><h2>Mint</h2><div id="mint"></div></div>
  <div class="card"><h2>LND backend</h2><div id="lnd"></div></div>
</div>
<script>
const el = (id) => document.getElementById(id);
function row(k, v, cls) {
  const d = document.createElement('div'); d.className = 'row';
  const a = document.createElement('span'); a.textContent = k;
  const b = document.createElement('span'); if (cls) b.className = cls;
  b.textContent = v === undefined || v === null ? '-' : String(v);
  d.append(a, b); return d;
}
async function refresh() {
  try {
    const r = await fetch('/api/status', {cache: 'no-store'});
    const d = await r.json();
    el('banner').textContent = d.ready
      ? 'Ready: Mint and LND are available.'
      : 'Not ready: check LND channels and inbound liquidity.';
    el('banner').className = d.ready ? 'ok' : 'warn';
    const m = el('mint'); m.replaceChildren();
    if (d.mint) {
      m.append(row('Name', d.mint.name), row('Version', d.mint.version));
      d.mint.urls.forEach((u) => m.append(row('URL', u)));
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

    def _send(self, code, body, content_type):
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'",
        )
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path == "/api/status":
            body = json.dumps(payload(), sort_keys=True).encode()
            self._send(200, body, "application/json")
        elif path == "/status" or path == "/":
            self._send(200, PAGE.encode(), "text/html; charset=utf-8")
        else:
            self._send(404, b"Not found", "text/plain")

    def log_message(self, fmt, *args):
        pass


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
