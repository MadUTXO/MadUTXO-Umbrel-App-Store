#!/bin/sh
set -eu

i=0
until lncli \
  --network="${APP_BITCOIN_NETWORK}" \
  --rpcserver="${DEVICE_DOMAIN_NAME}:${APP_LIGHTNING_NODE_GRPC_PORT}" \
  --tlscertpath=/lnd/tls.cert \
  --macaroonpath="/lnd/data/chain/bitcoin/${APP_BITCOIN_NETWORK}/admin.macaroon" \
  getinfo >/dev/null 2>&1; do
  i=$((i + 1))
  if [ "$i" -ge 60 ]; then
    echo "macaroon bakery: LND not ready" >&2
    exit 1
  fi
  sleep 1
done

# Readiness gate: a fresh mint is useless if LND cannot receive or pay. This is
# deliberately not the upstream watchdog: the Umbrel Lightning node is shared,
# so a balance mismatch there would stop a healthy mint. These checks only
# require a synced node with at least one active channel and enough inbound
# liquidity for one quote at the configured minimum.
INFO="$(lncli \
  --network="${APP_BITCOIN_NETWORK}" \
  --rpcserver="${DEVICE_DOMAIN_NAME}:${APP_LIGHTNING_NODE_GRPC_PORT}" \
  --tlscertpath=/lnd/tls.cert \
  --macaroonpath="/lnd/data/chain/bitcoin/${APP_BITCOIN_NETWORK}/admin.macaroon" \
  getinfo 2>/dev/null)"

if ! printf '%s' "$INFO" | tr ',' '\n' | grep -q '"synced_to_chain"[[:space:]]*:[[:space:]]*true'; then
  echo "macaroon bakery: LND is not synced to chain" >&2
  exit 1
fi

ACTIVE="$(lncli \
  --network="${APP_BITCOIN_NETWORK}" \
  --rpcserver="${DEVICE_DOMAIN_NAME}:${APP_LIGHTNING_NODE_GRPC_PORT}" \
  --tlscertpath=/lnd/tls.cert \
  --macaroonpath="/lnd/data/chain/bitcoin/${APP_BITCOIN_NETWORK}/admin.macaroon" \
  listchannels 2>/dev/null | grep -c '"active"[[:space:]]*:[[:space:]]*true' || true)"
if [ "${ACTIVE:-0}" -lt 1 ]; then
  echo "macaroon bakery: LND has no active channel" >&2
  exit 1
fi

# NS-14: `lncli channelbalance` prints indented JSON and `remote_balance` is an
# Amount message, so the sat figure sits on its own line under "sat" and the key
# line carries no number. Match the whitespace-stripped JSON, and treat an
# unreadable balance as a hard error: the previous parse silently read 0 on
# every box and held the mint at 99% forever, whatever the node held.
BALANCE_JSON="$(lncli \
  --network="${APP_BITCOIN_NETWORK}" \
  --rpcserver="${DEVICE_DOMAIN_NAME}:${APP_LIGHTNING_NODE_GRPC_PORT}" \
  --tlscertpath=/lnd/tls.cert \
  --macaroonpath="/lnd/data/chain/bitcoin/${APP_BITCOIN_NETWORK}/admin.macaroon" \
  channelbalance 2>/dev/null)"
INBOUND="$(printf '%s' "$BALANCE_JSON" | tr -d ' \t\r\n' \
  | sed -n 's/.*"remote_balance":{"sat":"\([0-9][0-9]*\)".*/\1/p')"
if [ -z "$INBOUND" ]; then
  # Older lncli layouts carry a scalar where the object now sits.
  INBOUND="$(printf '%s' "$BALANCE_JSON" | tr -d ' \t\r\n' \
    | sed -n 's/.*"remote_balance":"\([0-9][0-9]*\)".*/\1/p')"
fi
if [ -z "$INBOUND" ]; then
  echo "macaroon bakery: could not read LND inbound liquidity" >&2
  exit 1
fi
MIN_INBOUND="${MINT_MIN_INBOUND_SAT:-10000}"
if [ "$INBOUND" -lt "$MIN_INBOUND" ]; then
  echo "macaroon bakery: LND inbound liquidity ${INBOUND} sat is below ${MIN_INBOUND} sat" >&2
  exit 1
fi

lncli \
  --network="${APP_BITCOIN_NETWORK}" \
  --rpcserver="${DEVICE_DOMAIN_NAME}:${APP_LIGHTNING_NODE_GRPC_PORT}" \
  --tlscertpath=/lnd/tls.cert \
  --macaroonpath="/lnd/data/chain/bitcoin/${APP_BITCOIN_NETWORK}/admin.macaroon" \
  bakemacaroon invoices:read invoices:write offchain:read offchain:write info:read \
  --save_to /data/mint.macaroon
chmod 600 /data/mint.macaroon
