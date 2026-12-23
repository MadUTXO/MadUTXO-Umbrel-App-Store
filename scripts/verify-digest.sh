#!/bin/sh
set -e
ROOT="${LINT_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
COMPOSE="$ROOT/madutxo-liquid-electrs/docker-compose.yml"
DOCKERFILE="$ROOT/madutxo-liquid-electrs/Dockerfile"
APP_YML="$ROOT/madutxo-liquid-electrs/umbrel-app.yml"
ONIONATOR_COMPOSE="$ROOT/madutxo-onionator/docker-compose.yml"
ONIONATOR_APP="$ROOT/madutxo-onionator/umbrel-app.yml"
ONIONATOR_IMAGE=$(grep -E "image: ghcr.io/madutxo/onionator:" "$ONIONATOR_COMPOSE" | head -n1 | awk '{print $2}' | tr -d '"')
ONIONATOR_BASE=$(grep -E '^FROM golang:' "$ROOT/madutxo-onionator/Dockerfile" | head -n1 | awk '{print $2}' | tr -d '"')
NUTSHELL_COMPOSE="$ROOT/madutxo-nutshell/docker-compose.yml"
NUTSHELL_APP="$ROOT/madutxo-nutshell/umbrel-app.yml"
NUTSHELL_IMAGE=$(grep -E "image: ghcr.io/madutxo/nutshell:" "$NUTSHELL_COMPOSE" | head -n1 | awk '{print $2}' | tr -d '"')
NUTSHELL_BAKERY_IMAGE=$(grep -E "image: ghcr.io/madutxo/lnd-bakery:" "$NUTSHELL_COMPOSE" | head -n1 | awk '{print $2}' | tr -d '"')

echo "Verifying digest pin for madutxo-liquid-electrs..."

# 1. Extract image from compose (should be pinned with @sha256:)
IMAGE=$(grep -E "image: ghcr.io/madutxo/electrs-liquid:" "$COMPOSE" | head -n1 | awk '{print $2}' | tr -d '"')
echo "Compose image: $IMAGE"
case "$IMAGE" in
  *@sha256:* ) echo "✓ Compose image pinned" ;;
  *) echo "FAIL: Compose image not pinned with @sha256:"; exit 1 ;;
esac

