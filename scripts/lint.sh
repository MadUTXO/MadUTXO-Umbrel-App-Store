#!/bin/sh
set -e
ROOT="${LINT_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
COMPOSE="$ROOT/madutxo-liquid-electrs/docker-compose.yml"
INDEX="$ROOT/madutxo-liquid-electrs/web/index.html"
# Umbrel silently drops every app whose id does not start with the store id
# (app-repository.ts: `app.id.startsWith(meta.id)`), so an unprefixed id makes
# the package vanish from the dashboard with no error.
STORE_ID="$(sed -n 's/^id:[[:space:]]*"\?\([^"]*\)"\?[[:space:]]*$/\1/p' "$ROOT/umbrel-app-store.yml")"
if [ -z "$STORE_ID" ]; then
  echo "FAIL: cannot read the store id from umbrel-app-store.yml"
  exit 1
fi
for _app_yml in "$ROOT"/madutxo-*/umbrel-app.yml; do
  _app_id="$(sed -n 's/^id:[[:space:]]*//p' "$_app_yml")"
  case "$_app_id" in
    "${STORE_ID}-"*) ;;
    *)
      echo "FAIL: $(basename "$(dirname "$_app_yml")") id '${_app_id}' must start with '${STORE_ID}-'"
      exit 1
      ;;
  esac
done
echo "✓ app ids carry the store prefix"
sh "$ROOT/scripts/lint-manifest.sh"
echo "Lint: checking $COMPOSE..."
# Use yq if available for accurate checks, fallback to grep
HAS_YQ=0
if command -v yq >/dev/null 2>&1; then HAS_YQ=1; fi
if [ "$HAS_YQ" = 1 ]; then
  echo "Using yq for checks"
  # Check all images are digest-pinned
  if yq eval '.services[].image | select(. != null) | select(test("@sha256:")|not)' "$COMPOSE" | grep -v "null" | grep -q .; then
    echo "FAIL: Found unpinned image (missing @sha256:)"
    yq eval '.services[].image' "$COMPOSE"
    exit 1
  fi
  echo "✓ All images pinned (yq)"
  # Check no-new-privileges
  for svc in web electrs tor app_proxy; do
    if ! yq eval ".services.$svc.security_opt[] | select(. == \"no-new-privileges:true\")" "$COMPOSE" | grep -q "no-new-privileges"; then
      echo "FAIL: $svc missing no-new-privileges (yq)"
      exit 1
    fi
  done
  echo "✓ no-new-privileges present (yq)"
else
  echo "yq not available, using grep fallback"
  if grep -E "image:.*:[^ ]+" "$COMPOSE" | grep -v "@sha256:" | grep -v "^#"; then
    echo "FAIL: Found unpinned image (missing @sha256:)"
    exit 1
  fi
  echo "✓ All images pinned"
  for svc in web electrs tor app_proxy; do
    if ! grep -A30 "  $svc:" "$COMPOSE" | grep -q "no-new-privileges:true"; then echo "FAIL: $svc missing no-new-privileges"; exit 1; fi
  done
  echo "✓ no-new-privileges present"
fi
if grep -q "privileged: true" "$COMPOSE"; then echo "FAIL: privileged: true found"; exit 1; fi
echo "✓ No privileged"
if grep -q "docker.sock" "$COMPOSE"; then echo "FAIL: docker.sock mount found"; exit 1; fi
echo "✓ No docker.sock"
if grep -q '"3000:3000"' "$COMPOSE"; then echo "FAIL: Host 3000 still exposed"; exit 1; fi
echo "✓ Host 3000 not exposed"
if grep -q '9130:9130' "$COMPOSE"; then echo "FAIL: 9130 host-exposed"; exit 1; fi
echo "✓ 9130 not host-exposed"
if grep -q '^  api_cors:' "$COMPOSE"; then echo "FAIL: dead api_cors service is still present"; exit 1; fi
echo "✓ no dead api_cors service"
if grep -q 'Access-Control-Allow-Origin \*' "$COMPOSE"; then echo "FAIL: wildcard CORS * found"; exit 1; fi
echo "✓ No wildcard CORS"
# Debug logging (-v) prints full REST URIs (address/scripthash/tx) and peer IPs.
ELECTRS_DEBUG=""
if [ "$HAS_YQ" = 1 ]; then
  ELECTRS_DEBUG="$(yq eval '.services.electrs.command[] | select(. == "-v")' "$COMPOSE" 2>/dev/null || true)"
elif grep -A80 '^  electrs:' "$COMPOSE" | grep -qE '^[[:space:]]*-[[:space:]]*-v[[:space:]]*$'; then
  ELECTRS_DEBUG="-v"
fi
if [ -n "$ELECTRS_DEBUG" ]; then
  echo "FAIL: electrs runs with -v (debug logging leaks wallet queries)"; exit 1
fi
echo "✓ electrs not in debug verbosity"
# Unbounded json-file logs grow without limit; every service must cap them.
if [ "$HAS_YQ" = 1 ]; then
  NO_ROTATION="$(yq eval '.services | to_entries | .[] | select(.value.logging.options["max-size"] == null) | .key' "$COMPOSE" 2>/dev/null | grep -v '^null$' || true)"
else
  NO_ROTATION=""
  for svc in $(grep -E '^  [a-z_]+:' "$COMPOSE" | sed 's/^ *//; s/:$//'); do
    if ! grep -A80 "^  $svc:" "$COMPOSE" | grep -q 'max-size:'; then
      NO_ROTATION="$NO_ROTATION $svc"
    fi
  done
fi
if [ -n "$NO_ROTATION" ]; then
  echo "FAIL: service(s) without log rotation: $(echo $NO_ROTATION)"
  exit 1
fi
echo "✓ log rotation configured"
# electrs must not run as root: the index is host-owned and handed over by
# hooks/pre-start, so the container never needs uid 0.
if [ "$HAS_YQ" = 1 ]; then
  ELECTRS_USER="$(yq eval '.services.electrs.user' "$COMPOSE" 2>/dev/null | tr -d '"' || true)"
else
  ELECTRS_USER="$(grep -A80 '^  electrs:' "$COMPOSE" | grep -m1 -E '^[[:space:]]+user:' | sed 's/.*user:[[:space:]]*//' | tr -d '"' | tr -d '[:space:]')"
fi
if [ "$ELECTRS_USER" != "1000:1000" ]; then
  echo "FAIL: electrs must run as 1000:1000"
  exit 1
fi
echo "✓ electrs runs as 1000:1000"
# The RPC credential must never appear in argv (world-readable via /proc).
# The entrypoint passes --daemon-dir and reads a 0600 cookie file instead.
ELECTRS_COOKIE=""
if [ "$HAS_YQ" = 1 ]; then
  ELECTRS_COOKIE="$(yq eval '.services.electrs.command[] | select(. == "--cookie")' "$COMPOSE" 2>/dev/null || true)"
elif grep -A80 '^  electrs:' "$COMPOSE" | grep -qE '^[[:space:]]*-[[:space:]]*--cookie[[:space:]]*$'; then
  ELECTRS_COOKIE="--cookie"
fi
if [ -n "$ELECTRS_COOKIE" ]; then
  echo "FAIL: electrs takes --cookie on the command line (argv is world-readable)"
  exit 1
fi
if grep -q 'exec gosu electrs electrs .*--cookie' "$ROOT/madutxo-liquid-electrs/entrypoint.sh"; then
  echo "FAIL: entrypoint passes --cookie on the command line"
  exit 1
fi
echo "✓ electrs credential not in argv"
# The credential must not be passed through the container environment: env is
# exposed by `docker inspect` and /proc/1/environ. exports.sh writes a 0600 file
# and the entrypoint reads it instead.
if grep -q 'ELEMENTS_RPC_PASSWORD:' "$COMPOSE"; then
  echo "FAIL: ELEMENTS_RPC_PASSWORD passed via container env (visible to docker inspect)"
  exit 1
fi
echo "✓ electrs credential not in container env"
# Umbrel's update path copies hooks/ but not arbitrary files, so the host-side
# chown must live in hooks/pre-start.
if [ ! -x "$ROOT/madutxo-liquid-electrs/hooks/pre-start" ]; then
  echo "FAIL: hooks/pre-start missing or not executable"
  exit 1
fi
if ! grep -q 'chown -R 1000:1000' "$ROOT/madutxo-liquid-electrs/hooks/pre-start"; then
  echo "FAIL: hooks/pre-start does not chown the data dir to 1000:1000"
  exit 1
fi
# exports.sh runs as root and rewrites the password file from inside
# `compose up`, i.e. after hooks/pre-start. If it leaves the file root-owned,
# the container (uid 1000) can neither read nor rewrite it, so the ownership
# hand-over must happen there and not in the hook.
if ! grep -q 'chown 1000:1000 "$pass_file"' "$ROOT/madutxo-liquid-electrs/exports.sh"; then
  echo "FAIL: exports.sh does not hand the password file to uid 1000"
  exit 1
fi
# A hook-side repair would be silently undone by exports.sh; assert it is gone.
if grep -q '\.elements_rpc_pass' "$ROOT/madutxo-liquid-electrs/hooks/pre-start"; then
  echo "FAIL: hooks/pre-start repairs the password file, but exports.sh rewrites it afterwards"
  exit 1
fi
# The recursive chown of the data dir must stay behind a uid check, otherwise
# every start walks millions of index files.
if ! grep -q 'if \[ "$(stat -c %u "$STATE")" != "1000" \]' "$ROOT/madutxo-liquid-electrs/hooks/pre-start"; then
  echo "FAIL: hooks/pre-start must guard the recursive chown behind a uid check"
  exit 1
fi
echo "✓ hooks/pre-start hands the data dir to uid 1000"
echo "✓ exports.sh hands the password file to uid 1000"
# electrs runs as uid 1000 and drops all capabilities; adding any back would only
# widen the attack surface for the root fallback nobody uses under Umbrel.
if [ "$HAS_YQ" = 1 ]; then
  ELECTRS_CAPS="$(yq eval '.services.electrs.cap_add | length' "$COMPOSE" 2>/dev/null || echo 0)"
else
  if grep -A80 '^  electrs:' "$COMPOSE" | grep -qE '^[[:space:]]+cap_add:'; then ELECTRS_CAPS=1; else ELECTRS_CAPS=0; fi
fi
if [ "$ELECTRS_CAPS" != "0" ]; then
  echo "FAIL: electrs must not add capabilities (runs as 1000:1000)"
  exit 1
fi
echo "✓ electrs adds no capabilities"
# The web frontend listens on 8080, so it never needs NET_BIND_SERVICE.
if [ "$HAS_YQ" = 1 ]; then
  WEB_BIND="$(yq eval '.services.web.cap_add[] | select(. == "NET_BIND_SERVICE")' "$COMPOSE" 2>/dev/null || true)"
else
  WEB_BIND="$(grep -A80 '^  web:' "$COMPOSE" | grep -v '^[[:space:]]*#' | grep NET_BIND_SERVICE || true)"
fi
if [ -n "$WEB_BIND" ]; then
  echo "FAIL: web adds NET_BIND_SERVICE but listens on 8080"
  exit 1
fi
echo "✓ web does not add NET_BIND_SERVICE"
# Umbrel's update path copies hooks/ but not web/ or the root icon, so the UI
# assets are mirrored under hooks/assets/ and synced by hooks/pre-start. The two
# copies must stay byte-identical or the refreshed UI would differ by update path.
for pair in \
  "web/index.html:hooks/assets/index.html" \
  "web/umbrel-qr-icon.svg:hooks/assets/umbrel-qr-icon.svg" \
  "icon.svg:hooks/assets/icon.svg"; do
  asset_src="$ROOT/madutxo-liquid-electrs/${pair%%:*}"
  asset_dst="$ROOT/madutxo-liquid-electrs/${pair#*:}"
  if [ ! -f "$asset_dst" ] || ! cmp -s "$asset_src" "$asset_dst"; then
    echo "FAIL: hooks/assets copy of ${pair%%:*} is missing or out of date"
    exit 1
  fi
done
echo "✓ web assets mirrored under hooks/assets"
if ! grep -q 'hooks/assets' "$ROOT/madutxo-liquid-electrs/hooks/pre-start"; then
  echo "FAIL: hooks/pre-start does not sync hooks/assets into app-data"
  exit 1
fi
echo "✓ hooks/pre-start syncs web assets"
# A failed password-file read must not abort the entrypoint under `set -e`.
if ! grep -Fq 'cat "$PASS_FILE" 2>/dev/null || true' "$ROOT/madutxo-liquid-electrs/entrypoint.sh"; then
  echo "FAIL: entrypoint password-file read is not guarded with || true"
  exit 1
fi
echo "✓ entrypoint password-file read is non-fatal"
# SEC-005: Allow baked ELECTRS_TOR_ADDRESS if sanitized (contains replace/sanitize), but not raw unsanitized
if grep -q "ELECTRS_TOR_ADDRESS" "$INDEX"; then
  if ! grep -q "replace.*a-zA-Z0-9" "$INDEX"; then
    echo "FAIL: index.html contains ELECTRS_TOR_ADDRESS without sanitize"
    exit 1
  fi
  echo "✓ ELECTRS_TOR_ADDRESS interpolation sanitized"
else
  echo "✓ No direct ELECTRS_TOR_ADDRESS interpolation (fetch only)"
fi
# Check nginx security headers (config is inlined in the web service command
# because Umbrel's update path does not copy web/ files)
if ! grep -q "Content-Security-Policy" "$COMPOSE"; then echo "FAIL: CSP missing in web nginx config"; exit 1; fi
echo "✓ CSP present"
# X-XSS-Protection is deprecated and ignored (and can introduce XSS in old
# browsers); object-src/base-uri/form-action close the remaining CSP gaps.
if grep -q "X-XSS-Protection" "$COMPOSE"; then
  echo "FAIL: deprecated X-XSS-Protection header present"
  exit 1
fi
if ! grep -q "object-src 'none'" "$COMPOSE"; then
  echo "FAIL: CSP missing object-src/base-uri/form-action hardening"
  exit 1
fi
echo "✓ headers hardened (no X-XSS-Protection, CSP tightened)"
# The scheduled strict scan must target the image actually deployed in compose.
ELECTRS_DIGEST="$(grep -E '^[[:space:]]+image: ghcr.io/madutxo/electrs-liquid:0' "$COMPOSE" | sed 's/.*@//' | tr -d '[:space:]')"
if [ -z "$ELECTRS_DIGEST" ]; then
  echo "FAIL: cannot read the electrs image digest from compose"
  exit 1
