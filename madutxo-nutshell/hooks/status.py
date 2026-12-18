#!/usr/bin/env python3
"""Read-only status endpoint for NutShell Mint.

Serves a small dashboard at /status and JSON at /api/status. It never writes
state and never receives admin credentials: it uses the mint's least-privilege
macaroon with info:read/offchain:read only.
"""

import json
import os
import re
import shutil
import sqlite3
import threading
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import httpx

LND_URL = os.environ.get("MINT_LND_REST_ENDPOINT", "").rstrip("/")
LND_CERT = os.environ.get("MINT_LND_REST_CERT", "/lnd/tls.cert")
LND_MACAROON = os.environ.get("MINT_LND_REST_MACAROON", "/data/status.macaroon")
MINT_URL = os.environ.get("MINT_URL", "http://mint:3338").rstrip("/")
MINT_DB = os.environ.get("MINT_DB", "/data/mint/mint.sqlite3")
LOG_FILE = os.environ.get("LOG_FILE", "/data/logs/mint.log")
ONION_FILE = os.environ.get("ONION_FILE", "/data/onion")
QR_JS_FILE = os.environ.get("QR_JS_FILE", "/qr.js")
LOGO_FILE = os.environ.get("LOGO_FILE", "/cashu-logo.png")

# Bounds for the read-only views: the page must never read a whole database or
# a whole log file, however large they grow.
LOG_TAIL_BYTES = 65536
LOG_TAIL_LINES = 60
MAX_LINE = 400
DB_SCRATCH = "/tmp/mint-db"
DB_COPY_MAX = 8 * 1024 * 1024


def to_int(value):
    try:
        return int(value)
    except (TypeError, ValueError):
        return 0


# A saved setting that was cleared arrives as "". Keep the page up when that
# happens instead of dying at import with ValueError.
MIN_INBOUND = to_int(os.environ.get("MINT_MIN_INBOUND_SAT") or "10000")
MAX_BALANCE = to_int(os.environ.get("MINT_MAX_BALANCE") or "100000") or None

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


# The mint's rate limiter keeps its minute window open while requests keep
# arriving (strategy fixed-window-elastic-expiry), so a steady poller walks the
# counter to the 600/minute cap and is refused from then on. The mint's own
# healthcheck is exempt because it arrives from 127.0.0.1; this container is
# not. The page refreshes every 15 s and its healthcheck calls /api/status
# every 30 s, so /v1/info is cached here (MUTXO-NS-21). A 300 s gap also leaves
# the key idle past the 60 s window, which lets an already pinned key expire.
MINT_INFO_TTL = 300.0
_mint_info = {"at": 0.0, "value": None, "error": None, "retry_at": 0.0}


def mint_status():
    now = time.monotonic()
    if _mint_info["value"] is not None and now - _mint_info["at"] < MINT_INFO_TTL:
        return _mint_info["value"]
    if now < _mint_info["retry_at"]:
        if _mint_info["value"] is not None:
            return _mint_info["value"]
        raise RuntimeError(_mint_info["error"] or "mint info unavailable")
    try:
        with httpx.Client(base_url=MINT_URL, timeout=10) as client:
            response = client.get("/v1/info")
            response.raise_for_status()
            data = response.json()
    except Exception as exc:
        # Retry no sooner than the cache window: hammering a pinned key keeps
        # its window from ever closing, so a pause is the only way out.
        _mint_info["retry_at"] = now + MINT_INFO_TTL
        _mint_info["error"] = f"{type(exc).__name__}: {str(exc)[:160]}"
        if _mint_info["value"] is not None:
            return _mint_info["value"]
        raise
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
    raw_contacts = data.get("contact")
    if isinstance(raw_contacts, list):
        for contact in raw_contacts:
            if not isinstance(contact, dict):
                continue
            method = redact(str(contact.get("method", "")))[:32]
            info = redact(str(contact.get("info", "")))[:256]
            if method and info:
                contacts.append({"method": method, "info": info})
    value = {
        "name": redact(data.get("name", "")),
        "description": redact(data.get("description", "")),
        "version": data.get("version", ""),
        "urls": redact(data.get("urls", []) or []),
        "contact": contacts,
        "limits": limits,
    }
    _mint_info.update(at=now, value=value, error=None)
    return value