# 2. Verify a pinned digest actually resolves in its registry.
#    rc 0 = exists, 1 = definitively missing (FAIL), 2 = could not verify (WARN).
#    A 404 is a hard failure: a well-formed but unpublished digest must not pass.
#    A network/token problem is only a warning so a registry outage cannot redden CI.
verify_manifest() {
  v_img="$1"
  v_digest="${v_img##*@}"
  case "$v_digest" in sha256:*) ;; *) echo "  ! no sha256 digest"; return 2 ;; esac

  v_ref="${v_img%%@*}"
  v_reg="docker.io"
  v_repo="$v_ref"
  case "$v_ref" in
    */*)
      v_first="${v_ref%%/*}"
      case "$v_first" in
        *.*|*:*|localhost) v_reg="$v_first"; v_repo="${v_ref#*/}" ;;
      esac
      ;;
  esac
  v_repo="${v_repo%%:*}"

  if [ "$v_reg" = "docker.io" ]; then
    case "$v_repo" in */*) ;; *) v_repo="library/$v_repo" ;; esac
    v_tokurl="https://auth.docker.io/token?service=registry.docker.io&scope=repository:${v_repo}:pull"
    v_murl="https://registry-1.docker.io/v2/${v_repo}/manifests/${v_digest}"
  else
    v_tokurl="https://${v_reg}/token?scope=repository:${v_repo}:pull&service=${v_reg}"
    v_murl="https://${v_reg}/v2/${v_repo}/manifests/${v_digest}"
  fi

  v_token=$(curl -fsSL "$v_tokurl" 2>/dev/null | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
  if [ -z "$v_token" ]; then echo "  $v_reg/$v_repo: no anonymous token"; return 2; fi

  v_code=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $v_token" \
    -H 'Accept: application/vnd.oci.image.index.v1+json' \
    -H 'Accept: application/vnd.docker.distribution.manifest.list.v2+json' \
    -H 'Accept: application/vnd.oci.image.manifest.v1+json' \
    -H 'Accept: application/vnd.docker.distribution.manifest.v2+json' "$v_murl" 2>/dev/null)
  case "$v_code" in
    200) echo "  ✓ $v_reg/$v_repo digest exists"; return 0 ;;
    404) echo "  FAIL: $v_reg/$v_repo digest not found (unpublished or wrong digest)"; return 1 ;;
    *)   echo "  ⚠ $v_reg/$v_repo unverifiable (http=$v_code)"; return 2 ;;
  esac
}

# Verify every pinned image across the store. Sets VM_FAIL=1 if any digest is
# definitively missing, VM_WARN=1 if any could not be verified (network/token).
verify_all_manifests() {
  VM_FAIL=0
  VM_WARN=0
  for vm_image in \
    "$IMAGE" \
    "$LIBRE_IMAGE" \
    "$TORLINK_IMAGE" \
    "$ROUTSTRD_IMAGE" \
    "$ONIONATOR_IMAGE" \
    "$ONIONATOR_BASE" \
    "$NUTSHELL_IMAGE" \
    "$NUTSHELL_BAKERY_IMAGE" \
    "$RUSTDESK_IMAGE"; do
    echo "Checking manifest: $vm_image"
    vm_rc=0
    verify_manifest "$vm_image" || vm_rc=$?
    case "$vm_rc" in
      1) VM_FAIL=1 ;;
      2) VM_WARN=1 ;;
    esac
  done
}

# 3. Verify Dockerfile ELECTRS_SHA matches umbrel-app version intent
SHA=$(grep -E "ARG ELECTRS_SHA=" "$DOCKERFILE" | cut -d= -f2 | tr -d '"' | head -n1)
echo "Dockerfile ELECTRS_SHA: $SHA"
if [ -z "$SHA" ]; then echo "FAIL: ELECTRS_SHA not found in Dockerfile"; exit 1; fi
echo "✓ Dockerfile ELECTRS_SHA present"

# 4. Verify the umbrel-app version pairs with the intended image series
VERSION=$(grep -E '^version: "' "$APP_YML" | head -n1 | cut -d'"' -f2)
echo "Umbrel app version: $VERSION"
IMAGE_TAG=$(echo "$IMAGE" | sed -n 's/.*electrs-liquid:\(.*\)@.*/\1/p')
echo "Image tag: $IMAGE_TAG"
# The app version series is independent of the image series; just ensure not latest.
if echo "$IMAGE" | grep -q ":latest"; then echo "FAIL: Image uses latest tag"; exit 1; fi
echo "✓ Image not latest"
# The app version (1.0.x) pairs with image 0.6.x. Guard against a typo that
# silently points the app at a different image series.
case "$VERSION" in
  1.0.*)
    case "$IMAGE_TAG" in
      0.6.*) echo "✓ App $VERSION maps to image $IMAGE_TAG" ;;
      *) echo "FAIL: App $VERSION should map to a 0.6.x image, got $IMAGE_TAG"; exit 1 ;;
    esac
    ;;
esac

echo "--- LibreTranslate digest ---"
LIBRE_COMPOSE="$ROOT/madutxo-libretranslate/docker-compose.yml"
LIBRE_IMAGE=$(grep -E "image: ghcr.io/madutxo/libretranslate:" "$LIBRE_COMPOSE" | head -n1 | awk '{print $2}' | tr -d '"')
echo "LibreTranslate image: $LIBRE_IMAGE"
case "$LIBRE_IMAGE" in
  *@sha256:* ) echo "✓ LibreTranslate pinned" ;;
  *) echo "FAIL: LibreTranslate not pinned"; exit 1 ;;
