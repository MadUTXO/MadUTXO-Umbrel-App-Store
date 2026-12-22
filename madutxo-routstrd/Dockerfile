# syntax=docker/dockerfile:1

# ---------------------------------------------------------------------------
# Stage 1: build the gatekeeper and the global routstrd install.
# Build tools are required because a transitive dependency (better-sqlite3)
# compiles a native module during install.
# ---------------------------------------------------------------------------
FROM oven/bun:1.4.5-slim@sha256:b780593f3e10918cbdaec3d5a08d52224b9198069a65eb47812085c2ec007643 AS build

USER root

ARG ROUTSTRD_REMOTE_SHA=4a2a784f37383f9f4f04a98b4f08f269c15242f1
# routstrd daemon/CLI tarball + SHA-512 (npm dist.integrity) for integrity pin.
ARG ROUTSTRD_VERSION=0.5.2
ARG ROUTSTRD_SHA512=tlXwxdL5bFKYDhJe3yccunjHKU1WznqYuTvjCgwzDzzBSy6kJgqG1ShmuxtxkLo6jVVQ0tEw6p/k1gnV5ZLeAQ==

# Local patches against the pinned gatekeeper. The pin stays a plain commit and
# every patch is applied on top of it, so the change is reviewable here and the
# build fails if upstream moves under it. `routstrd-auth-model-cache` keeps the
# model allowlist enforced when the Nostr fetch of it fails; ledger MUTXO-RR-25.
# Patch 0004 gives the public routes a bounded idle timeout instead of Bun's
# 10 s default; ledger MUTXO-RR-34.
COPY patches /patches

