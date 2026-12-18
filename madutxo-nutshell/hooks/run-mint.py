#!/usr/bin/env python3
"""Start NutShell with sanitised settings and a bounded warning/error log.

Two things must happen before `cashu.mint` imports its settings:

* A saved App Setting that was cleared arrives as an empty string, and pydantic
  rejects "" for an int or a bool while loguru rejects an unknown level. Any of
  those would stop the mint and leave it restart-looping. Unusable values are
  replaced with the default declared in umbrel-app.yml, with a warning.
* NutShell logs to stderr only. The launcher records warnings, errors and any
  unstructured traceback in /data/logs/mint.log, rotated at 1 MiB, so the
  landing page can show recent failures. Everything still goes to stderr, so
  `docker logs` is unchanged.
* Umbrel copies the app data while the mint may be writing. A background thread
  takes a consistent SQLite snapshot of the mint and auth databases every five
  minutes into /data/backup, so a restore does not depend on the live files
  being copied at a quiet moment.

INFO and DEBUG lines are not written to the file: the file lives in the app
data volume that Umbrel backs up, so it must not accumulate request detail.
The launcher also forwards SIGTERM/SIGINT to the mint and exits with its code,
so `docker stop` and `restart: on-failure` behave as before.
"""

import json
import os
import re
import signal
import sqlite3
import subprocess
import sys
import threading
import time

LOG_DIR = "/data/logs"
LOG_FILE = os.path.join(LOG_DIR, "mint.log")
LOG_MAX_BYTES = 1024 * 1024
MAX_LINE = 400
KEEP_LEVELS = ("WARNING", "ERROR", "CRITICAL")
LOG_LEVELS = ("TRACE", "DEBUG", "INFO", "SUCCESS", "WARNING", "ERROR", "CRITICAL")

# MUTXO-NS-10: a consistent SQLite copy for host backups. Five minutes is short
# enough to bound what a restore can lose and long enough to stay out of the
# mint's way; two copies per database are kept. The temp directory is excluded
# from Umbrel's backup (umbrel-app.yml backupIgnore), so a copy in progress is
# never backed up.
BACKUP_DIR = "/data/backup"
BACKUP_TMP = os.path.join(BACKUP_DIR, ".tmp")
SNAPSHOT_INTERVAL = 300
SNAPSHOT_KEEP = 2
SNAPSHOT_DELAY = 30
DATABASES = (("mint", "MINT_DATABASE"), ("auth", "MINT_AUTH_DATABASE"))

# The declared defaults in umbrel-app.yml, repeated here because a value that
# was saved and then cleared arrives as an empty string, which the compose
# fallback cannot reach: Umbrel merges its saved override after interpolation.
# scripts/lint.sh checks these literals against the manifest.
TEXT_DEFAULTS = {
    "MINT_INFO_NAME": "NutShell Mint",
    "MINT_INFO_DESCRIPTION": "A Cashu mint on your Umbrel Lightning node.",
}
NUMBER_DEFAULTS = {
    "MINT_MAX_MINT_BOLT11_SAT": "10000",
    "MINT_MAX_MELT_BOLT11_SAT": "10000",
    "MINT_MAX_BALANCE": "100000",
    "MINT_INPUT_FEE_PPK": "100",
    "MINT_GLOBAL_RATE_LIMIT_PER_MINUTE": "600",
    "MINT_TRANSACTION_RATE_LIMIT_PER_MINUTE": "120",
}
BOOL_DEFAULTS = {
    "MINT_RATE_LIMIT": "true",
    "MINT_WATCHDOG_ENABLED": "false",
    "MINT_WATCHDOG_IGNORE_MISMATCH": "false",
}

LEVEL_RE = re.compile(r"\|\s*(TRACE|DEBUG|INFO|SUCCESS|WARNING|ERROR|CRITICAL)\s*\|")
ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")

# Launcher warnings are produced before the log file can be opened, so they are
# held here and copied into it once it exists.
PENDING = []


def warn(message):
    sys.stderr.write("mint: " + message + "\n")
    sys.stderr.flush()
    PENDING.append(message)


def sanitise_contact(env):
    raw = env.get("MINT_INFO_CONTACT") or "[]"
    try:
        value = json.loads(raw)
        valid = isinstance(value, list) and all(
            isinstance(pair, list)
            and len(pair) == 2
            and all(isinstance(field, str) and field.strip() for field in pair)
            for pair in value
        )
    except Exception:
        valid = False
    if not valid:
        warn("MINT_INFO_CONTACT is empty or malformed; publishing no contact")
        env["MINT_INFO_CONTACT"] = "[]"
    else:
        env["MINT_INFO_CONTACT"] = json.dumps(value)


def sanitise_text(env):
    for name, default in TEXT_DEFAULTS.items():
        if not (env.get(name) or "").strip():
            if env.get(name) is not None:
                warn(name + " is empty; using " + default)
            env[name] = default


def sanitise_numbers(env):
    for name, default in NUMBER_DEFAULTS.items():
        raw = (env.get(name) or "").strip()
        if not raw.isdigit():
            if raw:
                warn(name + " is not a whole number; using " + default)
            env[name] = default
        else:
            env[name] = str(int(raw))


def sanitise_bools(env):
    for name, default in BOOL_DEFAULTS.items():
        raw = (env.get(name) or "").strip().lower()
        if raw in ("true", "1", "yes", "on"):
            env[name] = "true"
        elif raw in ("false", "0", "no", "off"):
            env[name] = "false"
        else:
            if raw:
                warn(name + " is not a boolean; using " + default)
            env[name] = default