_db_lock = threading.Lock()
_db_copy = {"signature": None, "path": None}


def db_signature():
    """Describe the database as the writer last left it."""
    parts = []
    for suffix in ("", "-wal"):
        try:
            stat = os.stat(MINT_DB + suffix)
        except OSError:
            parts.append("-")
        else:
            parts.append("%d:%d" % (stat.st_size, stat.st_mtime_ns))
    return "|".join(parts)


def db_snapshot():
    """Return this container's own copy of the mint database.

    The mint keeps SQLite in WAL mode and leaves only mint.sqlite3 on disk
    between requests: it checkpoints and drops -shm and -wal when its connection
    closes. A read-only open still has to build the wal-index beside the file,
    and /data is mounted read-only here, so `mode=ro` on the mint's own file
    fails with "unable to open database file" (measured on 0.22.1-8).

    Copying the database, and its log when one is present, into tmpfs keeps
    /data read-only, hands SQLite a writable copy it can recover against, and
    includes commits the mint has not checkpointed yet. The copy is reused until
    the source changes; it is never written back. Callers hold _db_lock, so a
    copy is never made underneath a reader.
    """
    if not os.path.isfile(MINT_DB):
        raise RuntimeError("mint database not created yet")
    signature = db_signature()
    if _db_copy["signature"] == signature and os.path.isfile(_db_copy["path"] or ""):
        return _db_copy["path"]
    total = 0
    for suffix in ("", "-wal"):
        try:
            total += os.path.getsize(MINT_DB + suffix)
        except OSError:
            pass
    if total > DB_COPY_MAX:
        raise RuntimeError(
            "mint database is %d KB; the page copies at most %d KB"
            % (total // 1024, DB_COPY_MAX // 1024)
        )
    os.makedirs(DB_SCRATCH, mode=0o700, exist_ok=True)
    target = os.path.join(DB_SCRATCH, "mint.sqlite3")
    for suffix in ("", "-wal", "-shm"):
        try:
            os.unlink(target + suffix)
        except OSError:
            pass
    shutil.copyfile(MINT_DB, target)
    try:
        shutil.copyfile(MINT_DB + "-wal", target + "-wal")
    except OSError:
        pass
    os.chmod(target, 0o600)
    _db_copy["signature"] = signature
    _db_copy["path"] = target
    return target


def db_query(sql, params=()):
    """Run one read-only query against the copied database.

    The lock is held for the copy, the connection and the query, so no request
    can truncate a copy another one is reading. The SQL is always a SELECT with
    an explicit column list: keysets.seed, melt_quotes.proof and the bolt11
    invoices are never read.
    """
    with _db_lock:
        try:
            connection = sqlite3.connect(db_snapshot(), timeout=2.0)
        except sqlite3.DatabaseError:
            # A copy taken while the mint was checkpointing can be torn. Drop it
            # so the next view re-copies instead of repeating the same error.
            _db_copy["signature"] = None
            raise
        try:
            connection.row_factory = sqlite3.Row
            return [dict(row) for row in connection.execute(sql, params).fetchall()]
        finally:
            connection.close()


def quote_state(item):
    # 0.22.1 replaced paid and issued with state (migrations m032 and m037).
    return str(item.get("state") or "").strip().lower() or "unknown"


def activity():
    mint_rows = db_query(
        "SELECT created_time, amount, unit, state "
        "FROM mint_quotes ORDER BY CAST(created_time AS INTEGER) DESC LIMIT 10"
    )
    melt_rows = db_query(
        "SELECT created_time, amount, unit, state "
        "FROM melt_quotes ORDER BY CAST(created_time AS INTEGER) DESC LIMIT 10"
    )
    rows = []
    for kind, source in (("mint", mint_rows), ("melt", melt_rows)):
        for item in source:
            rows.append(
                {
                    "kind": kind,
                    "at": to_int(item.get("created_time")) or None,
                    "amount": to_int(item.get("amount")),
                    "unit": str(item.get("unit") or "sat"),
                    "state": quote_state(item),
                }
            )
    rows.sort(key=lambda entry: entry["at"] or 0, reverse=True)
    since = int(time.time()) - 86400
    totals = {}
    for kind, table in (("mint", "mint_quotes"), ("melt", "melt_quotes")):
        summary = db_query(
            "SELECT COUNT(*) AS count, "
            "COALESCE(SUM(CASE WHEN unit = 'sat' THEN amount ELSE 0 END), 0) AS sat "
            "FROM " + table + " WHERE CAST(created_time AS INTEGER) >= ?",
            (since,),
        )[0]
        totals[kind] = {
            "count": to_int(summary.get("count")),
            "sat": to_int(summary.get("sat")),
        }
    return {"rows": rows[:10], "last24h": totals}


def keysets():
    rows = db_query(
        "SELECT id, unit, input_fee_ppk, balance, valid_from, valid_to "
        "FROM keysets ORDER BY id"
    )
    result = []
    outstanding = 0
    for item in rows:
        unit = str(item.get("unit") or "sat") or "sat"
        balance = to_int(item.get("balance"))
        if unit == "sat":
            outstanding += balance
        result.append(
            {
                "id": redact(str(item.get("id") or ""))[:64],
                "unit": unit,
                "fee_ppk": to_int(item.get("input_fee_ppk")),
                "balance": balance,
                "valid_from": to_int(item.get("valid_from")) or None,
                "valid_to": to_int(item.get("valid_to")) or None,
            }
        )
    return {"rows": result, "outstanding": outstanding, "max_balance": MAX_BALANCE}


def log_tail():
    try:
        size = os.path.getsize(LOG_FILE)
        with open(LOG_FILE, "rb") as handle:
            if size > LOG_TAIL_BYTES:
                handle.seek(size - LOG_TAIL_BYTES)
            text = handle.read(LOG_TAIL_BYTES).decode("utf-8", "replace")
    except OSError:
        return {"lines": []}
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    return {"lines": [redact(line[:MAX_LINE]) for line in lines[-LOG_TAIL_LINES:]]}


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
    # Read-only observability. A failure here must never take the healthcheck
    # down with it, so every section degrades to an error string instead.
    for key, func in (("activity", activity), ("keysets", keysets), ("log", log_tail)):
        try:
            result[key] = func()
        except Exception as exc:
            result[key] = {"error": f"{type(exc).__name__}: {str(exc)[:120]}"}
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
/* cashu.space tokens: paper, hairline rules, ink text, a dark nav strip and a
   dark mono pane. Fonts stay on the system stack because the site's GT
   Standard is a trial webfont that must not be shipped. */
:root{color-scheme:light;--paper:#fff;--band:#fafafa;--chalk:#f4f4f5;--hair:#e4e4e7;
  --faint:#a1a1aa;--muted:#71717a;--body:#3f3f46;--ink:#18181b;--ink-hover:#27272a;
  --on-ink:#fff;--signal:#1b9d55;--warn:#b45309;--bad:#b91c1c}
*{box-sizing:border-box}
html,body{background:var(--band);color:var(--ink)}
body{margin:0;font-family:"Helvetica Neue",Helvetica,Arial,system-ui,-apple-system,sans-serif;
  font-size:.95rem;line-height:1.5;-webkit-font-smoothing:antialiased}
.mono,code,.nav-tag,.note,.banner,.card h2,.foot{font-family:ui-monospace,"SF Mono",Menlo,Consolas,monospace}
.nav{background:var(--ink);color:var(--on-ink)}
.nav-inner{max-width:56rem;margin:0 auto;padding:0 1.5rem;height:56px;display:flex;align-items:center;gap:.7rem}
.nav-logo{width:28px;height:28px;border-radius:6px;display:block}
.nav-word{font-size:1.05rem;font-weight:600;letter-spacing:-.01em}
.nav-rule{width:1px;height:18px;background:#ffffff38;margin:0 .3rem}
.nav-tag{margin-left:auto;font-size:.65rem;letter-spacing:.16em;text-transform:uppercase;color:#ffffffa8}
.shell{max-width:56rem;margin:0 auto;padding:2.5rem 1.5rem 1.5rem}
.shell>*+*{margin-top:1rem}
.hero{margin:0 0 1.75rem}
h1{font-size:clamp(1.7rem,3.4vw,2.4rem);line-height:1.1;letter-spacing:-.025em;font-weight:600;margin:0 0 .6rem}
.deck{color:var(--body);max-width:62ch;margin:0 0 .9rem}
.note{margin:0;font-size:.68rem;letter-spacing:.12em;text-transform:uppercase;color:var(--muted)}
.banner{display:flex;align-items:center;gap:.6rem;border:1px solid var(--hair);background:var(--paper);
  padding:.8rem 1rem;font-size:.72rem;letter-spacing:.08em;text-transform:uppercase;color:var(--body)}
.banner::before{content:"";width:.5rem;height:.5rem;border-radius:50%;background:var(--faint);flex:none}
.banner.ok::before{background:var(--signal)}
.banner.warn::before{background:var(--warn)}
.banner.bad::before{background:var(--bad)}
.banner.ok{color:var(--ink)}
.banner.warn{color:var(--warn)}
.banner.bad{color:var(--bad)}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(16rem,1fr));gap:1rem}
.card{background:var(--paper);border:1px solid var(--hair);padding:1.1rem 1.15rem}
.card h2{margin:0 0 .8rem;font-size:.66rem;font-weight:500;letter-spacing:.14em;text-transform:uppercase;color:var(--muted)}
.row{display:flex;justify-content:space-between;gap:1rem;padding:.45rem 0;font-size:.86rem}
.row+.row{border-top:1px solid var(--chalk)}
.row>span:first-child{color:var(--muted);flex:none}
.row>span:last-child{text-align:right;overflow-wrap:anywhere;font-variant-numeric:tabular-nums}
.ok{color:var(--signal)}.warn{color:var(--warn)}.bad{color:var(--bad)}
.muted{color:var(--muted);font-size:.82rem;margin:.4rem 0 0}
.connect{display:flex;gap:1.5rem;align-items:flex-start;flex-wrap:wrap}
.connect .qr{background:#fff;border:1px solid var(--hair);padding:10px;line-height:0}
.connect .qr canvas{display:block;width:180px;height:180px}
.connect .addr{flex:1 1 16rem;min-width:0}
.connect .addr .label{color:var(--muted);font-size:.66rem;letter-spacing:.14em;text-transform:uppercase;margin-bottom:.45rem}
.addr-text{display:block;font-family:ui-monospace,"SF Mono",Menlo,Consolas,monospace;font-size:.78rem;
  line-height:1.5;overflow-wrap:anywhere;word-break:break-all;white-space:normal;color:var(--ink);
  background:var(--chalk);border:1px solid var(--hair);padding:.6rem .7rem}
.actions{display:flex;gap:.5rem;margin-top:.65rem;flex-wrap:wrap}
button.copy{font:inherit;font-size:.76rem;letter-spacing:.02em;color:var(--on-ink);background:var(--ink);
  border:1px solid var(--ink);padding:.45rem .75rem;cursor:pointer}
button.copy:hover{background:var(--ink-hover);border-color:var(--ink-hover)}
.row button.copy{flex:none;margin-left:.5rem;font-size:.7rem;padding:.25rem .55rem}
.row .npub{font-family:ui-monospace,monospace;overflow-wrap:anywhere;word-break:break-all;text-align:right}
.log{font-family:ui-monospace,"SF Mono",Menlo,Consolas,monospace;font-size:.74rem;line-height:1.6;
  max-height:16rem;overflow:auto;white-space:pre-wrap;overflow-wrap:anywhere;background:var(--ink);
  color:var(--on-ink);padding:.75rem .85rem}
.log div{padding:.08rem 0}
.foot{max-width:56rem;margin:0 auto;padding:1rem 1.5rem 2.5rem;display:flex;justify-content:space-between;
  gap:1rem;flex-wrap:wrap;font-size:.66rem;letter-spacing:.12em;text-transform:uppercase;color:var(--muted);
  border-top:1px solid var(--hair)}
</style>
</head>
<body>
<header class="nav">
  <div class="nav-inner">
    <img class="nav-logo" src="/cashu-logo.png" width="28" height="28" alt="">
    <span class="nav-word">Cashu</span>
    <span class="nav-rule"></span>
    <span class="nav-tag">mint status</span>
  </div>
</header>
<main class="shell">
  <section class="hero">
    <h1 id="title">NutShell Mint</h1>
    <p class="deck">This is your mint's address for wallets, with its live Lightning status. The Cashu API is public; this page is behind the Umbrel login.</p>
    <p class="note">Cashu - Chaumian ecash for bitcoin</p>
  </section>
  <div id="banner" class="banner">Checking...</div>
  <div class="card">
    <h2>Wallet connection</h2>
    <div id="connect" class="connect"></div>
  </div>
  <div class="grid">
    <div class="card"><h2>Mint</h2><div id="mint"></div></div>
    <div class="card"><h2>LND backend</h2><div id="lnd"></div></div>
  </div>
  <div class="grid">
    <div class="card"><h2>Recent activity</h2><div id="activity"></div></div>
    <div class="card"><h2>Keysets</h2><div id="keysets"></div></div>
  </div>
  <div class="card"><h2>Warnings and errors</h2><div id="log"></div></div>
</main>
<footer class="foot">
  <span>This page is behind the Umbrel login</span>
  <span>The Cashu API is public</span>
</footer>
<script src="/qr.js"></script>
<script>
const el = (id) => document.getElementById(id);
// The Cashu mark, drawn in the QR centre and shown in the nav. Same origin, so
// the page keeps default-src 'self' and needs no network access.
const LOGO = new Image();
LOGO.addEventListener('load', () => refresh());
LOGO.src = '/cashu-logo.png';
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
function roundRect(ctx, x, y, w, h, r) {
  const rr = Math.min(r, w / 2, h / 2);
  ctx.beginPath();
  ctx.moveTo(x + rr, y);
  ctx.arcTo(x + w, y, x + w, y + h, rr);
  ctx.arcTo(x + w, y + h, x, y + h, rr);
  ctx.arcTo(x, y + h, x, y, rr);
  ctx.arcTo(x, y, x + w, y, rr);
  ctx.closePath();
}
function drawQR(text, logo) {
  if (typeof QRCode === 'undefined') return null;
  const qr = new QRCode(0, 2);           // 0 = auto type, 2 = error correction H
  qr.addData(text); qr.make();
  const canvas = document.createElement('canvas');
  const size = 360, cell = size / qr.moduleCount;   // 2x for crisp rendering
  canvas.width = size; canvas.height = size;
  canvas.setAttribute('aria-label', 'QR code for the mint URL');
  const ctx = canvas.getContext('2d');
  ctx.fillStyle = '#ffffff'; ctx.fillRect(0, 0, size, size);
  ctx.fillStyle = '#000000';
  for (let r = 0; r < qr.moduleCount; r++)
    for (let c = 0; c < qr.moduleCount; c++)
      if (qr.getModule(r, c)) ctx.fillRect(c * cell, r * cell, cell + 0.5, cell + 0.5);
  // Level H tolerates roughly 30% damage; the pad below covers about 11% of the
  // area, so the logotype sits inside the correction budget. A wallet scan is
  // the real proof, so keep the pad small rather than pretty.
  if (logo && logo.complete && logo.naturalWidth) {
    const pad = Math.round(size * 0.34), inner = Math.round(size * 0.28);
    const px = Math.round((size - pad) / 2), ix = Math.round((size - inner) / 2);
    ctx.fillStyle = '#ffffff';
    roundRect(ctx, px, px, pad, pad, Math.round(size * 0.02)); ctx.fill();
    ctx.save();
    roundRect(ctx, ix, ix, inner, inner, Math.round(size * 0.02)); ctx.clip();
    ctx.drawImage(logo, ix, ix, inner, inner);
    ctx.restore();
  }
  return canvas;
}
function timeText(sec) {
  if (!sec) return '-';
  try { return new Date(sec * 1000).toLocaleString(); } catch (e) { return String(sec); }
}
function renderActivity(a) {
  const box = el('activity'); box.replaceChildren();
  if (!a || a.error) { box.append(row('Error', (a && a.error) || 'unavailable', 'bad')); return; }
  const t = a.last24h || {}; const m = t.mint || {}; const l = t.melt || {};
  box.append(row('Mints (24 h)', Number(m.count || 0) + ' - ' + Number(m.sat || 0).toLocaleString() + ' sat'));
  box.append(row('Melts (24 h)', Number(l.count || 0) + ' - ' + Number(l.sat || 0).toLocaleString() + ' sat'));
  const rows = a.rows || [];
  if (!rows.length) { const p = document.createElement('p'); p.className = 'muted'; p.textContent = 'No quotes yet.'; box.append(p); return; }
  for (const r of rows) {
    box.append(row(r.kind + ' - ' + timeText(r.at), Number(r.amount || 0).toLocaleString() + ' ' + (r.unit || 'sat') + ' - ' + (r.state || '')));
  }
}
function renderKeysets(k) {
  const box = el('keysets'); box.replaceChildren();
  if (!k || k.error) { box.append(row('Error', (k && k.error) || 'unavailable', 'bad')); return; }
  const out = Number(k.outstanding || 0);
  const cap = k.max_balance ? Number(k.max_balance) : 0;
  box.append(row('Outstanding', out.toLocaleString() + ' sat', cap && out > cap ? 'warn' : ''));
  box.append(row('Balance cap', cap ? cap.toLocaleString() + ' sat' : 'not set'));
  const rows = k.rows || [];
  if (!rows.length) { const p = document.createElement('p'); p.className = 'muted'; p.textContent = 'No keyset yet.'; box.append(p); return; }
  for (const r of rows) {
    box.append(row('Keyset ' + String(r.id || '').slice(0, 8), (r.unit || 'sat') + ' - ' + Number(r.balance || 0).toLocaleString() + ' sat - ' + Number(r.fee_ppk || 0) + ' ppk'));
  }
}
function renderLog(l) {
  const box = el('log'); box.replaceChildren();
  if (!l || l.error) { box.append(row('Error', (l && l.error) || 'unavailable', 'bad')); return; }
  const lines = l.lines || [];
  if (!lines.length) { const p = document.createElement('p'); p.className = 'muted'; p.textContent = 'No warnings or errors recorded.'; box.append(p); return; }
  const pre = document.createElement('div'); pre.className = 'log';
  for (const line of lines) { const d = document.createElement('div'); d.textContent = line; pre.append(d); }
  box.append(pre);
}
function renderConnection(onion) {
  const box = el('connect'); box.replaceChildren();

  if (!onion) {
    const p = document.createElement('p'); p.className = 'muted';
    p.textContent = 'The onion address is not available yet. It appears after the app has started once.';
    box.append(p); return;
  }
  // Wallets need a URL, not a bare host name. The status API already returns
  // the full http:// address, so it is used as it arrives: prefixing it again
  // produced http://http://<onion> and made the QR unusable (0.22.1-9).
  const mintUrl = onion;
  const qrw = document.createElement('div'); qrw.className = 'qr';
  const canvas = drawQR(mintUrl, LOGO);
  if (canvas) qrw.append(canvas);
  const addr = document.createElement('div'); addr.className = 'addr';
  const label = document.createElement('div'); label.className = 'label'; label.textContent = 'Mint URL - Tor';
  const text = document.createElement('code'); text.className = 'addr-text'; text.textContent = mintUrl;
  const actions = document.createElement('div'); actions.className = 'actions';
  const copy = document.createElement('button'); copy.className = 'copy'; copy.type = 'button';
  copy.textContent = 'Copy mint URL';
  copy.addEventListener('click', () => copyText(mintUrl, copy, 'Copy mint URL'));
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
    el('banner').className = 'banner ' + (d.ready ? 'ok' : 'warn');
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
    renderActivity(d.activity); renderKeysets(d.keysets); renderLog(d.log);
  } catch (e) {
    el('banner').textContent = 'Status request failed.'; el('banner').className = 'banner bad';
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

    def _send_logo(self):
        # The Cashu mark, vendored in hooks/ and mounted read-only. Bounded so a
        # replaced file cannot make the status container serve something large.
        try:
            with open(LOGO_FILE, "rb") as handle:
                body = handle.read(65537)
        except OSError:
            self._send(404, b"Not found", "text/plain")
            return
        if len(body) > 65536 or not body.startswith(b"\x89PNG\r\n\x1a\n"):
            self._send(404, b"Not found", "text/plain")
            return
        self._send(200, body, "image/png", cache="public, max-age=3600")

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path == "/api/status":
            body = json.dumps(payload(), sort_keys=True).encode()
            self._send(200, body, "application/json")
        elif path == "/qr.js":
            self._send_qr_js()
        elif path == "/cashu-logo.png":
            self._send_logo()
        elif path == "/status" or path == "/":
            self._send(200, PAGE.encode(), "text/html; charset=utf-8")
        else:
            self._send(404, b"Not found", "text/plain")

    def log_message(self, fmt, *args):
        pass


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
