# Strip the etcd storage backend from the official LND release build.
# The upstream lightninglabs/lnd image compiles lncli with kvdb_etcd, which
# pulls in etcd's embedded server and through it grpc-gateway v1.16.0
# (CVE-2026-37236 / GHSA-6gx8-r37x-4vw8, fixed only in the v2 line). The
# bakery only talks to a remote node over gRPC, so etcd is not needed, and it
# needs no Postgres backend either (kvdb_postgres pulls embedded-postgres test
# helpers into the production build).
FROM --platform=$BUILDPLATFORM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS build

ARG LND_VERSION=v0.22.0-beta
ARG LND_SOURCE_SHA256=3cbedecf548640aeefd30932eef02e6c70dab021378417dc6b2e172bee53a648
ARG LND_BUILD_TAGS="autopilotrpc signrpc walletrpc chainrpc invoicesrpc watchtowerrpc neutrinorpc monitoring peersrpc kvdb_sqlite"
ARG TARGETOS=linux
ARG TARGETARCH=amd64

WORKDIR /src
RUN set -eu; \
    wget -q -O /tmp/lnd-source.tar.gz \
      "https://github.com/lightningnetwork/lnd/releases/download/${LND_VERSION}/lnd-source-${LND_VERSION}.tar.gz"; \
    echo "${LND_SOURCE_SHA256}  /tmp/lnd-source.tar.gz" | sha256sum -c -; \
    tar -xzf /tmp/lnd-source.tar.gz -C /src; \
    rm -f /tmp/lnd-source.tar.gz

WORKDIR /src/lnd-source
# MUTXO-NS-26: the test-only Postgres fixtures are compiled into the production
# packages and pull dockertest with docker/cli, docker/docker, runc and moby.
# Use the in-tree sqldb modules from this same verified archive (they use
# pgx/v5 instead of the unpatched jackc/pgproto3/v2), remove the two fixtures,
# and pin the two direct dependencies to their fixed releases.
RUN set -eu; \
    go mod edit \
      -replace=github.com/lightningnetwork/lnd/sqldb=./sqldb \
      -replace=github.com/lightningnetwork/lnd/sqldb/v2=./sqldb/v2; \
    go get \
      github.com/klauspost/compress@v1.20.2 \
      google.golang.org/grpc@v1.83.2; \
    rm sqldb/postgres_fixture.go sqldb/v2/postgres_fixture.go

RUN set -eu; \
    CGO_ENABLED=0 GOOS="${TARGETOS}" GOARCH="${TARGETARCH}" \
    go build -trimpath -buildvcs=false \
      -ldflags="-s -w -buildid= -X github.com/lightningnetwork/lnd/build.Commit=${LND_VERSION}" \
      -tags="${LND_BUILD_TAGS}" \
      -o /out/lnd ./cmd/lnd; \
    CGO_ENABLED=0 GOOS="${TARGETOS}" GOARCH="${TARGETARCH}" \
    go build -trimpath -buildvcs=false \
      -ldflags="-s -w -buildid= -X github.com/lightningnetwork/lnd/build.Commit=${LND_VERSION}" \
      -tags="${LND_BUILD_TAGS}" \
      -o /out/lncli ./cmd/lncli; \
    for bin in lnd lncli; do \
      go version -m "/out/${bin}" > "/tmp/${bin}.modules"; \
      if grep -Eq 'github\.com/docker/(cli|docker)|github\.com/jackc/pgproto3/v2|github\.com/fergusstrange/embedded-postgres' "/tmp/${bin}.modules"; then \
        echo "lnd-bakery: forbidden test-only dependency compiled into ${bin}" >&2; \
        exit 1; \
      fi; \
      grep -Eq 'github\.com/klauspost/compress[[:space:]]+v1\.20\.2' "/tmp/${bin}.modules"; \
      grep -Eq 'google\.golang\.org/grpc[[:space:]]+v1\.83\.2' "/tmp/${bin}.modules"; \
    done

FROM alpine:3.25@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e

RUN apk upgrade --no-cache \
 && apk add --no-cache ca-certificates

COPY --from=build /out/lnd /bin/lnd
COPY --from=build /out/lncli /bin/lncli

LABEL org.opencontainers.image.title=lnd-bakery
LABEL org.opencontainers.image.source=https://github.com/MadUTXO/MadUTXO-Umbrel-App-Store
LABEL org.opencontainers.image.version=0.22.0-beta-3

USER 1000:1000
ENTRYPOINT ["/bin/lnd"]