def sanitise_log_level(env):
    raw = (env.get("LOG_LEVEL") or "").strip().upper()
    if raw not in LOG_LEVELS:
        warn("LOG_LEVEL " + (raw or "<empty>") + " is not a log level; using INFO")
        raw = "INFO"
    env["LOG_LEVEL"] = raw


def sanitise(env):
    sanitise_text(env)
    sanitise_contact(env)
    sanitise_numbers(env)
    sanitise_bools(env)
    sanitise_log_level(env)
    warn(
        "settings: mint_cap={0} melt_cap={1} balance_cap={2} log_level={3}".format(
            env["MINT_MAX_MINT_BOLT11_SAT"],
            env["MINT_MAX_MELT_BOLT11_SAT"],
            env["MINT_MAX_BALANCE"],
            env["LOG_LEVEL"],
        )
    )


class LogFile:
    """Append to one file, renaming it once when it passes the size bound."""

    def __init__(self, path, limit):
        self.path = path
        self.limit = limit
        self.handle = None
        self.size = 0
        self.lock = threading.Lock()
        try:
            os.makedirs(LOG_DIR, mode=0o700, exist_ok=True)
            self._open()
        except OSError as exc:
            warn("cannot open " + path + " (" + type(exc).__name__ + "); no log file")

    def _open(self):
        fd = os.open(self.path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        self.handle = os.fdopen(fd, "ab", buffering=0)
        self.size = os.fstat(fd).st_size

    def _rotate(self):
        try:
            self.handle.close()
        except OSError:
            pass
        try:
            os.replace(self.path, self.path + ".1")
        except OSError:
            pass
        self._open()

    def write(self, line):
        data = (line + "\n").encode("utf-8", "replace")
        with self.lock:
            if self.handle is None:
                return
            try:
                if self.size + len(data) > self.limit:
                    self._rotate()
                self.handle.write(data)
                self.size += len(data)
            except OSError as exc:
                warn("log write failed (" + type(exc).__name__ + "); continuing")
                self.handle = None


def snapshot_database(name, directory, stamp):
    """Copy one live SQLite database into BACKUP_DIR consistently.

    `Connection.backup` reads through a transaction, so the destination is a
    valid database even while the mint writes. A plain copy of the live file and
    its -wal is not. The copy is checked, renamed into place and only then
    counts as a snapshot; on failure the previous snapshot stays usable.
    """
    source = os.path.join(directory, name + ".sqlite3")
    if not os.path.isfile(source):
        return False
    os.makedirs(BACKUP_TMP, mode=0o700, exist_ok=True)
    target = os.path.join(BACKUP_TMP, "%s-%s.sqlite3" % (name, stamp))
    final = os.path.join(BACKUP_DIR, "%s-%s.sqlite3" % (name, stamp))
    src = dst = None
    try:
        src = sqlite3.connect("file:%s?mode=ro" % source, uri=True, timeout=5.0)
        dst = sqlite3.connect(target)
        src.backup(dst)
        check = dst.execute("PRAGMA integrity_check").fetchone()
        dst.close()
        dst = None
        if not check or check[0] != "ok":
            raise sqlite3.DatabaseError("integrity_check did not return ok")
        os.chmod(target, 0o600)
        os.replace(target, final)
    finally:
        if dst is not None:
            dst.close()
        if src is not None:
            src.close()
    # Keep the newest copies. The temp directory is excluded from host backups,
    # so only complete files are ever copied.
    prefix = name + "-"
    copies = sorted(
        entry
        for entry in os.listdir(BACKUP_DIR)
        if entry.startswith(prefix) and entry.endswith(".sqlite3")
    )
    for entry in copies[:-SNAPSHOT_KEEP]:
        try:
            os.unlink(os.path.join(BACKUP_DIR, entry))
        except OSError:
            pass
    return True


def snapshot_once():
    stamp = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())
    for name, variable in DATABASES:
        directory = (os.environ.get(variable) or "").strip()
        if directory:
            snapshot_database(name, directory, stamp)


def snapshot_loop(log):
    time.sleep(SNAPSHOT_DELAY)
    while True:
        try:
            snapshot_once()
        except Exception as exc:
            log.write(
                "mint: snapshot failed (%s); keeping the previous copy"
                % type(exc).__name__
            )
        time.sleep(SNAPSHOT_INTERVAL)


def main():
    env = dict(os.environ)
    sanitise(env)

    log = LogFile(LOG_FILE, LOG_MAX_BYTES)
    while PENDING:
        log.write("mint: " + PENDING.pop(0))

    threading.Thread(
        target=snapshot_loop, args=(log,), name="snapshot", daemon=True
    ).start()

    proc = subprocess.Popen(
        [sys.executable, "-m", "cashu.mint"],
        cwd="/app",
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )

    def forward(signum, _frame):
        if proc.poll() is None:
            try:
                proc.send_signal(signum)
            except ProcessLookupError:
                pass

    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, forward)

    try:
        for raw in proc.stdout or []:
            line = ANSI_RE.sub("", raw.decode("utf-8", "replace")).rstrip("\r\n")
            sys.stderr.write(line + "\n")
            sys.stderr.flush()
            level = LEVEL_RE.search(line)
            if level is None or level.group(1) in KEEP_LEVELS:
                log.write(line[:MAX_LINE])
    finally:
        code = proc.wait()

    return code if code >= 0 else 128 - code


if __name__ == "__main__":
    sys.exit(main())