esac
if echo "$LIBRE_IMAGE" | grep -q ":latest"; then echo "FAIL: LibreTranslate latest"; exit 1; fi
echo "✓ LibreTranslate not latest"
LIBRE_VERSION=$(grep -E '^version: "' "$ROOT/madutxo-libretranslate/umbrel-app.yml" | head -n1 | cut -d'"' -f2)
LIBRE_IMAGE_TAG=$(echo "$LIBRE_IMAGE" | sed -n 's/.*libretranslate:\(.*\)@.*/\1/p')
LIBRE_APP_SERIES=$(echo "$LIBRE_VERSION" | cut -d. -f1-2)
LIBRE_TAG_SERIES=$(echo "$LIBRE_IMAGE_TAG" | cut -d. -f1-2)
echo "LibreTranslate app version: $LIBRE_VERSION (image tag $LIBRE_IMAGE_TAG)"
if [ "$LIBRE_APP_SERIES" != "$LIBRE_TAG_SERIES" ]; then echo "FAIL: LibreTranslate app version and image series differ"; exit 1; fi
echo "✓ LibreTranslate version stays in the image series"

echo "--- torlink digest ---"
TORLINK_COMPOSE="$ROOT/madutxo-torlink/docker-compose.yml"
TORLINK_APP="$ROOT/madutxo-torlink/umbrel-app.yml"
TORLINK_IMAGE=$(grep -E "image: ghcr.io/madutxo/torlink:" "$TORLINK_COMPOSE" | head -n1 | awk '{print $2}' | tr -d '"')
echo "torlink image: $TORLINK_IMAGE"
case "$TORLINK_IMAGE" in
  *@sha256:* ) echo "✓ torlink image pinned" ;;
  *) echo "FAIL: torlink image not pinned with @sha256:"; exit 1 ;;
esac
if echo "$TORLINK_IMAGE" | grep -q ":latest"; then echo "FAIL: torlink image uses latest"; exit 1; fi
echo "✓ torlink image not latest"
case "$TORLINK_IMAGE" in
  *@sha256:0000000000000000000000000000000000000000000000000000000000000000)
    echo "FAIL: torlink image uses the unpublished placeholder digest; publish the image and pin the real manifest-list digest";
    exit 1 ;;
esac
TORLINK_VERSION=$(grep -E '^version: "' "$TORLINK_APP" | head -n1 | cut -d'"' -f2)
TORLINK_IMAGE_TAG=$(echo "$TORLINK_IMAGE" | sed -n 's/.*torlink:\(.*\)@.*/\1/p')
TORLINK_APP_SERIES=$(echo "$TORLINK_VERSION" | cut -d. -f1-2)
TORLINK_TAG_SERIES=$(echo "$TORLINK_IMAGE_TAG" | cut -d. -f1-2)
echo "torlink app version: $TORLINK_VERSION"
echo "torlink image tag: $TORLINK_IMAGE_TAG"
if [ "$TORLINK_APP_SERIES" != "$TORLINK_TAG_SERIES" ]; then echo "FAIL: torlink app version and image series differ"; exit 1; fi
echo "✓ torlink version stays in the image series"

echo "--- routstrd digest ---"
ROUTSTRD_COMPOSE="$ROOT/madutxo-routstrd/docker-compose.yml"
ROUTSTRD_APP="$ROOT/madutxo-routstrd/umbrel-app.yml"
ROUTSTRD_IMAGE=$(grep -E "image: ghcr.io/madutxo/routstrd:" "$ROUTSTRD_COMPOSE" | head -n1 | awk '{print $2}' | tr -d '"')
echo "routstrd image: $ROUTSTRD_IMAGE"
case "$ROUTSTRD_IMAGE" in
  *@sha256:* ) echo "✓ routstrd image pinned" ;;
  *) echo "FAIL: routstrd image not pinned with @sha256:"; exit 1 ;;
esac
if echo "$ROUTSTRD_IMAGE" | grep -q ":latest"; then echo "FAIL: routstrd image uses latest"; exit 1; fi
echo "✓ routstrd image not latest"
case "$ROUTSTRD_IMAGE" in
  *@sha256:0000000000000000000000000000000000000000000000000000000000000000)
    echo "FAIL: routstrd image uses the unpublished placeholder digest; publish the image and pin the real manifest-list digest";
    exit 1 ;;
