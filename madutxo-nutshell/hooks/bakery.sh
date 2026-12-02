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

INBOUND="$(lncli \
  --network="${APP_BITCOIN_NETWORK}" \
  --rpcserver="${DEVICE_DOMAIN_NAME}:${APP_LIGHTNING_NODE_GRPC_PORT}" \
  --tlscertpath=/lnd/tls.cert \
  --macaroonpath="/lnd/data/chain/bitcoin/${APP_BITCOIN_NETWORK}/admin.macaroon" \
  channelbalance 2>/dev/null | tr ',' '\n' \
  | grep '"remote_balance"' \
  | sed -n 's/.*"\([0-9][0-9]*\)".*/\1/p' | head -n1)"
INBOUND="${INBOUND:-0}"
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