fi
if ! grep -q "$ELECTRS_DIGEST" "$ROOT/.github/workflows/scan-electrs-liquid.yml"; then
  echo "FAIL: scheduled scan does not target the deployed electrs image ($ELECTRS_DIGEST)"
  exit 1
fi
echo "✓ scheduled scan targets the deployed image"
# Check for Tor hostname endpoint
if ! grep -q "location = /tor-address" "$COMPOSE"; then echo "FAIL: /tor-address not found"; exit 1; fi
echo "✓ Tor endpoint present"
echo "--- LibreTranslate checks ---"
LIBRE_COMPOSE="$ROOT/madutxo-libretranslate/docker-compose.yml"
echo "Lint: checking $LIBRE_COMPOSE..."
if command -v yq >/dev/null 2>&1; then
  if yq eval '.services[].image | select(. != null) | select(test("@sha256:")|not)' "$LIBRE_COMPOSE" | grep -v "null" | grep -q .; then
    echo "FAIL: LibreTranslate unpinned image"
    yq eval '.services[].image' "$LIBRE_COMPOSE"
    exit 1
  fi
  echo "✓ LibreTranslate images pinned (yq)"
  for svc in main app_proxy; do
    if ! yq eval ".services.$svc.security_opt[] | select(. == \"no-new-privileges:true\")" "$LIBRE_COMPOSE" | grep -q "no-new-privileges"; then
      echo "FAIL: LibreTranslate $svc missing no-new-privileges"
      exit 1
    fi
  done
  echo "✓ LibreTranslate no-new-privileges present"
else
  if grep -E "image:.*:[^ ]+" "$LIBRE_COMPOSE" | grep -v "@sha256:" | grep -v "^#"; then echo "FAIL: LibreTranslate unpinned"; exit 1; fi
  echo "✓ LibreTranslate images pinned"
fi
if grep -q "privileged: true" "$LIBRE_COMPOSE"; then echo "FAIL: LibreTranslate privileged"; exit 1; fi
echo "✓ LibreTranslate No privileged"
if [ "$HAS_YQ" = 1 ]; then
  if yq eval '.services.main.read_only' "$LIBRE_COMPOSE" | grep -q "true"; then echo "✓ LibreTranslate read_only"; else echo "FAIL: LibreTranslate main missing read_only:true"; exit 1; fi
elif grep -A40 "  main:" "$LIBRE_COMPOSE" | grep -q "read_only: true"; then
  echo "✓ LibreTranslate read_only"
else
  echo "FAIL: LibreTranslate main missing read_only:true"; exit 1
fi
# The baked model tree is ~1.2 GiB, so the recursive chown must stay guarded.
if [ ! -x "$ROOT/madutxo-libretranslate/hooks/pre-start" ]; then
  echo "FAIL: LibreTranslate hooks/pre-start missing or not executable"
  exit 1
fi
if ! grep -q 'if \[ "$(stat -c %u "$STATE")" != "1000" \]' "$ROOT/madutxo-libretranslate/hooks/pre-start"; then
  echo "FAIL: LibreTranslate hooks/pre-start must guard the chown behind a uid check"
  exit 1
fi
echo "✓ LibreTranslate hook chown guarded"