ENV BUN_INSTALL=/usr/local/bun
ENV BUN_INSTALL_BIN=/usr/local/bin

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates git make g++ python3 \
    && rm -rf /var/lib/apt/lists/*

# Gatekeeper (routstrd-auth) source + production deps.
WORKDIR /src
RUN git clone https://github.com/Routstr/routstrd-remote.git . \
    && git checkout --detach "${ROUTSTRD_REMOTE_SHA}" \
    && test "$(git rev-parse HEAD)" = "${ROUTSTRD_REMOTE_SHA}" \
    && git apply --whitespace=error /patches/*.patch \
    && grep -q routstr_auth_model_cache src/store.ts \
    && grep -q holdPublicRouteOpen src/proxy.ts \
    && bun install --frozen-lockfile --production \
    && rm -rf /src/.git

# routstrd daemon/CLI, globally. BUN_INSTALL keeps the package out of /root
# (unreadable by the runtime user). Fetched from the pinned npm tarball and
# verified against the registry SHA-512 before install, so a tampered or drifted
# tarball fails the build instead of being executed.
RUN set -eux; \
    bun -e 'const url=process.argv[1],want=process.argv[2];const r=await fetch(url);if(!r.ok)throw new Error("download failed: "+r.status);const buf=new Uint8Array(await r.arrayBuffer());const got=new Bun.CryptoHasher("sha512").update(buf).digest("base64");if(got!==want)throw new Error("integrity mismatch: "+got);await Bun.write("/tmp/routstrd.tgz",buf);console.log("verified sha512-"+got);' "https://registry.npmjs.org/routstrd/-/routstrd-${ROUTSTRD_VERSION}.tgz" "${ROUTSTRD_SHA512}"; \
    bun install --global /tmp/routstrd.tgz; \
    rm -f /tmp/routstrd.tgz; \
    command -v routstrd; \
    routstrd --version

# The gatekeeper default-denies every daemon method/path pair missing from its
# reviewed inventory, so it must run against the exact daemon bundle that
# inventory was written for. Assert both the version it names and the SHA-256 of
# the bundle the daemon subcommand loads, instead of trusting that a daemon and a
# gatekeeper pin chosen separately still agree.
RUN set -eux; \
    bundle=/usr/local/bun/install/global/node_modules/routstrd/dist/daemon/index.js; \
    want="$(bun -e 'const i=await Bun.file("/src/scripts/reviewed/daemon-routes.json").json();if(i.version!==process.argv[1])throw new Error("reviewed inventory is for routstrd "+i.version+", pin is "+process.argv[1]);process.stdout.write(i.daemonBundleSha256)' "${ROUTSTRD_VERSION}")"; \
    got="$(sha256sum "$bundle" | cut -d" " -f1)"; \
    test "$got" = "$want"; \
    echo "daemon bundle matches the reviewed inventory: $got"

# Bun leaves the node-gyp sandbox it used for the native better-sqlite3 build in
# the install cache (.bunx-0). It is a build tool, never loaded at runtime, and
# it holds the image's only fixable HIGH findings: 21 advisories in its
# transitive tar 7.5.24 (ledger MUTXO-RR-14/MUTXO-RR-15). An 8.x override is
# impossible because node-gyp pins ^7.x, so remove the sandbox instead of
# suppressing the findings. Keep the normal cache: the global install's files
# are linked from it.
RUN rm -rf "$BUN_INSTALL"/install/cache/.bunx-*

# ---------------------------------------------------------------------------
# Stage 2: runtime.
# ---------------------------------------------------------------------------
FROM oven/bun:1.4.5-slim@sha256:b780593f3e10918cbdaec3d5a08d52224b9198069a65eb47812085c2ec007643 AS runtime

USER root

ARG TARGETARCH
ARG BUN_VERSION=1.4.5
ARG TTYD_VERSION=1.7.7

# Runtime dependencies: nginx (path router), supervisor (process manager),
# tmux (persistent terminal session), curl (healthcheck), ca-certificates.
# Upgrade the base packages at build time so the image does not ship the base
# layer's stale Debian CVE inventory (routstrd-findings F-R-01).
#
# nginx comes from nginx.org, the official upstream build: the Debian archive
# lags its fixes (Nginx2Root: CVE-2026-123007, CVE-2026-123633). The base is
# trixie, so the nginx suite must be trixie too: a bookworm package on a trixie
# base drags bookworm-era library and ABI expectations into the image. Pin the
# exact package version.
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y \
        -o Dpkg::Options::=--force-confold \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        -o Dpkg::Options::=--force-confold \
        ca-certificates curl supervisor tmux gnupg \
    && curl -fsSL https://nginx.org/keys/nginx_signing.key \
        | gpg --dearmor -o /usr/share/keyrings/nginx-archive-keyring.gpg \
    && echo "deb [signed-by=/usr/share/keyrings/nginx-archive-keyring.gpg] https://nginx.org/packages/debian trixie nginx" \
        > /etc/apt/sources.list.d/nginx.list \
    && printf 'Package: *\nPin: origin nginx.org\nPin-Priority: 510\n' \
        > /etc/apt/preferences.d/nginx.pref \
    && apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        -o Dpkg::Options::=--force-confold \
        nginx=1.30.9-1~trixie \
    && rm -rf /var/lib/apt/lists/*

# Use the x64-baseline Bun build on amd64 so older CPUs without AVX2 do not
# crash with SIGILL. arm64 keeps the image's standard build.
# unzip is needed only to expand the Bun archive, so install and purge it in
# the same layer; it never ships in the runtime image (F-R-16).
RUN if [ "${TARGETARCH}" = "amd64" ]; then \
        apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
            -o Dpkg::Options::=--force-confold unzip \
        && curl -fsSLo /tmp/bun.zip \
            "https://github.com/oven-sh/bun/releases/download/bun-v${BUN_VERSION}/bun-linux-x64-baseline.zip" \
        && printf '%s  %s\n' \
            "dcb23a18a1c2fff12d57bcef696dbbb42eb67fde29f43816ecb595459a24c463" \
            /tmp/bun.zip | sha256sum -c - \
        && unzip -q -o /tmp/bun.zip -d /tmp \
        && mv /tmp/bun-linux-x64-baseline/bun /usr/local/bin/bun \
        && chmod 0755 /usr/local/bin/bun \
        && rm -rf /tmp/bun.zip /tmp/bun-linux-x64-baseline \
        && apt-get purge -y unzip \
        && rm -rf /var/lib/apt/lists/*; \
    fi \
    && bun --version

# Install ttyd (browser terminal), pinned per-arch by SHA256.
RUN case "${TARGETARCH}" in \
        amd64) ttyd_arch=x86_64; ttyd_sha=8a217c968aba172e0dbf3f34447218dc015bc4d5e59bf51db2f2cd12b7be4f55 ;; \
        arm64) ttyd_arch=aarch64; ttyd_sha=b38acadd89d1d396a0f5649aa52c539edbad07f4bc7348b27b4f4b7219dd4165 ;; \
        *) echo "unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && curl -fsSLo /usr/local/bin/ttyd \
        "https://github.com/tsl0922/ttyd/releases/download/${TTYD_VERSION}/ttyd.${ttyd_arch}" \
    && printf '%s  %s\n' "${ttyd_sha}" /usr/local/bin/ttyd | sha256sum -c - \
    && chmod 0755 /usr/local/bin/ttyd \
    && ttyd --version

# Global routstrd install from the build stage (native module already built).
# /usr/local/bin/routstrd is a small wrapper that refuses CLI commands which
# cannot work under the app's supervision (see routstrd-wrapper.sh).
ENV BUN_INSTALL=/usr/local/bun
ENV BUN_INSTALL_BIN=/usr/local/bin
COPY --from=build /usr/local/bun /usr/local/bun
COPY routstrd-wrapper.sh /usr/local/bin/routstrd
RUN chmod 0755 /usr/local/bin/routstrd \
    && routstrd --version

# The build-only bunx sandbox must never ride along (MUTXO-RR-15). If a future
# Bun version keeps its node-gyp helper elsewhere, fail here instead of shipping
# a build tool with 21 HIGH tar advisories into the runtime image.
RUN if ls -d "$BUN_INSTALL"/install/cache/.bunx-* >/dev/null 2>&1; then \
        echo "error: build-only bunx sandbox present in the runtime image" >&2; \
        exit 1; \
    fi

# Gatekeeper source + production deps from the build stage.
COPY --from=build /src /app/auth

# Package configuration.
COPY entrypoint.sh /entrypoint.sh
COPY terminal.sh /terminal.sh
COPY tmux.conf /etc/tmux.conf
COPY supervisord.conf /etc/supervisor/supervisord.conf
COPY router/nginx.conf /etc/nginx/nginx.conf

RUN chmod 0755 /entrypoint.sh /terminal.sh \
    && nginx -t \
    && mkdir -p /data/home \
    && chown -R 1000:1000 /data

ENV ROUTSTRD_DIR=/data/routstrd \
    HOME=/data/home \
    ROUTSTRD_UPSTREAM=http://127.0.0.1:8009 \
    ROUTSTRD_AUTH_HOST=127.0.0.1 \
    ROUTSTRD_AUTH_PORT=8008 \
    TERM=xterm-256color \
    LANG=C.UTF-8

EXPOSE 3066

USER 1000:1000

ENTRYPOINT ["/entrypoint.sh"]
