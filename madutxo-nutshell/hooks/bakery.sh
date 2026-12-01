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

lncli \
  --network="${APP_BITCOIN_NETWORK}" \
  --rpcserver="${DEVICE_DOMAIN_NAME}:${APP_LIGHTNING_NODE_GRPC_PORT}" \
  --tlscertpath=/lnd/tls.cert \
  --macaroonpath="/lnd/data/chain/bitcoin/${APP_BITCOIN_NETWORK}/admin.macaroon" \
  bakemacaroon invoices:read invoices:write offchain:read offchain:write info:read \
  --save_to /data/mint.macaroon
chmod 600 /data/mint.macaroon
