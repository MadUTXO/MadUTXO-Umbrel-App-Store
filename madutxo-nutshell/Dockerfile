FROM cashubtc/nutshell:0.22.1@sha256:05b536e0e3d6beee75417ece319a3f89a687d34cfb3cc12c6b19d253104b450e

USER root

# Debian security updates for the pinned upstream base. Kept separate so the
# dependency pins below are readable and reviewable.
RUN apt-get update \
 && apt-get -y --no-install-recommends upgrade \
 && rm -rf /var/lib/apt/lists/*

# NS-12: fixed CRITICALs in the upstream runtime environment. These are
# no-dependency upgrades of the exact packages Trivy flagged.
RUN python3 -m pip install --no-cache-dir --no-deps \
      "brotli==1.2.1" \
      "certifi==2026.10.23" \
      "h11==0.16.0"

# NS-15: linux-libc-dev ships kernel headers (/usr/include/linux) only. This
# image runs Python against the host kernel and never compiles at runtime, so
# CVE-2026-139281, CVE-2026-143060 and CVE-2026-143150 in those headers are
# unreachable. Purging it cascades to the dev packages that depend on it
# (libc6-dev, build-essential, g++, python3-dev, libstdc++-14-dev, ...);
# the Python runtime, prebuilt wheels and libpq5 stay. No CVE suppression.
RUN apt-get update \
 && apt-get -y --no-install-recommends purge linux-libc-dev \
 && apt-get -y --no-install-recommends autoremove \
 && rm -rf /var/lib/apt/lists/*

LABEL org.opencontainers.image.title=nutshell
LABEL org.opencontainers.image.source=https://github.com/MadUTXO/MadUTXO-Umbrel-App-Store
LABEL org.opencontainers.image.version=0.22.1-2