echo "--- onionator checks ---"
ONIONATOR_COMPOSE="$ROOT/madutxo-onionator/docker-compose.yml"
ONIONATOR_APP="$ROOT/madutxo-onionator/umbrel-app.yml"
ONIONATOR_DOCKERFILE="$ROOT/madutxo-onionator/Dockerfile"
ONIONATOR_HOOK="$ROOT/madutxo-onionator/hooks/pre-start"
ONIONATOR_POST_HOOK="$ROOT/madutxo-onionator/hooks/post-start"
echo "Lint: checking $ONIONATOR_COMPOSE..."
if [ "$HAS_YQ" = 1 ]; then
  if yq eval '.services[].image | select(. != null) | select(test("@sha256:")|not)' "$ONIONATOR_COMPOSE" | grep -v "null" | grep -q .; then
    echo "FAIL: onionator unpinned image"
    yq eval '.services[].image' "$ONIONATOR_COMPOSE"
    exit 1
  fi
  echo "✓ onionator images pinned (yq)"
  for svc in web app_proxy; do
    if ! yq eval ".services.$svc.security_opt[] | select(. == \"no-new-privileges:true\")" "$ONIONATOR_COMPOSE" | grep -q "no-new-privileges"; then
      echo "FAIL: onionator $svc missing no-new-privileges"
      exit 1
    fi
  done
  echo "✓ onionator no-new-privileges present"
  for svc in web app_proxy; do
    if [ "$(yq eval ".services.$svc.read_only" "$ONIONATOR_COMPOSE")" != "true" ]; then
      echo "FAIL: onionator $svc missing read_only:true"
      exit 1
    fi
  done
  echo "✓ onionator read_only"
  for svc in web app_proxy; do
    if ! yq eval ".services.$svc.cap_drop[] | select(. == \"ALL\")" "$ONIONATOR_COMPOSE" | grep -q "ALL"; then
      echo "FAIL: onionator $svc missing cap_drop: ALL"
      exit 1
    fi
  done
  echo "✓ onionator cap_drop ALL"
  if [ "$(yq eval '.services.web.user' "$ONIONATOR_COMPOSE" | tr -d '"')" != "1000:1000" ]; then
    echo "FAIL: onionator web must run as 1000:1000"
    exit 1
  fi
  echo "✓ onionator web runs as 1000:1000"
  if [ "$(yq eval '.services.app_proxy.environment.APP_HOST' "$ONIONATOR_COMPOSE" | tr -d '"')" != "madutxo-onionator_web_1" ]; then
    echo "FAIL: onionator APP_HOST must be madutxo-onionator_web_1"
    exit 1
  fi
  if [ "$(yq eval '.services.app_proxy.environment.APP_PORT' "$ONIONATOR_COMPOSE" | tr -d '"')" != "$(yq eval '.services.web.expose[0]' "$ONIONATOR_COMPOSE" | tr -d '"')" ]; then
    echo "FAIL: onionator APP_PORT does not match the web listen port"
    exit 1
  fi
  echo "✓ onionator APP_HOST and APP_PORT match"
  if [ "$(yq eval '.services.app_proxy.environment.PROXY_AUTH_ADD' "$ONIONATOR_COMPOSE" | tr -d '"')" != "true" ]; then
    echo "FAIL: onionator app_proxy must keep PROXY_AUTH_ADD true"
    exit 1
  fi
  echo "✓ onionator standard app-proxy auth"
  if yq eval '.services.app_proxy.environment | has("PROXY_AUTH_WHITELIST")' "$ONIONATOR_COMPOSE" | grep -q "true"; then
    echo "FAIL: onionator must not whitelist API paths"
    exit 1
  fi
  echo "✓ onionator no auth whitelist"
  if [ "$(yq eval '.services.web.mem_limit' "$ONIONATOR_COMPOSE" | tr -d '"')" != "64m" ]; then
    echo "FAIL: onionator web missing mem_limit 64m"
    exit 1
  fi
  if [ "$(yq eval '.services.web.pids_limit' "$ONIONATOR_COMPOSE")" != "64" ]; then
    echo "FAIL: onionator web missing pids_limit 64"
    exit 1
  fi
  echo "✓ onionator limits present"
  if [ "$(yq eval '.services.web.tmpfs[0]' "$ONIONATOR_COMPOSE" | tr -d '"')" != "/tmp:size=16m" ]; then
    echo "FAIL: onionator web tmpfs must be /tmp:size=16m"
    exit 1
  fi
  if ! yq eval '.services.web.healthcheck.test | join(" ")' "$ONIONATOR_COMPOSE" | grep -q '/onionator'; then
    echo "FAIL: onionator healthcheck must use the exec healthcheck"
    exit 1
  fi
  if [ "$(yq eval '.services.web.logging.options.max-size' "$ONIONATOR_COMPOSE" | tr -d '"')" != "10m" ] || [ "$(yq eval '.services.web.logging.options.max-file' "$ONIONATOR_COMPOSE" | tr -d '"')" != "3" ]; then
    echo "FAIL: onionator web log rotation missing"
    exit 1
  fi
  echo "✓ onionator tmpfs, healthcheck and log rotation"
else
  if grep -E "image:.*:[^ ]+" "$ONIONATOR_COMPOSE" | grep -v "@sha256:" | grep -v "^#"; then echo "FAIL: onionator unpinned"; exit 1; fi
  echo "✓ onionator images pinned"
  for svc in web app_proxy; do
    if ! grep -A40 "  $svc:" "$ONIONATOR_COMPOSE" | grep -q "no-new-privileges:true"; then echo "FAIL: onionator $svc missing no-new-privileges"; exit 1; fi
  done
  echo "✓ onionator no-new-privileges present"
  if ! grep -A40 "  web:" "$ONIONATOR_COMPOSE" | grep -q "read_only: true"; then echo "FAIL: onionator missing read_only:true"; exit 1; fi
  echo "✓ onionator read_only"
  if ! grep -A40 "  web:" "$ONIONATOR_COMPOSE" | grep -q -- "- ALL"; then echo "FAIL: onionator missing cap_drop: ALL"; exit 1; fi
  echo "✓ onionator cap_drop ALL"
  if ! grep -q -- "/tmp:size=16m" "$ONIONATOR_COMPOSE"; then echo "FAIL: onionator missing /tmp size"; exit 1; fi
  if ! grep -q -- "/onionator" "$ONIONATOR_COMPOSE"; then echo "FAIL: onionator missing exec healthcheck"; exit 1; fi
  if ! grep -q "max-size: 10m" "$ONIONATOR_COMPOSE"; then echo "FAIL: onionator missing log rotation"; exit 1; fi
  echo "✓ onionator tmpfs, healthcheck and log rotation"
fi
if grep -q "privileged: true" "$ONIONATOR_COMPOSE"; then echo "FAIL: onionator privileged"; exit 1; fi
echo "✓ onionator No privileged"
if grep -q "docker.sock" "$ONIONATOR_COMPOSE"; then echo "FAIL: onionator docker.sock mount"; exit 1; fi
echo "✓ onionator No docker.sock"
if grep -Eq '^[[:space:]]+ports:' "$ONIONATOR_COMPOSE"; then echo "FAIL: onionator publishes a host port"; exit 1; fi
echo "✓ onionator no host ports"
if ! grep -q 'dataRoot: data' "$ONIONATOR_APP"; then echo "FAIL: onionator missing storage.dataRoot"; exit 1; fi
echo "✓ onionator storage root"
if ! grep -q 'PROXY_AUTH_ADD: "true"' "$ONIONATOR_COMPOSE"; then echo "FAIL: onionator missing standard app-proxy auth"; exit 1; fi
if ! grep -q '${APP_DATA_DIR}/data:/data' "$ONIONATOR_COMPOSE"; then echo "FAIL: onionator must mount APP_DATA_DIR data"; exit 1; fi
echo "✓ onionator data mount"
if [ ! -x "$ONIONATOR_HOOK" ]; then echo "FAIL: onionator hooks/pre-start missing or not executable"; exit 1; fi
if ! grep -q '^set -euo pipefail' "$ONIONATOR_HOOK"; then echo "FAIL: onionator hook missing strict mode"; exit 1; fi
for pat in 'APP_DATA_ROOT' 'web/hostname' 'APP_ID="madutxo-onionator"' 'flock' '.rotate-backup' '.rotate-state' 'dashboard-onion' 'HS_DIR='; do
  if ! grep -q "$pat" "$ONIONATOR_HOOK"; then echo "FAIL: onionator hook missing $pat"; exit 1; fi
done
if grep -q 'scripts/app' "$ONIONATOR_HOOK"; then echo "FAIL: onionator hook must not call app-script"; exit 1; fi
if ! grep -Fq 'mktemp "${APP_DATA_ROOT}/.dashboard.XXXXXX"' "$ONIONATOR_HOOK"; then echo "FAIL: onionator dashboard temp must use mktemp"; exit 1; fi
if grep -Fq 'DASHBOARD_FILE}.tmp' "$ONIONATOR_HOOK"; then echo "FAIL: onionator dashboard temp must not be predictable"; exit 1; fi
for pat in 'require_real_dir()' 'ensure_real_dir()' 'require_real_dir "$RESULTS_DIR" "results directory"' 'require_real_dir "$APP_DATA_ROOT" "app data root"' 'chown 0:0 "$RESULTS_DIR"' 'chown 0:0 "$tmp"'; do
  if ! grep -Fq "$pat" "$ONIONATOR_HOOK"; then echo "FAIL: onionator hook missing app-data guard: $pat"; exit 1; fi
done
for pat in 'stop_tor_container()' 'docker stop -t 15' 'docker kill'; do
  if ! grep -Fq "$pat" "$ONIONATOR_HOOK"; then echo "FAIL: onionator stop fallback missing: $pat"; exit 1; fi
done
if grep -Fq 'docker stop --time 15' "$ONIONATOR_HOOK"; then echo "FAIL: onionator hook still uses docker stop --time"; exit 1; fi
if grep -Fq 'mkdir -p "$APP_DATA_ROOT"' "$ONIONATOR_HOOK"; then echo "FAIL: onionator must not mkdir -p the app data root"; exit 1; fi
if grep -Fq 'chmod 0755 "$APP_DATA_ROOT" "$RESULTS_DIR"' "$ONIONATOR_HOOK"; then echo "FAIL: onionator must not chmod an unverified results dir"; exit 1; fi
for pat in 'POST_START=true' 'process_pending' 'write_progress()' 'PROGRESS_FILE=' 'MAX_PENDING_BYTES=4096' 'flock -n 8' 'stat -c %s' '[ -L "$file" ]'; do
  if ! grep -Fq "$pat" "$ONIONATOR_HOOK"; then echo "FAIL: onionator progress/queue guard missing: $pat"; exit 1; fi
done
if ! grep -Fq 'if [ "$POST_START" = true ]; then' "$ONIONATOR_HOOK"; then echo "FAIL: onionator pre-start must not rotate before post-start"; exit 1; fi
if ! grep -Fq 'chmod 0644 "$tmp"' "$ONIONATOR_HOOK"; then echo "FAIL: onionator progress must be app-readable"; exit 1; fi
if ! grep -Fq 'find "$PENDING_DIR" -maxdepth 1 -type f -name '\''*.json'\'' -print0' "$ONIONATOR_HOOK"; then echo "FAIL: onionator pending scan must not follow symlinks"; exit 1; fi
# MUTXO-OR-17: root must never parse a path the app can still rewrite. Each
# request is renamed into a root-owned 0700 staging directory and both jq reads
# then happen on that staged path, so no check-then-read window exists.
for pat in \
  'INCOMING_DIR="${STATE_ROOT}/incoming"' \
  'ensure_real_dir "$INCOMING_DIR" 0700 "incoming directory"' \
  'mv "$file" "$INCOMING_DIR/${request_id}.json"' \
  'process_staged "$INCOMING_DIR/${request_id}.json"'; do
  if ! grep -Fq "$pat" "$ONIONATOR_HOOK"; then echo "FAIL: onionator staging guard missing: $pat"; exit 1; fi
done
if ! grep -Fq '"$STATE_ROOT/last" "$INCOMING_DIR" "$BACKUP_ROOT" 2>/dev/null' "$ONIONATOR_HOOK"; then echo "FAIL: onionator staging directory must be root-owned (MUTXO-OR-17)"; exit 1; fi
if grep -Eq 'jq [^|]*"\$PENDING_DIR/' "$ONIONATOR_HOOK"; then echo "FAIL: onionator must not let jq read an app-writable path (MUTXO-OR-17)"; exit 1; fi
if grep -Fq '[ ! -L "$file" ] || continue' "$ONIONATOR_HOOK"; then echo "FAIL: onionator must not re-check -L after reading (MUTXO-OR-17)"; exit 1; fi
if ! grep -Fq 'madutxo-nutshell' "$ONIONATOR_HOOK"; then echo "FAIL: onionator must exclude madutxo-nutshell from rotation"; exit 1; fi
echo "✓ onionator hook guards"
if [ ! -x "$ONIONATOR_POST_HOOK" ]; then echo "FAIL: onionator hooks/post-start missing or not executable"; exit 1; fi
if ! grep -q '^set -euo pipefail' "$ONIONATOR_POST_HOOK"; then echo "FAIL: onionator post-start hook missing strict mode"; exit 1; fi
if ! grep -Fq 'pre-start" --post-start' "$ONIONATOR_POST_HOOK"; then echo "FAIL: onionator post-start must call pre-start --post-start"; exit 1; fi
if grep -q 'scripts/app' "$ONIONATOR_POST_HOOK"; then echo "FAIL: onionator post-start must not call app-script"; exit 1; fi
echo "✓ onionator post-start hook"
if [ ! -s "$ROOT/madutxo-onionator/icon.svg" ]; then echo "FAIL: onionator icon.svg missing"; exit 1; fi
if ! grep -Fq 'icon.svg?v=' "$ONIONATOR_APP"; then echo "FAIL: onionator manifest must reference the local icon"; exit 1; fi
echo "✓ onionator icon"
if [ ! -f "$ROOT/madutxo-onionator/web/progress.html" ]; then echo "FAIL: onionator missing progress page"; exit 1; fi
if ! grep -Fq 'web/progress.html' "$ROOT/madutxo-onionator/main.go"; then echo "FAIL: onionator progress page is not embedded"; exit 1; fi
if ! grep -Fq "font-src 'self'" "$ROOT/madutxo-onionator/main.go"; then echo "FAIL: onionator CSP missing font-src self"; exit 1; fi
for font in source-sans-pro-400.woff2 source-sans-pro-600.woff2 OFL.txt; do
  if [ ! -s "$ROOT/madutxo-onionator/web/fonts/$font" ]; then echo "FAIL: onionator missing font asset: $font"; exit 1; fi
done
if grep -Eq '@import|https?://' "$ROOT/madutxo-onionator/web/app.css"; then echo "FAIL: onionator CSS must not fetch remote fonts"; exit 1; fi
if ! grep -Fq 'url("/static/fonts/source-sans-pro-400.woff2")' "$ROOT/madutxo-onionator/web/app.css"; then echo "FAIL: onionator CSS missing local font"; exit 1; fi
if grep -Eq '[a-z2-7]{16,56}\.onion' "$ROOT/madutxo-onionator/web/progress.html"; then echo "FAIL: onionator progress page must not display onion data"; exit 1; fi
echo "✓ onionator local font assets and progress page"
if ! grep -Fq 'O_NOFOLLOW' "$ROOT/madutxo-onionator/main.go"; then echo "FAIL: onionator queue lock must not follow symlinks"; exit 1; fi
if ! grep -Fq 'syscall.LOCK_EX|syscall.LOCK_NB' "$ROOT/madutxo-onionator/main.go"; then echo "FAIL: onionator queue lock must be non-blocking"; exit 1; fi
echo "✓ onionator queue lock"
if [ ! -f "$ROOT/madutxo-onionator/.dockerignore" ]; then echo "FAIL: onionator missing .dockerignore"; exit 1; fi
for wf in build-onionator.yml scan-onionator.yml; do
  if ! grep -q 'govulncheck@v1.11.0' "$ROOT/.github/workflows/$wf"; then echo "FAIL: $wf missing govulncheck"; exit 1; fi
  if ! grep -q 'golang:1.27.5-alpine@sha256:116c17d8' "$ROOT/.github/workflows/$wf"; then echo "FAIL: $wf govulncheck base not pinned"; exit 1; fi
  if ! grep -q 'v2/madutxo/onionator/manifests/' "$ROOT/.github/workflows/$wf"; then echo "FAIL: $wf missing the anonymous public pull check"; exit 1; fi
done
echo "✓ onionator govulncheck and public package CI"
if grep -E '^FROM ' "$ONIONATOR_DOCKERFILE" | grep -v '^FROM scratch$' | grep -v '@sha256:' | grep -q .; then echo "FAIL: onionator build base must be digest-pinned"; exit 1; fi
if ! grep -q '^FROM scratch' "$ONIONATOR_DOCKERFILE"; then echo "FAIL: onionator Dockerfile must end at scratch"; exit 1; fi
if ! grep -q '^USER 1000:1000' "$ONIONATOR_DOCKERFILE"; then echo "FAIL: onionator Dockerfile missing USER 1000:1000"; exit 1; fi
if ! grep -q 'CGO_ENABLED=0' "$ONIONATOR_DOCKERFILE"; then echo "FAIL: onionator Dockerfile must build static"; exit 1; fi
echo "✓ onionator static non-root image"

echo "--- onion address checks ---"
# Onion addresses are secrets: a committed address exposes a live node. Fail on
# any v3 (56-char) or v2 (16-char) address in tracked files. Generic `.onion`
# references (suffix checks, regex patterns, dummy.onion) are not addresses.
if command -v git >/dev/null 2>&1 && git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
  ONION_HITS="$(git -C "$ROOT" grep -I -n -E '([a-z2-7]{56}|[a-z2-7]{16})\.onion' -- . 2>/dev/null || true)"
else
  ONION_HITS="$(grep -R -I -n -E '([a-z2-7]{56}|[a-z2-7]{16})\.onion' "$ROOT" --exclude-dir=.git --exclude-dir=node_modules 2>/dev/null || true)"
fi
if [ -n "$ONION_HITS" ]; then
  echo "FAIL: onion address found in tracked files (never commit an onion address)"
  echo "$ONION_HITS" | sed -E 's/[a-z2-7]{16,56}\.onion/<redacted>.onion/g'
  exit 1
fi
echo "✓ no onion addresses in tracked files"
# Retroactive: once pushed to a public repo, an address stays in history.
if command -v git >/dev/null 2>&1 && git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
  # Print only commit:path so the address itself never reaches the log.
  ONION_HISTORY="$(git -C "$ROOT" rev-list --all \
    | while read -r rev; do
        git -C "$ROOT" grep -I -l -E '([a-z2-7]{56}|[a-z2-7]{16})\.onion' "$rev" -- . 2>/dev/null
      done || true)"
  if [ -n "$ONION_HISTORY" ]; then
    echo "FAIL: onion address found in git history (it is already public; rotate the service)"
    echo "$ONION_HISTORY" | sort -u | head -20
    exit 1
  fi
  echo "✓ no onion addresses in git history"
fi

echo "--- torlink checks ---"
TORLINK_COMPOSE="$ROOT/madutxo-torlink/docker-compose.yml"
TORLINK_APP="$ROOT/madutxo-torlink/umbrel-app.yml"
echo "Lint: checking $TORLINK_COMPOSE..."
if command -v yq >/dev/null 2>&1; then
  if yq eval '.services[].image | select(. != null) | select(test("@sha256:")|not)' "$TORLINK_COMPOSE" | grep -v "null" | grep -q .; then
    echo "FAIL: torlink unpinned image"
    yq eval '.services[].image' "$TORLINK_COMPOSE"
    exit 1
  fi
  echo "✓ torlink images pinned (yq)"
  for svc in torlink app_proxy tor_proxy; do
    if ! yq eval ".services.$svc.security_opt[] | select(. == \"no-new-privileges:true\")" "$TORLINK_COMPOSE" | grep -q "no-new-privileges"; then
      echo "FAIL: torlink $svc missing no-new-privileges"
      exit 1
    fi
  done
  echo "✓ torlink no-new-privileges present"
  for svc in torlink tor_proxy; do
    if [ "$(yq eval ".services.$svc.read_only" "$TORLINK_COMPOSE")" != "true" ]; then
      echo "FAIL: $svc missing read_only:true"
      exit 1
    fi
    if ! yq eval ".services.$svc.cap_drop[] | select(. == \"ALL\")" "$TORLINK_COMPOSE" | grep -q "ALL"; then
      echo "FAIL: $svc missing cap_drop: ALL"
      exit 1
    fi
    if [ "$(yq eval ".services.$svc.user" "$TORLINK_COMPOSE" | tr -d '"')" != "1000:1000" ]; then
      echo "FAIL: $svc must run as 1000:1000"
      exit 1
    fi
  done
  echo "✓ torlink and tor_proxy read_only, cap_drop ALL, user 1000:1000"
  if [ "$(yq eval '.services.tor_proxy.mem_limit' "$TORLINK_COMPOSE" | tr -d '"')" != "256m" ]; then
    echo "FAIL: tor_proxy missing mem_limit 256m"
    exit 1
  fi
  if [ "$(yq eval '.services.tor_proxy.pids_limit' "$TORLINK_COMPOSE")" != "128" ]; then
    echo "FAIL: tor_proxy missing pids_limit 128"
    exit 1
  fi
  if ! yq eval '.services.tor_proxy.command[]' "$TORLINK_COMPOSE" | grep -qx -- "--HTTPTunnelPort"; then
    echo "FAIL: tor_proxy missing --HTTPTunnelPort"
    exit 1
  fi
  if ! yq eval '.services.tor_proxy.command[]' "$TORLINK_COMPOSE" | grep -qx -- "0.0.0.0:8118"; then
    echo "FAIL: tor_proxy must listen for the HTTP tunnel on 0.0.0.0:8118"
    exit 1
  fi
  if ! yq eval '.services.tor_proxy.command[]' "$TORLINK_COMPOSE" | grep -qx -- "--SocksPort"; then
    echo "FAIL: tor_proxy missing --SocksPort"
    exit 1
  fi
  if ! yq eval '.services.torlink.depends_on[]' "$TORLINK_COMPOSE" | grep -qx "tor_proxy"; then
    echo "FAIL: torlink must depend on tor_proxy"
    exit 1
  fi
  if [ "$(yq eval '.services.tor_proxy.logging.options.max-size' "$TORLINK_COMPOSE" | tr -d '"')" != "10m" ]; then
    echo "FAIL: tor_proxy missing log rotation"
    exit 1
  fi
else
  if grep -E "image:.*:[^ ]+" "$TORLINK_COMPOSE" | grep -v "@sha256:" | grep -v "^#"; then echo "FAIL: torlink unpinned"; exit 1; fi
  echo "✓ torlink images pinned"
  for svc in torlink app_proxy tor_proxy; do
    if ! grep -A30 "  $svc:" "$TORLINK_COMPOSE" | grep -q "no-new-privileges:true"; then echo "FAIL: torlink $svc missing no-new-privileges"; exit 1; fi
  done
  echo "✓ torlink no-new-privileges present"
  for svc in torlink tor_proxy; do
    if ! grep -A30 "  $svc:" "$TORLINK_COMPOSE" | grep -q "read_only: true"; then echo "FAIL: $svc missing read_only:true"; exit 1; fi
    if ! grep -A30 "  $svc:" "$TORLINK_COMPOSE" | grep -q -- "- ALL"; then echo "FAIL: $svc missing cap_drop: ALL"; exit 1; fi
  done
  echo "✓ torlink and tor_proxy read_only and cap_drop ALL"
  if ! grep -A30 "  tor_proxy:" "$TORLINK_COMPOSE" | grep -q "mem_limit: 256m"; then echo "FAIL: tor_proxy missing mem_limit 256m"; exit 1; fi
  if ! grep -A30 "  tor_proxy:" "$TORLINK_COMPOSE" | grep -q "pids_limit: 128"; then echo "FAIL: tor_proxy missing pids_limit 128"; exit 1; fi
  if ! grep -q "HTTPTunnelPort" "$TORLINK_COMPOSE" || ! grep -q "0.0.0.0:8118" "$TORLINK_COMPOSE"; then echo "FAIL: tor_proxy missing HTTP tunnel listener"; exit 1; fi
  if ! grep -q "SocksPort" "$TORLINK_COMPOSE"; then echo "FAIL: tor_proxy missing SocksPort"; exit 1; fi
  if ! grep -q "tor_proxy" "$TORLINK_COMPOSE"; then echo "FAIL: torlink missing tor_proxy dependency"; exit 1; fi
  if ! grep -q "max-size:" "$TORLINK_COMPOSE"; then echo "FAIL: tor_proxy missing log rotation"; exit 1; fi
fi
if grep -q "privileged: true" "$TORLINK_COMPOSE"; then echo "FAIL: torlink privileged"; exit 1; fi
echo "✓ torlink No privileged"
if grep -q "docker.sock" "$TORLINK_COMPOSE"; then echo "FAIL: torlink docker.sock mount"; exit 1; fi
echo "✓ torlink No docker.sock"
if grep -Eq '^[[:space:]]+ports:' "$TORLINK_COMPOSE"; then echo "FAIL: torlink publishes a host port"; exit 1; fi
echo "✓ torlink no host ports"
for env in TORLINK_NO_WEBRTC TORLINK_NO_UTP TORLINK_NO_UPDATE_CHECK; do
  if ! grep -q "$env" "$TORLINK_COMPOSE"; then echo "FAIL: torlink missing $env"; exit 1; fi
done
echo "✓ torlink runtime hardening env present"
for env in NODE_USE_ENV_PROXY=1 HTTP_PROXY=http://tor_proxy:8118 HTTPS_PROXY=http://tor_proxy:8118; do
  if ! grep -Fq -- "- $env" "$TORLINK_COMPOSE"; then echo "FAIL: torlink missing $env"; exit 1; fi
done
NO_PROXY_LINE="$(grep -E '^[[:space:]]*-[[:space:]]*"?NO_PROXY=' "$TORLINK_COMPOSE" | head -n1)"
if [ -z "$NO_PROXY_LINE" ]; then echo "FAIL: torlink missing NO_PROXY"; exit 1; fi
for host in localhost 127.0.0.1 tracker.opentrackr.org tracker.openbittorrent.com tracker.dler.org tracker.tamersunion.org; do
  case ",${NO_PROXY_LINE#*NO_PROXY=}," in
    *",$host,"*) ;;
    *) echo "FAIL: torlink NO_PROXY missing $host"; exit 1 ;;
  esac
done
echo "✓ torlink searches use Tor proxy and tracker hosts stay direct"
if ! grep -q "STORAGE_DOWNLOADS" "$TORLINK_APP"; then echo "FAIL: torlink missing STORAGE_DOWNLOADS permission"; exit 1; fi
if ! grep -q "dataRoot: data" "$TORLINK_APP"; then echo "FAIL: torlink missing storage.dataRoot"; exit 1; fi
echo "✓ torlink downloads permission and storage root"
if [ ! -x "$ROOT/madutxo-torlink/hooks/pre-start" ]; then
  echo "FAIL: torlink hooks/pre-start missing or not executable"
  exit 1
fi
if ! grep -q 'if \[ "$(stat -c %u "$STATE")" != "1000" \]' "$ROOT/madutxo-torlink/hooks/pre-start"; then
  echo "FAIL: torlink hooks/pre-start must guard the chown behind a uid check"
  exit 1
fi
echo "✓ torlink hook chown guarded"

echo "--- routstrd checks ---"
ROUTSTRD_COMPOSE="$ROOT/madutxo-routstrd/docker-compose.yml"
ROUTSTRD_APP="$ROOT/madutxo-routstrd/umbrel-app.yml"
echo "Lint: checking $ROUTSTRD_COMPOSE..."
if command -v yq >/dev/null 2>&1; then
  if yq eval '.services[].image | select(. != null) | select(test("@sha256:")|not)' "$ROUTSTRD_COMPOSE" | grep -v "null" | grep -q .; then
    echo "FAIL: routstrd unpinned image"
    yq eval '.services[].image' "$ROUTSTRD_COMPOSE"
    exit 1
  fi
  echo "✓ routstrd images pinned (yq)"
  for svc in app app_proxy; do
    if ! yq eval ".services.$svc.security_opt[] | select(. == \"no-new-privileges:true\")" "$ROUTSTRD_COMPOSE" | grep -q "no-new-privileges"; then
      echo "FAIL: routstrd $svc missing no-new-privileges"
      exit 1
    fi
  done
  echo "✓ routstrd no-new-privileges present"
  if [ "$(yq eval '.services.app.read_only' "$ROUTSTRD_COMPOSE")" != "true" ]; then
    echo "FAIL: routstrd missing read_only:true"
    exit 1
  fi
  echo "✓ routstrd read_only"
  if ! yq eval '.services.app.cap_drop[] | select(. == "ALL")' "$ROUTSTRD_COMPOSE" | grep -q "ALL"; then
    echo "FAIL: routstrd missing cap_drop: ALL"
    exit 1
  fi
  echo "✓ routstrd cap_drop ALL"
  if [ "$(yq eval '.services.app.user' "$ROUTSTRD_COMPOSE" | tr -d '"')" != "1000:1000" ]; then
    echo "FAIL: routstrd must run as 1000:1000"
    exit 1
  fi
  echo "✓ routstrd runs as 1000:1000"
else
  if grep -E "image:.*:[^ ]+" "$ROUTSTRD_COMPOSE" | grep -v "@sha256:" | grep -v "^#"; then echo "FAIL: routstrd unpinned"; exit 1; fi
  echo "✓ routstrd images pinned"
  for svc in app app_proxy; do
    if ! grep -A30 "  $svc:" "$ROUTSTRD_COMPOSE" | grep -q "no-new-privileges:true"; then echo "FAIL: routstrd $svc missing no-new-privileges"; exit 1; fi
  done
  echo "✓ routstrd no-new-privileges present"
  if ! grep -A30 "  app:" "$ROUTSTRD_COMPOSE" | grep -q "read_only: true"; then echo "FAIL: routstrd missing read_only:true"; exit 1; fi
  echo "✓ routstrd read_only"
  if ! grep -A30 "  app:" "$ROUTSTRD_COMPOSE" | grep -q -- "- ALL"; then echo "FAIL: routstrd missing cap_drop: ALL"; exit 1; fi
  echo "✓ routstrd cap_drop ALL"
fi
if grep -q "privileged: true" "$ROUTSTRD_COMPOSE"; then echo "FAIL: routstrd privileged"; exit 1; fi
echo "✓ routstrd No privileged"
if grep -q "docker.sock" "$ROUTSTRD_COMPOSE"; then echo "FAIL: routstrd docker.sock mount"; exit 1; fi
echo "✓ routstrd No docker.sock"
if grep -Eq '^[[:space:]]+ports:' "$ROUTSTRD_COMPOSE"; then echo "FAIL: routstrd publishes a host port"; exit 1; fi
echo "✓ routstrd no host ports"
if ! grep -q "PROXY_AUTH_WHITELIST" "$ROUTSTRD_COMPOSE"; then echo "FAIL: routstrd missing PROXY_AUTH_WHITELIST"; exit 1; fi
echo "✓ routstrd API whitelist present"
if ! grep -q "dataRoot: data" "$ROUTSTRD_APP"; then echo "FAIL: routstrd missing storage.dataRoot"; exit 1; fi
echo "✓ routstrd storage root"

# LL-01: nginx rewrites a local redirect target into an absolute URL built from
# $scheme. Umbrel's gateway terminates TLS and forwards plain HTTP, so that
# becomes http:// and drops the browser off its https URL. Redirects must stay
# relative; see docs/LESSONS.md.
ROUTSTRD_NGINX="$ROOT/madutxo-routstrd/router/nginx.conf"
if ! grep -qE '^[[:space:]]*absolute_redirect[[:space:]]+off;' "$ROUTSTRD_NGINX"; then
  echo "FAIL: routstrd nginx must set absolute_redirect off (https would downgrade to http)"
  exit 1
fi
echo "✓ routstrd redirects stay relative"
if grep -nE 'return 30[0-9][[:space:]]+https?://' "$ROUTSTRD_NGINX"; then
  echo "FAIL: routstrd nginx returns an absolute redirect; use a local path"
  exit 1
fi
echo "✓ routstrd no absolute redirects"
if ! grep -qE 'return 302 /terminal/;' "$ROUTSTRD_NGINX"; then
  echo "FAIL: routstrd entry redirect must stay the local path /terminal/"
  exit 1
fi
echo "✓ routstrd entry redirect is local"

# /v1 is the only surface that touches the wallet queue, so it is the only one
# bounded on rate and concurrency. The key must stay empty elsewhere, and above
# all /health must not sit in the limiter map: the container healthcheck calls it
# from 127.0.0.1, so a client resolving to that same address could otherwise
# starve the probe and get a perfectly healthy app marked unhealthy.
if ! grep -qE '^[[:space:]]*map[[:space:]]+\$uri[[:space:]]+\$limit_path' "$ROUTSTRD_NGINX"; then
  echo "FAIL: routstrd limiter needs its own map (\$limit_path)"
  exit 1
fi
LIMIT_MAP=$(awk '/^[[:space:]]*map[[:space:]]+\$uri[[:space:]]+\$limit_path/{f=1} f{print} f && /^[[:space:]]*\}/{exit}' "$ROUTSTRD_NGINX")
case "$LIMIT_MAP" in
  *'"~^/v1(/|$)"'*) : ;;
  *) echo "FAIL: routstrd limiter map must cover /v1"; exit 1 ;;
esac
case "$LIMIT_MAP" in
  *'/health'*|*'/models'*|*'/ping'*)
    echo "FAIL: routstrd limiter map must not include /health, /models or /ping"
    exit 1 ;;
esac
if ! grep -qE '^[[:space:]]*1 \$fwd_for;$' "$ROUTSTRD_NGINX"; then
  echo "FAIL: routstrd limiter key must be \$fwd_for on /v1 only"
  exit 1
fi
echo "✓ routstrd limiter keyed on the resolved client address, /v1 only"
for zone in 'limit_conn_zone \$limit_key' 'limit_req_zone \$limit_key'; do
  if ! grep -qE "^[[:space:]]*${zone}[[:space:]]" "$ROUTSTRD_NGINX"; then
    echo "FAIL: routstrd nginx missing ${zone%% *}"
    exit 1
  fi
done
echo "✓ routstrd rate and concurrency zones use that key"
if ! grep -qE '^[[:space:]]*limit_(conn|req)_status[[:space:]]+429;' "$ROUTSTRD_NGINX"; then
  echo "FAIL: routstrd limiter must answer 429"
  exit 1
fi
echo "✓ routstrd limiter answers 429"
if ! grep -qE '^[[:space:]]*limit_conn conn_per_client ' "$ROUTSTRD_NGINX" \
   || ! grep -qE '^[[:space:]]*limit_req zone=req_per_client ' "$ROUTSTRD_NGINX"; then
  echo "FAIL: routstrd nginx must apply both limits inside location /"
  exit 1
fi
echo "✓ routstrd limits applied to the gatekeeper location"

# A duplicate Authorization/x-api-key header is comma-joined by nginx and the
# gatekeeper then matches nothing, so the first value has to be forwarded
# explicitly. Deleting either map silently breaks clients that send one twice.
if ! grep -qE '^[[:space:]]*map[[:space:]]+\$http_authorization[[:space:]]+\$auth_single' "$ROUTSTRD_NGINX" \
   || ! grep -qE '^[[:space:]]*map[[:space:]]+\$http_x_api_key[[:space:]]+\$key_single' "$ROUTSTRD_NGINX"; then
  echo "FAIL: routstrd nginx must split duplicated auth headers"
  exit 1
fi
for header in 'Authorization \$auth_single' 'X-Api-Key \$key_single'; do
  if ! grep -qE "^[[:space:]]*proxy_set_header[[:space:]]+${header};" "$ROUTSTRD_NGINX"; then
    echo "FAIL: routstrd nginx must forward the split ${header%% *} value"
    exit 1
  fi
done
echo "✓ routstrd forwards the first auth header value"

echo "--- rustdesk-server checks ---"
RUSTDESK_COMPOSE="$ROOT/madutxo-rustdesk-server/docker-compose.yml"
RUSTDESK_APP="$ROOT/madutxo-rustdesk-server/umbrel-app.yml"
echo "Lint: checking $RUSTDESK_COMPOSE..."
if command -v yq >/dev/null 2>&1; then
  if yq eval '.services[].image | select(. != null) | select(test("@sha256:")|not)' "$RUSTDESK_COMPOSE" | grep -v "null" | grep -q .; then
    echo "FAIL: rustdesk-server unpinned image"
    yq eval '.services[].image' "$RUSTDESK_COMPOSE"
    exit 1
  fi
  echo "✓ rustdesk-server images pinned (yq)"
  for svc in hbbs hbbr web; do
    if ! yq eval ".services.$svc.security_opt[] | select(. == \"no-new-privileges:true\")" "$RUSTDESK_COMPOSE" | grep -q "no-new-privileges"; then
      echo "FAIL: rustdesk-server $svc missing no-new-privileges"
      exit 1
    fi
  done
  echo "✓ rustdesk-server no-new-privileges present"
  for svc in hbbs hbbr web; do
    if [ "$(yq eval ".services.$svc.read_only" "$RUSTDESK_COMPOSE")" != "true" ]; then
      echo "FAIL: rustdesk-server $svc missing read_only:true"
      exit 1
    fi
  done
  echo "✓ rustdesk-server read_only"
  for svc in hbbs hbbr web; do
    if ! yq eval ".services.$svc.cap_drop[] | select(. == \"ALL\")" "$RUSTDESK_COMPOSE" | grep -q "ALL"; then
      echo "FAIL: rustdesk-server $svc missing cap_drop: ALL"
      exit 1
    fi
  done
  echo "✓ rustdesk-server cap_drop ALL"
  for svc in hbbs hbbr; do
    if [ "$(yq eval ".services.$svc.user" "$RUSTDESK_COMPOSE" | tr -d '"')" != "1000:1000" ]; then
      echo "FAIL: rustdesk-server $svc must run as 1000:1000"
      exit 1
    fi
  done
  echo "✓ rustdesk-server hbbs/hbbr run as 1000:1000"
  # The nginx image needs its root entrypoint to drop to the nginx user, so it
  # must not be forced to 1000:1000; it must add the drop-privilege caps
  # instead, and it must not need NET_BIND_SERVICE (it listens on 8080).
  WEB_USER="$(yq eval '.services.web.user' "$RUSTDESK_COMPOSE" 2>/dev/null | tr -d '"')"
  if [ -n "$WEB_USER" ] && [ "$WEB_USER" != "null" ]; then
    echo "FAIL: rustdesk-server web must not force a user (nginx drops privileges itself)"
    exit 1
  fi
  for cap in CHOWN SETGID SETUID; do
    if ! yq eval ".services.web.cap_add[] | select(. == \"$cap\")" "$RUSTDESK_COMPOSE" | grep -q "$cap"; then
      echo "FAIL: rustdesk-server web missing cap_add $cap"
      exit 1
    fi
  done
  echo "✓ rustdesk-server web drops privileges via cap_add"
  if yq eval '.services.web.cap_add[] | select(. == "NET_BIND_SERVICE")' "$RUSTDESK_COMPOSE" | grep -q NET_BIND_SERVICE; then
    echo "FAIL: rustdesk-server web adds NET_BIND_SERVICE but listens on 8080"
    exit 1
  fi
  echo "✓ rustdesk-server web does not add NET_BIND_SERVICE"
  # app_proxy.APP_PORT must match the port the web service actually listens on.
  if [ "$(yq eval '.services.app_proxy.environment.APP_PORT' "$RUSTDESK_COMPOSE" | tr -d '"')" != "$(yq eval '.services.web.expose[0]' "$RUSTDESK_COMPOSE" | tr -d '"')" ]; then
    echo "FAIL: rustdesk-server APP_PORT does not match the web service listen port"
    exit 1
  fi
  echo "✓ rustdesk-server APP_PORT matches the web listen port"
else
  if grep -E "image:.*:[^ ]+" "$RUSTDESK_COMPOSE" | grep -v "@sha256:" | grep -v "^#"; then echo "FAIL: rustdesk-server unpinned"; exit 1; fi
  echo "✓ rustdesk-server images pinned"
  for svc in hbbs hbbr web; do
    if ! grep -A40 "  $svc:" "$RUSTDESK_COMPOSE" | grep -q "no-new-privileges:true"; then echo "FAIL: rustdesk-server $svc missing no-new-privileges"; exit 1; fi
  done
  echo "✓ rustdesk-server no-new-privileges present"
  for svc in hbbs hbbr web; do
    if ! grep -A40 "  $svc:" "$RUSTDESK_COMPOSE" | grep -q "read_only: true"; then echo "FAIL: rustdesk-server $svc missing read_only"; exit 1; fi
  done
  echo "✓ rustdesk-server read_only"
  for svc in hbbs hbbr web; do
    if ! grep -A40 "  $svc:" "$RUSTDESK_COMPOSE" | grep -q -- "- ALL"; then echo "FAIL: rustdesk-server $svc missing cap_drop: ALL"; exit 1; fi
  done
  echo "✓ rustdesk-server cap_drop ALL"
  for svc in hbbs hbbr; do
    if ! grep -A40 "  $svc:" "$RUSTDESK_COMPOSE" | grep -q 'user: "1000:1000"'; then echo "FAIL: rustdesk-server $svc must run as 1000:1000"; exit 1; fi
  done
  echo "✓ rustdesk-server hbbs/hbbr run as 1000:1000"
  if grep -A40 "  web:" "$RUSTDESK_COMPOSE" | grep -qE '^[[:space:]]+user:'; then
    echo "FAIL: rustdesk-server web must not force a user (nginx drops privileges itself)"
    exit 1
  fi
  echo "✓ rustdesk-server web does not force a user"
fi
if grep -q "privileged: true" "$RUSTDESK_COMPOSE"; then echo "FAIL: rustdesk-server privileged"; exit 1; fi
echo "✓ rustdesk-server No privileged"
if grep -q "docker.sock" "$RUSTDESK_COMPOSE"; then echo "FAIL: rustdesk-server docker.sock mount"; exit 1; fi
echo "✓ rustdesk-server No docker.sock"
# rustdesk-server intentionally publishes host ports (21115-21119); this is required.
if ! grep -Eq '^[[:space:]]+ports:' "$RUSTDESK_COMPOSE"; then echo "FAIL: rustdesk-server missing host ports (required for relay)"; exit 1; fi
echo "✓ rustdesk-server host ports present (required)"
# APP_HOST must be the Umbrel-injected container name <app-id>_<service>_1.
# A stale name (e.g. upstream's) makes app_proxy unable to resolve the web
# service, so the app opens to a broken page.
RUSTDESK_ID="$(grep -E '^id: ' "$RUSTDESK_APP" | awk '{print $2}')"
if ! grep -q "APP_HOST: ${RUSTDESK_ID}_web_1" "$RUSTDESK_COMPOSE"; then
  echo "FAIL: rustdesk-server APP_HOST must be ${RUSTDESK_ID}_web_1"
  exit 1
fi
echo "✓ rustdesk-server APP_HOST matches app id"
# app_proxy must stay environment-only (Umbrel app spec). In umbrelOS 2.0 no
# app_proxy container runs at all, so it must carry no image and no runtime
# keys, and must not publish or expose anything.
if grep -A5 "  app_proxy:" "$RUSTDESK_COMPOSE" | grep -Eq '^[[:space:]]+(image|ports|expose|security_opt|cap_drop|cap_add|read_only|tmpfs|container_name|volumes):'; then
  echo "FAIL: rustdesk-server app_proxy must be environment-only"
  exit 1
fi
echo "✓ rustdesk-server app_proxy is environment-only"
if ! grep -q 'PROXY_AUTH_ADD: "true"' "$RUSTDESK_COMPOSE"; then
  echo "FAIL: rustdesk-server web page is reachable without the Umbrel login"
  exit 1
fi
echo "✓ rustdesk-server web page sits behind the Umbrel login"
# The web UI is fronted by app_proxy. Raw-publishing the manifest port (21080)
# or the internal port (80) collides with the app_proxy host port space.
if grep -A40 "  web:" "$RUSTDESK_COMPOSE" | grep -Eq '^[[:space:]]+-[[:space:]]*"?[0-9]+:[0-9]+'; then
  echo "FAIL: rustdesk-server web service must not raw-publish a host port (app_proxy fronts it)"
  exit 1
fi
echo "✓ rustdesk-server web service publishes no host port"
# nginx must end up with a server block. Either the image's conf.d is left
# intact, or the package renders its own default.conf into the conf.d tmpfs.
# Masking conf.d with an EMPTY tmpfs leaves nginx with zero server blocks: it
# starts cleanly and serves nothing.
if grep -A40 "  web:" "$RUSTDESK_COMPOSE" | grep -v '^[[:space:]]*#' | grep -q "/etc/nginx/conf.d"; then
  if ! grep -q "default.conf" "$RUSTDESK_COMPOSE"; then
    echo "FAIL: rustdesk-server masks /etc/nginx/conf.d but never writes a server block"
    exit 1
  fi
  echo "✓ rustdesk-server renders its own nginx server block"
else
  echo "✓ rustdesk-server keeps the nginx image server block"
fi
if ! grep -q "access_log off;" "$RUSTDESK_COMPOSE"; then
  echo "FAIL: rustdesk-server web writes access logs for a static page"
  exit 1
fi
echo "✓ rustdesk-server web does not log requests"
if ! grep -q "network_mode: host" "$RUSTDESK_COMPOSE"; then echo "✓ rustdesk-server no network_mode: host"; else echo "FAIL: rustdesk-server uses network_mode: host"; exit 1; fi
# hbbs/hbbr run as 1000:1000, so the data root must be handed over before the
# containers start. hooks/ is update-whitelisted and data/ is not, so this has
# to be a hook; the recursive chown must stay behind a uid check.
if [ ! -x "$ROOT/madutxo-rustdesk-server/hooks/pre-start" ]; then
  echo "FAIL: rustdesk-server hooks/pre-start missing or not executable"
  exit 1
fi
if ! grep -q 'chown -R 1000:1000' "$ROOT/madutxo-rustdesk-server/hooks/pre-start"; then
  echo "FAIL: rustdesk-server hooks/pre-start does not chown the data dir to 1000:1000"
  exit 1
fi
if ! grep -q 'if \[ "$(stat -c %u "$_dir")" != "1000" \]' "$ROOT/madutxo-rustdesk-server/hooks/pre-start"; then
  echo "FAIL: rustdesk-server hooks/pre-start must guard the chown behind a uid check"
  exit 1
fi
echo "✓ rustdesk-server hooks/pre-start hands the data dir to uid 1000"
# umbrelOS refreshes hooks/ on update but not data/, so hooks/assets is the
# update-path copy of the seeded web root. The two must stay byte-identical or
# an update serves different markup than a fresh install.
if ! cmp -s "$ROOT/madutxo-rustdesk-server/data/www/index.html" \
  "$ROOT/madutxo-rustdesk-server/hooks/assets/index.html"; then
  echo "FAIL: rustdesk-server hooks/assets/index.html is missing or out of date"
  exit 1
fi
echo "✓ rustdesk-server web assets mirrored under hooks/assets"
if ! grep -q "hooks/assets" "$ROOT/madutxo-rustdesk-server/hooks/post-start"; then
  echo "FAIL: rustdesk-server hooks/post-start does not sync hooks/assets into app-data"
  exit 1
fi
echo "✓ rustdesk-server hooks/post-start syncs web assets"
# The setup page must name the ports hbbs/hbbr actually listen on: 21116 for
# the ID server and 21117 for the relay. 21115 is only the NAT-test port.
RUSTDESK_PAGE="$ROOT/madutxo-rustdesk-server/data/www/index.html"
for rs_pair in "id-server:21116" "relay-server:21117"; do
  if ! grep -q "${rs_pair%%:*}\"></code>:<code>${rs_pair#*:}" "$RUSTDESK_PAGE"; then
    echo "FAIL: rustdesk-server setup page gives the wrong ${rs_pair%%:*} port (want ${rs_pair#*:})"
    exit 1
  fi
done
echo "✓ rustdesk-server setup page uses the listening ports"
if ! grep -q "dataRoot: data" "$RUSTDESK_APP"; then echo "FAIL: rustdesk-server missing storage.dataRoot"; exit 1; fi
echo "✓ rustdesk-server storage root"

echo "--- NutShell Mint guard checks ---"
NUTSHELL_COMPOSE="$ROOT/madutxo-nutshell/docker-compose.yml"
NUTSHELL_APP="$ROOT/madutxo-nutshell/umbrel-app.yml"
NUTSHELL_HOOK="$ROOT/madutxo-nutshell/hooks/pre-start"
NUTSHELL_ENTRYPOINT="$ROOT/madutxo-nutshell/hooks/entrypoint.sh"
NUTSHELL_LAUNCHER="$ROOT/madutxo-nutshell/hooks/run-mint.py"
NUTSHELL_BAKERY="$ROOT/madutxo-nutshell/hooks/bakery.sh"
NUTSHELL_DOCKERFILE="$ROOT/madutxo-nutshell/Dockerfile"
NUTSHELL_BUILD="$ROOT/.github/workflows/build-nutshell.yml"
NUTSHELL_BAKERY_BUILD="$ROOT/.github/workflows/build-lnd-bakery.yml"
NUTSHELL_BAKERY_DOCKERFILE="$ROOT/madutxo-nutshell/lnd-bakery/Dockerfile"
[ -f "$NUTSHELL_COMPOSE" ] || { echo "FAIL: nutshell compose missing"; exit 1; }
[ -f "$NUTSHELL_APP" ] || { echo "FAIL: nutshell manifest missing"; exit 1; }
[ -x "$NUTSHELL_HOOK" ] || { echo "FAIL: nutshell hooks/pre-start missing or not executable"; exit 1; }
[ -s "$NUTSHELL_ENTRYPOINT" ] || { echo "FAIL: nutshell hooks/entrypoint.sh missing"; exit 1; }
[ -s "$NUTSHELL_LAUNCHER" ] || { echo "FAIL: nutshell hooks/run-mint.py missing"; exit 1; }
[ -s "$NUTSHELL_BAKERY" ] || { echo "FAIL: nutshell hooks/bakery.sh missing"; exit 1; }
[ -s "$NUTSHELL_DOCKERFILE" ] || { echo "FAIL: nutshell Dockerfile missing"; exit 1; }
[ -s "$NUTSHELL_BUILD" ] || { echo "FAIL: build-nutshell.yml missing"; exit 1; }
[ -s "$NUTSHELL_BAKERY_BUILD" ] || { echo "FAIL: build-lnd-bakery.yml missing"; exit 1; }
[ -s "$NUTSHELL_BAKERY_DOCKERFILE" ] || { echo "FAIL: lnd-bakery Dockerfile missing"; exit 1; }

NUTSHELL_IMAGE=$(yq eval '.services.mint.image' "$NUTSHELL_COMPOSE")
NUTSHELL_BAKERY_IMAGE=$(yq eval '.services.macaroon_bakery.image' "$NUTSHELL_COMPOSE")
case "$NUTSHELL_IMAGE" in
  ghcr.io/madutxo/nutshell:0.22.1-2@sha256:d84c8487b076c8561bc4014724807fff1038bf90f10df5f0bef55e4a0b1c0369) ;;
  *) echo "FAIL: nutshell image must be the pinned hardened 0.22.1-2 digest, got $NUTSHELL_IMAGE"; exit 1 ;;
esac
case "$NUTSHELL_BAKERY_IMAGE" in
  ghcr.io/madutxo/lnd-bakery:0.22.0-beta-3@sha256:33a7246e993de79bdb16442481693a505947fa06ef18e5926aafeebd9d05a726) ;;
  *) echo "FAIL: nutshell bakery image must be the pinned lnd-bakery 0.22.0-beta-3 digest, got $NUTSHELL_BAKERY_IMAGE"; exit 1 ;;