esac
ROUTSTRD_VERSION=$(grep -E '^version: "' "$ROUTSTRD_APP" | head -n1 | cut -d'"' -f2)
ROUTSTRD_IMAGE_TAG=$(echo "$ROUTSTRD_IMAGE" | sed -n 's/.*routstrd:\(.*\)@.*/\1/p')
ROUTSTRD_APP_SERIES=$(echo "$ROUTSTRD_VERSION" | cut -d. -f1-2)
ROUTSTRD_TAG_SERIES=$(echo "$ROUTSTRD_IMAGE_TAG" | cut -d. -f1-2)
echo "routstrd app version: $ROUTSTRD_VERSION"
echo "routstrd image tag: $ROUTSTRD_IMAGE_TAG"
if [ "$ROUTSTRD_APP_SERIES" != "$ROUTSTRD_TAG_SERIES" ]; then echo "FAIL: routstrd app version and image series differ"; exit 1; fi
echo "✓ routstrd version stays in the image series"

echo "--- onionator digest ---"
echo "onionator image: $ONIONATOR_IMAGE"
case "$ONIONATOR_IMAGE" in
  *@sha256:* ) echo "✓ onionator image pinned" ;;
  *) echo "FAIL: onionator image not pinned with @sha256:"; exit 1 ;;
esac
if echo "$ONIONATOR_IMAGE" | grep -q ":latest"; then echo "FAIL: onionator image uses latest"; exit 1; fi
echo "✓ onionator image not latest"
case "$ONIONATOR_IMAGE" in
  *@sha256:0000000000000000000000000000000000000000000000000000000000000000)
    echo "FAIL: onionator image uses the unpublished placeholder digest; publish the image and pin the real manifest-list digest";
    exit 1 ;;
esac
ONIONATOR_VERSION=$(grep -E '^version: "' "$ONIONATOR_APP" | head -n1 | cut -d'"' -f2)
ONIONATOR_IMAGE_TAG=$(echo "$ONIONATOR_IMAGE" | sed -n 's/.*onionator:\(.*\)@.*/\1/p')
ONIONATOR_APP_SERIES=$(echo "$ONIONATOR_VERSION" | cut -d. -f1-2)
ONIONATOR_TAG_SERIES=$(echo "$ONIONATOR_IMAGE_TAG" | cut -d. -f1-2)
echo "onionator app version: $ONIONATOR_VERSION"
echo "onionator image tag: $ONIONATOR_IMAGE_TAG"
if [ "$ONIONATOR_APP_SERIES" != "$ONIONATOR_TAG_SERIES" ]; then echo "FAIL: onionator app version and image series differ"; exit 1; fi
echo "✓ onionator version stays in the image series"
echo "onionator build base: $ONIONATOR_BASE"
case "$ONIONATOR_BASE" in
  *@sha256:* ) echo "✓ onionator build base pinned" ;;
  *) echo "FAIL: onionator build base not pinned with @sha256:"; exit 1 ;;
esac

echo "--- nutshell digest ---"
echo "nutshell image: $NUTSHELL_IMAGE"
case "$NUTSHELL_IMAGE" in
  *@sha256:* ) echo "✓ nutshell image pinned" ;;
  *) echo "FAIL: nutshell image not pinned with @sha256:"; exit 1 ;;
esac
if echo "$NUTSHELL_IMAGE" | grep -q ":latest"; then echo "FAIL: nutshell image uses latest"; exit 1; fi
echo "✓ nutshell image not latest"
NUTSHELL_VERSION=$(grep -E '^version: "' "$NUTSHELL_APP" | head -n1 | cut -d'"' -f2)
NUTSHELL_IMAGE_TAG=$(echo "$NUTSHELL_IMAGE" | sed -n 's/.*nutshell:\(.*\)@.*/\1/p')
echo "nutshell app version: $NUTSHELL_VERSION"
echo "nutshell image tag: $NUTSHELL_IMAGE_TAG"
# The upstream release must match exactly; the package suffix may move on its own
# for a hooks-only release that ships no new image (the same shape as routstrd
# 0.5.15, which pins 0.5.14). A typo that points the app at a different upstream
# release still fails here.
NUTSHELL_APP_BASE=$(echo "$NUTSHELL_VERSION" | sed -n 's/^\([0-9][0-9.]*\)-.*/\1/p')
NUTSHELL_TAG_BASE=$(echo "$NUTSHELL_IMAGE_TAG" | sed -n 's/^\([0-9][0-9.]*\)-.*/\1/p')
if [ -z "$NUTSHELL_APP_BASE" ] || [ -z "$NUTSHELL_TAG_BASE" ]; then
  echo "FAIL: nutshell version must keep the upstream-package shape, e.g. 0.22.1-3"
  exit 1
