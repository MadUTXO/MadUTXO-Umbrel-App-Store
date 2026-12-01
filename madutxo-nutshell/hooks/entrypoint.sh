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

cd /app
exec python -m cashu.mint