esac
echo "✓ nutshell and bakery images pinned"

if [ "$(yq eval '.services.mint | has("ports")' "$NUTSHELL_COMPOSE")" != "false" ]; then
  echo "FAIL: nutshell mint must not publish host ports"
  exit 1
fi
if [ "$(yq eval '.services.app_proxy | has("ports")' "$NUTSHELL_COMPOSE")" != "false" ]; then
  echo "FAIL: nutshell app_proxy must not publish host ports"
  exit 1
fi
echo "✓ nutshell publishes no host ports"

for svc in macaroon_bakery mint router status; do
  if [ "$(yq eval ".services.$svc.user" "$NUTSHELL_COMPOSE" | tr -d '"')" != "1000:1000" ]; then
    echo "FAIL: nutshell $svc must run as 1000:1000"
    exit 1
  fi
  if [ "$(yq eval ".services.$svc.read_only" "$NUTSHELL_COMPOSE")" != "true" ]; then
    echo "FAIL: nutshell $svc must be read_only"
    exit 1
  fi
  if ! yq eval ".services.$svc.cap_drop[]" "$NUTSHELL_COMPOSE" | grep -qx "ALL"; then
    echo "FAIL: nutshell $svc must cap_drop ALL"
    exit 1
  fi
  if ! yq eval ".services.$svc.security_opt[]" "$NUTSHELL_COMPOSE" | grep -qx "no-new-privileges:true"; then
    echo "FAIL: nutshell $svc must set no-new-privileges"
    exit 1
  fi
done
echo "✓ nutshell containers are hardened"

if [ "$(yq eval '.services.app_proxy.environment.PROXY_AUTH_ADD' "$NUTSHELL_COMPOSE" | tr -d '"')" != "true" ]; then
  echo "FAIL: nutshell app_proxy must keep Umbrel auth enabled"
  exit 1
fi
if [ "$(yq eval '.services.app_proxy.environment.PROXY_AUTH_WHITELIST' "$NUTSHELL_COMPOSE" | tr -d '"')" != "/v1/*" ]; then
  echo "FAIL: nutshell whitelist must be exactly /v1/* (no landing page, docs or admin paths)"
  exit 1
fi
echo "✓ nutshell whitelist is the Cashu API only"

for expected in \
  "MINT_LISTEN_HOST=0.0.0.0" \
  "MINT_DATABASE=/data/mint" \
  "MINT_AUTH_DATABASE=/data/auth" \
  "MINT_LND_REST_MACAROON=/secrets/mint.macaroon" \
  "MINT_LND_REST_CERT_VERIFY=TRUE" \
  "MINT_FORWARDED_ALLOW_IPS=10.21.0.1,172.30.0.2"; do
  if ! yq eval '.services.mint.environment[]' "$NUTSHELL_COMPOSE" | grep -qx "$expected"; then
    echo "FAIL: nutshell mint environment missing $expected"
    exit 1
  fi
done
# 0.22.1-7: Umbrel stores manifest settings in settings.yml and writes only
# *saved* values into docker-compose.umbrel-user-settings.yml. A setting that
# the base compose never references therefore leaves the mint on upstream
# defaults, which is how a fresh install ran with no caps at all. Every exposed
# setting must be mapped into each service it declares.
for name in $(yq eval '.environment[].name' "$NUTSHELL_APP"); do
  for svc in $(yq eval ".environment[] | select(.name == \"$name\") | .services[]" "$NUTSHELL_APP"); do
    if ! yq eval ".services.$svc.environment[]" "$NUTSHELL_COMPOSE" 2>/dev/null | grep -qF "${name}=\${${name}"; then
      echo "FAIL: nutshell setting $name is not mapped into the $svc service"
      exit 1
    fi
  done
done
for name in $(yq eval '.environment[].name' "$NUTSHELL_APP"); do
  want=$(yq eval ".environment[] | select(.name == \"$name\") | .default" "$NUTSHELL_APP")
  for svc in $(yq eval ".environment[] | select(.name == \"$name\") | .services[]" "$NUTSHELL_APP"); do
    got=$(yq eval ".services.$svc.environment[]" "$NUTSHELL_COMPOSE" 2>/dev/null \
      | sed -n "s/^$name=\${$name:-\(.*\)}\$/\1/p" | head -1)
    if [ "$got" != "$want" ]; then
      echo "FAIL: nutshell $name in $svc falls back to '$got', manifest declares '$want'"
      exit 1
    fi
  done
done
echo "✓ nutshell settings are mapped into every declared service with the manifest defaults"
# NS-17: every NutShell database must be an absolute path under /data. The
# upstream defaults for the mint and auth ledgers are the relative "data/mint",
# which resolves inside the read-only /app and kills the mint at startup.
if yq eval '.services.mint.environment[]' "$NUTSHELL_COMPOSE" \
  | grep -E '^MINT_(AUTH_|TEST_)?DATABASE=' | grep -vq '=/data/'; then
  echo "FAIL: nutshell database paths must be absolute under /data (read-only /app)"
  exit 1
fi
if yq eval '.services.mint.environment[]' "$NUTSHELL_COMPOSE" \
  | grep -qx 'MINT_DATABASE=/data/mint' \
  && yq eval '.services.mint.environment[]' "$NUTSHELL_COMPOSE" \
  | grep -qx 'MINT_AUTH_DATABASE=/data/mint'; then
  echo "FAIL: nutshell mint and auth databases must not share one file"
  exit 1
fi
if ! grep -q 'mkdir -p "${DATA}/mint" "${DATA}/auth"' "$NUTSHELL_HOOK"; then
  echo "FAIL: nutshell pre-start must create the auth database directory"
  exit 1
fi
if yq eval '.services.mint.environment[]' "$NUTSHELL_COMPOSE" | grep -qE 'MINT_MNEMONIC|admin\.macaroon'; then
  echo "FAIL: nutshell mint must not receive the mnemonic or admin macaroon"
  exit 1
fi
if ! yq eval '.services.mint.volumes[]' "$NUTSHELL_COMPOSE" | grep -q 'tls.cert:/lnd/tls.cert:ro'; then
  echo "FAIL: nutshell mint must mount only the LND TLS certificate"
  exit 1
fi
if yq eval '.services.mint.volumes[]' "$NUTSHELL_COMPOSE" | grep -qE ':/lnd:ro|admin\.macaroon'; then
  echo "FAIL: nutshell mint must not mount the LND data directory or admin macaroon"
  exit 1
fi
echo "✓ nutshell mint uses the least-privilege macaroon"

if ! grep -q 'chown -R 1000:1000' "$NUTSHELL_HOOK"; then
  echo "FAIL: nutshell pre-start must chown data to 1000:1000"
  exit 1
fi
if ! grep -q 'umask 077' "$NUTSHELL_ENTRYPOINT"; then
  echo "FAIL: nutshell entrypoint must create the mnemonic with umask 077"
  exit 1
fi
if ! grep -q 'MINT_INFO_URLS' "$NUTSHELL_ENTRYPOINT"; then
  echo "FAIL: nutshell entrypoint must publish the onion in MINT_INFO_URLS"
  exit 1
fi
if ! grep -q 'MINT_INFO_CONTACT' "$NUTSHELL_LAUNCHER" || \
  ! grep -q 'json.loads' "$NUTSHELL_LAUNCHER"; then
  echo "FAIL: nutshell launcher must normalise MINT_INFO_CONTACT before Nutshell parses it"
  exit 1
fi
if ! grep -q 'python3 /run-mint.py' "$NUTSHELL_ENTRYPOINT"; then
  echo "FAIL: nutshell entrypoint must run hooks/run-mint.py"
  exit 1
fi
if ! grep -q 'bakemacaroon' "$NUTSHELL_BAKERY"; then
  echo "FAIL: nutshell bakery must create the macaroon with bakemacaroon"
  exit 1
fi
echo "✓ nutshell data ownership, onion publication and macaroon bakery"

if ! yq eval '.dependencies[]' "$NUTSHELL_APP" | grep -qx "lightning"; then
  echo "FAIL: nutshell must depend on lightning"
  exit 1
fi
if ! grep -q 'NutShell Mint' "$ROOT/README.md"; then
  echo "FAIL: README does not list NutShell Mint"
  exit 1
fi
if ! grep -q 'd84c8487b076c8561bc4014724807fff1038bf90f10df5f0bef55e4a0b1c0369' "$ROOT/.github/workflows/scan-nutshell.yml"; then
  echo "FAIL: scan-nutshell.yml missing the hardened nutshell digest"
  exit 1
fi
if ! grep -q '33a7246e993de79bdb16442481693a505947fa06ef18e5926aafeebd9d05a726' "$ROOT/.github/workflows/scan-nutshell.yml"; then
  echo "FAIL: scan-nutshell.yml missing the lnd-bakery digest"
  exit 1
fi
if ! grep -A8 'Trivy scan lnd bakery' "$ROOT/.github/workflows/scan-nutshell.yml" | grep -Fq "severity: 'CRITICAL,HIGH'"; then
  echo "FAIL: scan-nutshell.yml must gate the lnd-bakery at CRITICAL,HIGH (NS-26)"
  exit 1
fi
if ! grep -q '^FROM cashubtc/nutshell:0.22.1@sha256:05b536e0e3d6beee75417ece319a3f89a687d34cfb3cc12c6b19d253104b450e$' "$NUTSHELL_DOCKERFILE"; then
  echo "FAIL: nutshell Dockerfile base is not the pinned 0.22.1 digest"
  exit 1
fi
if ! grep -q 'linux-libc-dev\|--no-install-recommends upgrade' "$NUTSHELL_DOCKERFILE"; then
  echo "FAIL: nutshell Dockerfile must apply Debian security updates"
  exit 1
fi
for pkg in 'brotli==1.2.1' 'certifi==2026.10.23' 'h11==0.16.0'; do
  if ! grep -Fq "$pkg" "$NUTSHELL_DOCKERFILE"; then
    echo "FAIL: nutshell Dockerfile missing $pkg"
    exit 1
  fi
done
if ! grep -Fq 'ghcr.io/madutxo/nutshell:0.22.1-2' "$NUTSHELL_BUILD"; then
  echo "FAIL: build-nutshell.yml missing the hardened image tag"
  exit 1
fi
if ! grep -Fq 'v2/madutxo/nutshell/manifests/' "$NUTSHELL_BUILD"; then
  echo "FAIL: build-nutshell.yml missing the anonymous public pull check"
  exit 1
fi
# The bakery sidecar is self-built (0.22.1-19) so kvdb_etcd and with it
# grpc-gateway v1.16.0 (CVE-2026-37236) stay out of the image, and the
# test-only Postgres helpers plus two vulnerable pins stay out (NS-26). Guard
# the invariants that make that true.
if ! grep -Fq 'ghcr.io/madutxo/lnd-bakery:0.22.0-beta-3' "$NUTSHELL_BAKERY_BUILD"; then
  echo "FAIL: build-lnd-bakery.yml missing the bakery image tag"
  exit 1
fi
if ! grep -Fq 'v2/madutxo/lnd-bakery/manifests/' "$NUTSHELL_BAKERY_BUILD"; then
  echo "FAIL: build-lnd-bakery.yml missing the anonymous public pull check"
  exit 1
fi
if ! grep -Fq 'secrets.GHCR_PAT' "$NUTSHELL_BAKERY_BUILD"; then
  echo "FAIL: build-lnd-bakery.yml must push with GHCR_PAT"
  exit 1
fi
if ! grep -Fq "paths:" "$NUTSHELL_BAKERY_BUILD" || ! grep -Fq "madutxo-nutshell/lnd-bakery/Dockerfile" "$NUTSHELL_BAKERY_BUILD"; then
  echo "FAIL: build-lnd-bakery.yml must trigger on the bakery Dockerfile only"
  exit 1
fi
if ! grep -Fq 'LND_SOURCE_SHA256=3cbedecf548640aeefd30932eef02e6c70dab021378417dc6b2e172bee53a648' "$NUTSHELL_BAKERY_DOCKERFILE"; then
  echo "FAIL: lnd-bakery Dockerfile must pin the LND source archive sha256"
  exit 1
fi
if ! grep -Fq 'sha256sum -c -' "$NUTSHELL_BAKERY_DOCKERFILE"; then
  echo "FAIL: lnd-bakery Dockerfile must verify the LND source archive"
  exit 1
fi
if grep -E '^ARG LND_BUILD_TAGS=' "$NUTSHELL_BAKERY_DOCKERFILE" | grep -Fq 'kvdb_etcd'; then
  echo "FAIL: lnd-bakery Dockerfile must not compile with kvdb_etcd (it pulls etcd and grpc-gateway v1)"
  exit 1
fi
if ! grep -E '^ARG LND_BUILD_TAGS=' "$NUTSHELL_BAKERY_DOCKERFILE" | grep -Fq 'kvdb_sqlite'; then
  echo "FAIL: lnd-bakery Dockerfile must keep kvdb_sqlite; lnd needs a local DB"
  exit 1
fi
if grep -E '^ARG LND_BUILD_TAGS=' "$NUTSHELL_BAKERY_DOCKERFILE" | grep -Fq 'kvdb_postgres'; then
  echo "FAIL: lnd-bakery Dockerfile must not compile with kvdb_postgres (it pulls embedded-postgres test helpers)"
  exit 1
fi
if ! grep -Fq -- '-replace=github.com/lightningnetwork/lnd/sqldb=./sqldb' "$NUTSHELL_BAKERY_DOCKERFILE" \
  || ! grep -Fq -- '-replace=github.com/lightningnetwork/lnd/sqldb/v2=./sqldb/v2' "$NUTSHELL_BAKERY_DOCKERFILE"; then
  echo "FAIL: lnd-bakery Dockerfile must build the in-tree sqldb modules from the verified LND source"
  exit 1
fi
if ! grep -Fq 'rm sqldb/postgres_fixture.go sqldb/v2/postgres_fixture.go' "$NUTSHELL_BAKERY_DOCKERFILE"; then
  echo "FAIL: lnd-bakery Dockerfile must remove the test-only Postgres fixtures before building"
  exit 1
fi
if ! grep -Fq 'github.com/klauspost/compress@v1.20.2' "$NUTSHELL_BAKERY_DOCKERFILE" \
  || ! grep -Fq 'google.golang.org/grpc@v1.83.2' "$NUTSHELL_BAKERY_DOCKERFILE"; then
  echo "FAIL: lnd-bakery Dockerfile must pin the fixed compress and grpc releases (NS-26)"
  exit 1
fi
if ! grep -Fq 'go version -m' "$NUTSHELL_BAKERY_DOCKERFILE" \
  || ! grep -Fq 'jackc/pgproto3/v2' "$NUTSHELL_BAKERY_DOCKERFILE"; then
  echo "FAIL: lnd-bakery Dockerfile must assert the forbidden dependencies stay out of both binaries"
  exit 1
fi
if grep -Fq 'grpc-gateway/v1' "$NUTSHELL_BAKERY_DOCKERFILE"; then
  echo "FAIL: lnd-bakery Dockerfile must not reference grpc-gateway v1"
  exit 1
fi
if ! grep -Fq 'USER 1000:1000' "$NUTSHELL_BAKERY_DOCKERFILE"; then
  echo "FAIL: lnd-bakery Dockerfile must run as 1000:1000"
  exit 1
fi
if ! grep -Fq 'COPY --from=build /out/lncli /bin/lncli' "$NUTSHELL_BAKERY_DOCKERFILE"; then
  echo "FAIL: lnd-bakery Dockerfile must ship /bin/lncli for bakery.sh"
  exit 1
fi
if ! grep -Fq 'apk upgrade --no-cache' "$NUTSHELL_BAKERY_DOCKERFILE"; then
  echo "FAIL: lnd-bakery Dockerfile must upgrade the Alpine base packages at build"
  exit 1
fi
if ! grep -Fq 'ghcr.io/madutxo/lnd-bakery:0.22.0-beta-3' "$NUTSHELL_COMPOSE"; then
  echo "FAIL: compose must pin the self-built lnd-bakery image, not lightninglabs/lnd"
  exit 1
fi
if grep -Fq 'lightninglabs/lnd' "$NUTSHELL_COMPOSE"; then
  echo "FAIL: compose must not run the upstream lightninglabs/lnd sidecar"
  exit 1
fi

# CI-11: guard the invariants that were previously only present in the files.
if ! grep -Fq 'bakemacaroon invoices:read invoices:write offchain:read offchain:write info:read' "$NUTSHELL_BAKERY"; then
  echo "FAIL: nutshell bakery must bake the exact least-privilege permission set"
  exit 1
fi
# NS-16: remote_balance is an Amount message in indented JSON, so a comma-split
# one-line grep reads nothing and the gate silently becomes "inbound 0".
if grep -F 'remote_balance' "$NUTSHELL_BAKERY" | grep -Fq 'grep'; then
  echo "FAIL: nutshell bakery must not grep the remote_balance key line; it holds no number"
  exit 1
fi
if ! grep -Fq '"remote_balance":{"sat":"' "$NUTSHELL_BAKERY"; then
  echo "FAIL: nutshell bakery must read remote_balance.sat from the whitespace-stripped JSON"
  exit 1
fi
if ! grep -Fq 'could not read LND inbound liquidity' "$NUTSHELL_BAKERY"; then
  echo "FAIL: nutshell bakery must fail loudly instead of assuming zero inbound liquidity"
  exit 1
fi
if ! grep -Fq 'def sat_amount' "$ROOT/madutxo-nutshell/hooks/status.py"; then
  echo "FAIL: nutshell status page must read lnd Amount objects, not int() a dict"
  exit 1
fi
# NS-18: the landing page must show the whole onion address with a copy button
# and a QR code, and must not clip it the way the upstream page does.
NUTSHELL_STATUS="$ROOT/madutxo-nutshell/hooks/status.py"
NUTSHELL_NGINX="$ROOT/madutxo-nutshell/hooks/nginx.conf"
if [ ! -s "$ROOT/madutxo-nutshell/hooks/qr.js" ] || \
  ! grep -Fq 'var QRCode=function()' "$ROOT/madutxo-nutshell/hooks/qr.js"; then
  echo "FAIL: nutshell hooks/qr.js must vendor the QR encoder used by the landing page"
  exit 1
fi
if ! yq eval '.services.status.volumes[]' "$NUTSHELL_COMPOSE" | grep -q ':/qr.js:ro'; then
  echo "FAIL: nutshell status must mount hooks/qr.js read-only at /qr.js"
  exit 1
fi
if ! grep -Fq 'path == "/qr.js"' "$NUTSHELL_STATUS"; then
  echo "FAIL: nutshell status must serve /qr.js from the mounted file"
  exit 1
fi
if ! grep -Fq "script-src 'self' 'unsafe-inline'" "$NUTSHELL_STATUS"; then
  echo "FAIL: nutshell CSP must allow its own script files as well as inline script"
  exit 1
fi
if grep -q 'text-overflow' "$NUTSHELL_STATUS"; then
  echo "FAIL: nutshell landing page must never clip the onion address with an ellipsis"
  exit 1
fi
if ! grep -Fq "copy.addEventListener" "$NUTSHELL_STATUS"; then
  echo "FAIL: nutshell landing page must offer a copy button for the onion address"
  exit 1
fi
if ! grep -Fq 'drawQR(mintUrl, LOGO)' "$NUTSHELL_STATUS"; then
  echo "FAIL: nutshell landing page must render a QR code for the mint URL"
  exit 1
fi
# The page is a Python string holding JavaScript, so a Python-style block
# (`if d.mint:`) reads fine as a Python edit but kills the whole script in the
# browser and leaves the page stuck on "Checking...". No statement in that
# inline script can legitimately end with a colon.
if awk '/^<script>$/{injs=1;next} /^<\/script>$/{injs=0} injs' "$NUTSHELL_STATUS" \
  | grep -qE ':[[:space:]]*$'; then
  echo "FAIL: nutshell status page script has a line ending in ':' (Python-style block in JavaScript)"
  exit 1
fi
# 0.22.1-7: show the configured identity and the caps the mint is enforcing,
# taken from /v1/info rather than from a label in the page.
if ! grep -Fq '"contact": contacts' "$NUTSHELL_STATUS" || \
  ! grep -Fq '"limits": limits' "$NUTSHELL_STATUS" || \
  ! grep -Fq 'ownerRow' "$NUTSHELL_STATUS" || \
  ! grep -Fq 'limitText' "$NUTSHELL_STATUS"; then
  echo "FAIL: nutshell status must render the NUT-06 contact and the effective mint/melt limits"
  exit 1
fi
# 0.22.1-14: the dashboard must not ask the mint for /v1/info on every
# refresh. The mint's elastic rate-limit window never closes while hits keep
# arriving, so a steady poller pins its own key (MUTXO-NS-21).
if ! grep -Fq 'MINT_INFO_TTL = 300.0' "$NUTSHELL_STATUS" || \
  ! grep -Fq '_mint_info.update(at=now, value=value, error=None)' "$NUTSHELL_STATUS"; then
  echo "FAIL: nutshell status must cache /v1/info instead of polling the mint on every refresh"
  exit 1
fi
if grep -Fq 'innerHTML' "$NUTSHELL_STATUS"; then
  echo "FAIL: nutshell status must render settings text with textContent, not innerHTML"
  exit 1
fi
if ! grep -Fq "el('title').textContent = d.mint.name" "$NUTSHELL_STATUS"; then
  echo "FAIL: nutshell status must use the configured mint name as its heading"
  exit 1
fi
if ! grep -A5 'location = / {' "$NUTSHELL_NGINX" | grep -q 'proxy_pass http://status:8080'; then
  echo "FAIL: nutshell nginx must serve the status page as the landing page, not the mint's clipped one"
  exit 1
fi
if ! grep -A5 'location = /qr.js {' "$NUTSHELL_NGINX" | grep -q 'proxy_pass http://status:8080'; then
  echo "FAIL: nutshell nginx must proxy /qr.js to the status container"
  exit 1
fi
# MUTXO-NS-22: the page is not for Tor. The gateway preserves Host and sets
# X-Forwarded-Host, so either one names the onion and must return 404 for the
# page locations while /v1/ stays public.
if ! grep -Fq 'map "$host|$http_x_forwarded_host" $page_is_onion' "$NUTSHELL_NGINX"; then
  echo "FAIL: nutshell nginx must detect the onion host"
  exit 1
fi
if [ "$(grep -c 'if ($page_is_onion)' "$NUTSHELL_NGINX")" -lt 5 ]; then
  echo "FAIL: nutshell nginx must block the page and its assets on an onion host"
  exit 1
fi
if grep -Fq 'onchain:write' "$NUTSHELL_BAKERY"; then
  echo "FAIL: nutshell bakery must not grant onchain spend permission"
  exit 1
fi
# MUTXO-NS-08: the status container reads GetInfo and ChannelBalance only. It
# must not receive the macaroon that can pay, and it must not mount /secrets.
if ! grep -Fq 'bakemacaroon info:read offchain:read' "$NUTSHELL_BAKERY"; then
  echo "FAIL: nutshell bakery must bake a read-only status macaroon"
  exit 1
fi
if ! yq eval '.services.status.environment[]' "$NUTSHELL_COMPOSE" | grep -qx 'MINT_LND_REST_MACAROON=/data/status.macaroon'; then
  echo "FAIL: nutshell status must use the read-only /data/status.macaroon"
  exit 1
fi
if ! yq eval '.services.mint.volumes[]' "$NUTSHELL_COMPOSE" | grep -q ':/secrets:ro'; then
  echo "FAIL: nutshell mint must mount the paying macaroon from /secrets"
  exit 1
fi
if yq eval '.services.status.volumes[]' "$NUTSHELL_COMPOSE" | grep -q '/secrets'; then
  echo "FAIL: nutshell status must not mount the paying macaroon directory"
  exit 1
fi
if ! grep -Fq 'SECRETS="${APP_DATA_DIR}/secrets"' "$NUTSHELL_HOOK"; then
  echo "FAIL: nutshell pre-start must create the secrets directory outside /data"
  exit 1
fi
# MUTXO-NS-10: a consistent SQLite copy for host backups.
if ! grep -Fq 'SNAPSHOT_INTERVAL = 300' "$NUTSHELL_LAUNCHER"; then
  echo "FAIL: nutshell launcher must snapshot the database every 300 s"
  exit 1
fi
if ! grep -Fq 'src.backup(dst)' "$NUTSHELL_LAUNCHER" || \
  ! grep -Fq 'PRAGMA integrity_check' "$NUTSHELL_LAUNCHER"; then
  echo "FAIL: nutshell launcher must use sqlite backup() and verify the copy"
  exit 1
fi
if ! yq eval '.backupIgnore[]' "$NUTSHELL_APP" | grep -qx 'data/backup/.tmp'; then
  echo "FAIL: nutshell backupIgnore must exclude the snapshot temp directory"
  exit 1
fi
for expected in \
  "MINT_RATE_LIMIT_PROXY_TRUST=TRUE" \
  "MINT_FORWARDED_ALLOW_IPS=10.21.0.1,172.30.0.2"; do
  if ! yq eval '.services.mint.environment[]' "$NUTSHELL_COMPOSE" | grep -qx "$expected"; then
    echo "FAIL: nutshell mint environment missing $expected"
    exit 1
  fi
done
if [ "$(yq eval '.services.macaroon_bakery | has("ports")' "$NUTSHELL_COMPOSE")" != "false" ]; then
  echo "FAIL: nutshell macaroon bakery must not publish host ports"
  exit 1
fi
if ! yq eval '.services.macaroon_bakery.volumes[]' "$NUTSHELL_COMPOSE" | grep -q ':/lnd:ro'; then
  echo "FAIL: nutshell bakery must mount the LND data directory read-only"
  exit 1
fi
for pair in \
  'MINT_WATCHDOG_ENABLED:false' \
  'MINT_WATCHDOG_IGNORE_MISMATCH:false' \
  'MINT_RATE_LIMIT:true' \
  'MINT_GLOBAL_RATE_LIMIT_PER_MINUTE:600' \
  'MINT_TRANSACTION_RATE_LIMIT_PER_MINUTE:120'; do
  name="${pair%%:*}"
  want="${pair#*:}"
  got=$(yq eval ".environment[] | select(.name == \"$name\") | .default" "$NUTSHELL_APP" 2>/dev/null | tr -d '"' | tr -d '[:space:]')
  if [ "$got" != "$want" ]; then
    echo "FAIL: nutshell $name default must be $want, got $got"
    exit 1
  fi
done
if grep -Eq '^[[:space:]]*CVE-' "$ROOT/madutxo-nutshell/.trivyignore"; then
  echo "FAIL: nutshell .trivyignore must stay free of CVE suppressions"
  exit 1
fi
if ! grep -Fq 'Log in to GHCR' "$ROOT/.github/workflows/scan-nutshell.yml"; then
  echo "FAIL: scan-nutshell.yml missing GHCR login"
  exit 1
fi
# Scans must never hold the package-write PAT: a scheduled scan only reads,
# so every scan-*.yml logs in with the read-only GITHUB_TOKEN or stays
# anonymous. Pin it so a regression fails lint, not only a scan.
for wf in "$ROOT"/.github/workflows/scan-*.yml; do
  if grep -Fq 'GHCR_PAT' "$wf"; then
    echo "FAIL: $(basename "$wf") must not use GHCR_PAT; use GITHUB_TOKEN with packages: read"
    exit 1
  fi
  if grep -Fq 'Log in to GHCR' "$wf" && ! grep -Fq 'secrets.GITHUB_TOKEN' "$wf"; then
    echo "FAIL: $(basename "$wf") logs in to GHCR without GITHUB_TOKEN"
    exit 1
  fi
done
echo "✓ scans never use the package-write PAT"
echo "✓ nutshell manifest, hardened build, rate limits and scan wiring"
echo "✓ nutshell least-privilege bakery and suppression policy"

# Read-only dashboard and LND readiness gate.
if [ "$(yq eval '.services.app_proxy.environment.APP_HOST' "$NUTSHELL_COMPOSE" | tr -d '"')" != "madutxo-nutshell_router_1" ]; then
  echo "FAIL: nutshell app_proxy must target the router service"
  exit 1
fi
NUTSHELL_ROUTER_IMAGE=$(yq eval '.services.router.image' "$NUTSHELL_COMPOSE")
case "$NUTSHELL_ROUTER_IMAGE" in
  nginx:1.30.9-alpine@sha256:83cc137be6094da4a311e2882a048eb15d463ff06250f4c05dd611d27468bdce) ;;
  *) echo "FAIL: nutshell router must use the pinned nginx image"; exit 1 ;;
esac
if [ "$(yq eval '.services.status.image' "$NUTSHELL_COMPOSE")" != "$NUTSHELL_IMAGE" ]; then
  echo "FAIL: nutshell status service must reuse the pinned mint image"
  exit 1
fi
for svc in router status; do
  if [ "$(yq eval ".services.$svc | has(\"ports\")" "$NUTSHELL_COMPOSE")" != "false" ]; then
    echo "FAIL: nutshell $svc must not publish host ports"
    exit 1
  fi
done
[ -s "$ROOT/madutxo-nutshell/hooks/nginx.conf" ] || { echo "FAIL: nutshell nginx.conf missing"; exit 1; }
[ -s "$ROOT/madutxo-nutshell/hooks/status.py" ] || { echo "FAIL: nutshell status.py missing"; exit 1; }
for needle in 'synced_to_chain' 'remote_balance' 'MINT_MIN_INBOUND_SAT' 'active'; do
  if ! grep -Fq "$needle" "$NUTSHELL_BAKERY"; then
    echo "FAIL: nutshell readiness gate missing $needle"
    exit 1
  fi
done
if ! grep -q 'name: MINT_MIN_INBOUND_SAT' "$NUTSHELL_APP"; then
  echo "FAIL: nutshell manifest missing MINT_MIN_INBOUND_SAT setting"
  exit 1
fi
if ! grep -Fq '/status' "$NUTSHELL_APP"; then
  echo "FAIL: nutshell manifest must document the status dashboard"
  exit 1
fi
echo "✓ nutshell status dashboard and LND readiness gate"

# 0.22.1-8 / NS-19: a saved setting that was cleared arrives as "". Pydantic
# rejects "" for an int or a bool and loguru rejects an unknown level, so the
# mint restart-looped. The launcher replaces unusable values with the declared
# default; those literals must match the manifest.
if ! yq eval '.services.mint.volumes[]' "$NUTSHELL_COMPOSE" | grep -q 'run-mint.py:/run-mint.py:ro'; then
  echo "FAIL: nutshell mint must mount hooks/run-mint.py read-only"
  exit 1
fi
for name in MINT_INFO_NAME MINT_INFO_DESCRIPTION MINT_MAX_MINT_BOLT11_SAT \
  MINT_MAX_MELT_BOLT11_SAT MINT_MAX_BALANCE MINT_INPUT_FEE_PPK \
  MINT_GLOBAL_RATE_LIMIT_PER_MINUTE MINT_TRANSACTION_RATE_LIMIT_PER_MINUTE \
  MINT_RATE_LIMIT MINT_WATCHDOG_ENABLED MINT_WATCHDOG_IGNORE_MISMATCH; do
  want=$(yq eval ".environment[] | select(.name == \"$name\") | .default" "$NUTSHELL_APP")
  if ! grep -Fq "\"$name\": \"$want\"" "$NUTSHELL_LAUNCHER"; then
    echo "FAIL: nutshell launcher default for $name is not the manifest value '$want'"
    exit 1
  fi
done
LOG_LEVEL_DEFAULT=$(yq eval '.environment[] | select(.name == "LOG_LEVEL") | .default' "$NUTSHELL_APP")
BALANCE_DEFAULT=$(yq eval '.environment[] | select(.name == "MINT_MAX_BALANCE") | .default' "$NUTSHELL_APP")
if ! grep -Fq "raw = \"$LOG_LEVEL_DEFAULT\"" "$NUTSHELL_LAUNCHER"; then
  echo "FAIL: nutshell launcher LOG_LEVEL fallback must be the manifest default"
  exit 1
fi
if ! grep -Fq "or \"$BALANCE_DEFAULT\"" "$NUTSHELL_STATUS"; then
  echo "FAIL: nutshell status balance cap fallback must be the manifest default"
  exit 1
fi
if ! grep -Fq 'LOG_LEVELS' "$NUTSHELL_LAUNCHER" || \
  ! grep -Fq 'KEEP_LEVELS = ("WARNING", "ERROR", "CRITICAL")' "$NUTSHELL_LAUNCHER"; then
  echo "FAIL: nutshell launcher must validate LOG_LEVEL and persist warnings and errors only"
  exit 1
fi
if ! grep -Fq 'LOG_MAX_BYTES = 1024 * 1024' "$NUTSHELL_LAUNCHER" || \
  ! grep -Fq '0o600' "$NUTSHELL_LAUNCHER"; then
  echo "FAIL: nutshell launcher must bound its log at 1 MiB and create it 0600"
  exit 1
fi
if ! grep -Fq 'send_signal' "$NUTSHELL_LAUNCHER" || \
  ! grep -Fq 'proc.wait()' "$NUTSHELL_LAUNCHER"; then
  echo "FAIL: nutshell launcher must forward signals and exit with the mint's code"
  exit 1
fi
if ! grep -Eq 'mkdir -p .*\$\{DATA\}/logs' "$NUTSHELL_HOOK"; then
  echo "FAIL: nutshell pre-start must create the log directory"
  exit 1
fi
# The read-only views must never write, must never open the mint's own file,
# and must never read key or proof material from the database. The mint leaves
# only mint.sqlite3 between requests, and a read-only open of a WAL database
# with no -shm beside it fails on the :ro mount, so the reader works on a copy.
if ! grep -Fq 'DB_SCRATCH = "/tmp/mint-db"' "$NUTSHELL_STATUS" || \
  ! grep -Fq 'shutil.copyfile(MINT_DB, target)' "$NUTSHELL_STATUS" || \
  ! grep -Fq 'db_snapshot()' "$NUTSHELL_STATUS"; then
  echo "FAIL: nutshell status must read a copy of the mint database in tmpfs"
  exit 1
fi
if grep -Fq 'sqlite3.connect("file:" + MINT_DB' "$NUTSHELL_STATUS"; then
  echo "FAIL: nutshell status must never open the read-only mint database directly"
  exit 1
fi
if grep -E '(INSERT|UPDATE|DELETE|DROP|ALTER|ATTACH|PRAGMA)' "$NUTSHELL_STATUS"; then
  echo "FAIL: nutshell status must not issue write or pragma SQL"
  exit 1
fi
if grep 'SELECT' "$NUTSHELL_STATUS" | grep -q 'paid'; then
  echo "FAIL: nutshell SQL must use state, which replaced paid and issued in 0.22.1"
  exit 1
fi
if grep 'SELECT' "$NUTSHELL_STATUS" | grep -Eiq 'seed|proof|request'; then
  echo "FAIL: nutshell status must not select seed, proof or invoice columns"
  exit 1
fi
if grep -Eiq 'select[[:space:]]+\*' "$NUTSHELL_STATUS"; then
  echo "FAIL: nutshell status must list columns explicitly, never SELECT *"
  exit 1
fi
for needle in LOG_TAIL_BYTES LOG_TAIL_LINES renderActivity renderKeysets renderLog; do
  if ! grep -Fq "$needle" "$NUTSHELL_STATUS"; then
    echo "FAIL: nutshell status is missing $needle"
    exit 1
  fi
done
if ! grep -Fq '/tmp:size=32m' "$NUTSHELL_COMPOSE"; then
  echo "FAIL: nutshell status needs /tmp headroom for the database copy"
  exit 1
fi
if ! yq eval '.services.status.environment[]' "$NUTSHELL_COMPOSE" | grep -qx 'MINT_DB=/data/mint/mint.sqlite3' || \
  ! yq eval '.services.status.environment[]' "$NUTSHELL_COMPOSE" | grep -qx 'LOG_FILE=/data/logs/mint.log'; then
  echo "FAIL: nutshell status must read the database and log at their fixed /data paths"
  exit 1
fi
# LL-01: a local redirect behind Umbrel's TLS terminator must stay relative.
if ! grep -Fq 'absolute_redirect off;' "$NUTSHELL_NGINX"; then
  echo "FAIL: nutshell nginx must set absolute_redirect off (LL-01)"
  exit 1
fi
# MUTXO-NS-20: the mint keys its rate limiter on the first X-Forwarded-For
# entry, so the router must hand it the peer it resolved itself. Appending the
# client's own chain let a single burst pin the status container's address and
# leave the landing page's mint panel locked out for hours.
if grep -Fq 'proxy_add_x_forwarded_for' "$NUTSHELL_NGINX"; then
  echo "FAIL: nutshell nginx must not append a client-supplied X-Forwarded-For"
  exit 1
fi
for needle in 'set_real_ip_from 10.21.0.1;' 'real_ip_recursive on;' 'proxy_set_header X-Forwarded-For $remote_addr;'; do
  if ! grep -Fq "$needle" "$NUTSHELL_NGINX"; then
    echo "FAIL: nutshell nginx is missing $needle (MUTXO-NS-20)"
    exit 1
  fi
done
# MUTXO-NS-05: invoice creation is the one public call that spends LND work.
# The router keeps an exact-match backstop on it, keyed on the address it
# resolved itself, and leaves the rest of /v1/ to the mint's own limiter.
if ! grep -Fq 'limit_req_zone $binary_remote_addr zone=quote_create:1m rate=120r/m;' "$NUTSHELL_NGINX"; then
  echo "FAIL: nutshell nginx must declare the quote_create limit zone (MUTXO-NS-05)"
  exit 1
fi
for path in /v1/mint/quote/bolt11 /v1/melt/quote/bolt11; do
  block="$(awk -v p="location = $path {" 'index($0,p)>0{f=1} f{print} f&&/^    }$/{exit}' "$NUTSHELL_NGINX")"
  if [ -z "$block" ]; then
    echo "FAIL: nutshell nginx needs an exact-match location for $path (MUTXO-NS-05)"
    exit 1
  fi
  for needle in 'limit_req zone=quote_create burst=20 nodelay;' 'limit_req_status 429;' 'proxy_pass http://mint:3338;'; do
    if ! printf '%s\n' "$block" | grep -Fq "$needle"; then
      echo "FAIL: $path is missing $needle (MUTXO-NS-05)"
      exit 1
    fi
  done
done
if awk '/^    location \/v1\/ \{/{f=1} f{print} f&&/^    }$/{exit}' "$NUTSHELL_NGINX" | grep -Fq 'limit_req '; then
  echo "FAIL: the /v1/ prefix must not be rate limited by the router (MUTXO-NS-05)"
  exit 1
fi
# MUTXO-NS-24: the mint trusts CF-Connecting-IP ahead of X-Forwarded-For, so
# every location that reaches the mint must drop it; otherwise a client picks
# its own rate-limit key (unlimited requests, or another client's bucket).
for spec in '= /v1/mint/quote/bolt11' '= /v1/melt/quote/bolt11' '/v1/'; do
  block="$(awk -v p="location $spec {" 'index($0,p)>0{f=1} f{print} f&&/^    }$/{exit}' "$NUTSHELL_NGINX")"
  if [ -z "$block" ]; then
    echo "FAIL: nutshell nginx has no location $spec (MUTXO-NS-24)"
    exit 1
  fi
  if ! printf '%s\n' "$block" | grep -Fq 'proxy_set_header CF-Connecting-IP "";'; then
    echo "FAIL: location $spec must clear CF-Connecting-IP (MUTXO-NS-24)"
    exit 1
  fi
done
echo "✓ nutshell settings sanitiser, read-only activity and bounded log"

# 0.22.1-8 visual identity: one vendored Cashu mark, served same-origin, drawn
# inside the QR at level H and embedded in the Umbrel icon the same way
# madutxo-liquid-electrs embeds its badge (clipped image plus a ring).
NUTSHELL_LOGO="$ROOT/madutxo-nutshell/hooks/cashu-logo.png"
NUTSHELL_ICON="$ROOT/madutxo-nutshell/icon.svg"
if [ ! -s "$NUTSHELL_LOGO" ]; then
  echo "FAIL: nutshell hooks/cashu-logo.png missing"
  exit 1
fi
if [ "$(od -An -tx1 -N8 "$NUTSHELL_LOGO" | tr -d ' \n')" != "89504e470d0a1a0a" ]; then
  echo "FAIL: nutshell Cashu mark must be a PNG"
  exit 1
fi
if [ "$(wc -c < "$NUTSHELL_LOGO")" -gt 65536 ]; then
  echo "FAIL: nutshell Cashu mark must stay under 64 KB"
  exit 1
fi
if ! yq eval '.services.status.volumes[]' "$NUTSHELL_COMPOSE" | grep -q 'cashu-logo.png:/cashu-logo.png:ro'; then
  echo "FAIL: nutshell status must mount hooks/cashu-logo.png read-only"
  exit 1
fi
if ! grep -Fq 'location = /cashu-logo.png' "$NUTSHELL_NGINX"; then
  echo "FAIL: nutshell nginx must route /cashu-logo.png"
  exit 1
fi
for needle in cashu-logo.png drawImage roundRect LOGO_FILE; do
  if ! grep -Fq "$needle" "$NUTSHELL_STATUS"; then
    echo "FAIL: nutshell status is missing $needle (Cashu mark in nav and QR)"
    exit 1
  fi
done
if ! grep -Fq 'const mintUrl = onion;' "$NUTSHELL_STATUS"; then
  echo "FAIL: nutshell must use the API's full http mint URL, never prefix it again"
  exit 1
fi
if grep -Fq "'http://' + onion" "$NUTSHELL_STATUS"; then
  echo "FAIL: nutshell would build http://http://<onion> again"
  exit 1
fi
if ! grep -Fq 'xlink:href="data:image/png;base64,' "$NUTSHELL_ICON"; then
  echo "FAIL: nutshell icon must embed the Cashu mark as a data URI"
  exit 1
fi
if grep -qE 'xlink:href="https?://' "$NUTSHELL_ICON"; then
  echo "FAIL: nutshell icon must not load a remote image"
  exit 1
fi
if [ "$(sed -n 's/.*xlink:href="data:image\/png;base64,\(.*\)".*/\1/p' "$NUTSHELL_ICON")" != "$(base64 < "$NUTSHELL_LOGO" | tr -d '\n')" ]; then
  echo "FAIL: nutshell icon badge is not the vendored Cashu logo"
  exit 1
fi
echo "✓ nutshell Cashu mark in the icon, the nav and the QR centre"
# The page is Python holding JavaScript plus a JSON payload, and 0.22.1-6
# shipped a browser-only syntax error. Parse both in CI when the toolchain has
# the interpreter; the dev box may not.
if command -v python3 >/dev/null 2>&1; then
  python3 - "$NUTSHELL_STATUS" "$NUTSHELL_LAUNCHER" <<'PY'
import sys

for path in sys.argv[1:]:
    with open(path, encoding="utf-8") as handle:
        compile(handle.read(), path, "exec")
print("python hooks compile")
PY
fi
if command -v node >/dev/null 2>&1; then
  # node 20+ refuses --check on a file without a .js extension, so the temp
  # path must end in .js. Its own message is printed on failure: without it the
  # only output is this guard's FAIL line, which says nothing about the cause.
  JS_DIR="$(mktemp -d)" || { echo "FAIL: cannot create a temp dir for node --check"; exit 1; }
  awk '/^<script>$/{injs=1;next} /^<\/script>$/{injs=0} injs' "$NUTSHELL_STATUS" > "$JS_DIR/page.js"
  if ! node --check "$JS_DIR/page.js" > "$JS_DIR/node.log" 2>&1; then
    sed -n '1,4p' "$JS_DIR/node.log" >&2
    rm -rf "$JS_DIR"
    echo "FAIL: nutshell status page JavaScript does not parse"
    exit 1
  fi
  rm -rf "$JS_DIR"
  echo "✓ nutshell status page JavaScript parses"
fi

echo "--- LibreTranslate guard checks ---"
sh "$ROOT/scripts/lint-libretranslate.sh" || exit 1

echo "All lint checks passed"
# Historical regression tests (informational, not failing)
echo "--- Historical checks (should fail on old configs) ---"
for rev in HEAD~3 HEAD~2 HEAD~1; do
  if git cat-file -e "$rev:madutxo-liquid-electrs/docker-compose.yml" 2>/dev/null; then
    echo "Testing $rev..."
    git show "$rev:madutxo-liquid-electrs/docker-compose.yml" 2>/dev/null | grep -q '"3000:3000"' && echo "  $rev: would FAIL Host 3000 (expected for old)" || echo "  $rev: PASS Host 3000"
  fi
done
