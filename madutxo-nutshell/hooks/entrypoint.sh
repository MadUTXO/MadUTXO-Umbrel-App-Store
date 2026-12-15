#!/bin/sh
set -eu

DATA_DIR="/data"
ENV_DIR="${DATA_DIR}/.cashu"
ENV_FILE="${ENV_DIR}/.env"

mkdir -p "${ENV_DIR}" "${DATA_DIR}/mint"
chmod 700 "${ENV_DIR}"

# Generate the mint mnemonic once and keep it out of the container environment.
# Nutshell loads .env from $HOME/.cashu when there is no .env in /app.
if [ ! -s "${ENV_FILE}" ]; then
  mnemonic="$(python -c 'from mnemonic import Mnemonic; print(Mnemonic("english").generate(256))')"
  umask 077
  printf 'MINT_MNEMONIC="%s"\n' "$mnemonic" > "$ENV_FILE"
  chmod 600 "$ENV_FILE"
fi

if [ -s "${DATA_DIR}/onion" ]; then
  onion="$(head -c 256 "${DATA_DIR}/onion" | tr -d '[:space:]')"
  case "$onion" in
    *.onion) export MINT_INFO_URLS="[\"http://${onion}\"]" ;;
  esac
fi

# Nutshell parses MINT_INFO_CONTACT as JSON at startup, so an empty or mistyped
# value in App Settings would stop the mint. Normalise it to a valid NUT-06
# list and fall back to no contact instead of refusing to start.
MINT_INFO_CONTACT="$(python - <<'PY'
import json
import os
import sys

raw = os.environ.get("MINT_INFO_CONTACT") or "[]"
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
    print(
        "mint: MINT_INFO_CONTACT is empty or malformed; publishing no contact",
        file=sys.stderr,
    )
    print("[]")
else:
    print(json.dumps(value))
PY
)"
export MINT_INFO_CONTACT

cd /app
exec python -m cashu.mint
