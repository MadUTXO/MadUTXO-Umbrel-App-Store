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

LABEL org.opencontainers.image.title=nutshell
LABEL org.opencontainers.image.source=https://github.com/MadUTXO/MadUTXO-Umbrel-App-Store
LABEL org.opencontainers.image.version=0.22.1-1