fi
if [ "$NUTSHELL_APP_BASE" != "$NUTSHELL_TAG_BASE" ]; then echo "FAIL: nutshell app version and image upstream release differ ($NUTSHELL_APP_BASE vs $NUTSHELL_TAG_BASE)"; exit 1; fi
echo "✓ nutshell app version stays on the image's upstream release"
echo "nutshell bakery image: $NUTSHELL_BAKERY_IMAGE"
case "$NUTSHELL_BAKERY_IMAGE" in
  *@sha256:* ) echo "✓ nutshell bakery image pinned" ;;
  *) echo "FAIL: nutshell bakery image not pinned with @sha256:"; exit 1 ;;
esac
if echo "$NUTSHELL_BAKERY_IMAGE" | grep -q ":latest"; then echo "FAIL: nutshell bakery image uses latest"; exit 1; fi
echo "✓ nutshell bakery image not latest"
case "$NUTSHELL_BAKERY_IMAGE" in
  *@sha256:0000000000000000000000000000000000000000000000000000000000000000)
    echo "FAIL: nutshell bakery image uses the unpublished placeholder digest; publish the image and pin the real manifest-list digest";
    exit 1 ;;
esac
NUTSHELL_BAKERY_TAG=$(echo "$NUTSHELL_BAKERY_IMAGE" | sed -n 's/.*lnd-bakery:\(.*\)@.*/\1/p')
echo "nutshell bakery image tag: $NUTSHELL_BAKERY_TAG"
case "$NUTSHELL_BAKERY_TAG" in
  0.22.0-beta-*) echo "✓ nutshell bakery image tag stays on the LND 0.22.0 beta series" ;;
  *) echo "FAIL: nutshell bakery image tag must stay on the LND 0.22.0 beta series"; exit 1 ;;
esac

echo "--- rustdesk-server digest ---"
RUSTDESK_COMPOSE="$ROOT/madutxo-rustdesk-server/docker-compose.yml"
RUSTDESK_APP="$ROOT/madutxo-rustdesk-server/umbrel-app.yml"
RUSTDESK_IMAGE=$(grep -E "image: rustdesk/rustdesk-server:" "$RUSTDESK_COMPOSE" | head -n1 | awk '{print $2}' | tr -d '"')
echo "rustdesk-server image: $RUSTDESK_IMAGE"
case "$RUSTDESK_IMAGE" in
  *@sha256:* ) echo "✓ rustdesk-server image pinned" ;;
  *) echo "FAIL: rustdesk-server image not pinned with @sha256:"; exit 1 ;;
esac
if echo "$RUSTDESK_IMAGE" | grep -q ":latest"; then echo "FAIL: rustdesk-server image uses latest"; exit 1; fi
echo "✓ rustdesk-server image not latest"
RUSTDESK_VERSION=$(grep -E '^version: "' "$RUSTDESK_APP" | head -n1 | cut -d'"' -f2)
RUSTDESK_IMAGE_TAG=$(echo "$RUSTDESK_IMAGE" | sed -n 's/.*rustdesk-server:\(.*\)@.*/\1/p')
echo "rustdesk-server app version: $RUSTDESK_VERSION"
case "$RUSTDESK_VERSION" in
  "$RUSTDESK_IMAGE_TAG"|"$RUSTDESK_IMAGE_TAG"-*) echo "✓ rustdesk-server version matches image tag" ;;
  *) echo "FAIL: rustdesk-server app version and image tag differ"; exit 1 ;;
esac

echo "--- registry manifest checks ---"
if command -v curl >/dev/null 2>&1; then
  verify_all_manifests
  if [ "$VM_FAIL" -eq 1 ]; then
    echo "FAIL: at least one pinned digest does not resolve; publish the image or fix the digest"
    exit 1
  elif [ "$VM_WARN" -eq 1 ]; then
    echo "⚠ some digests could not be verified (registry unreachable); format checks still passed"
  else
    echo "✓ all pinned digests resolve in their registries"
  fi
else
  echo "⚠ curl not available, skipping registry manifest checks"
fi

echo "All digest format checks passed"
