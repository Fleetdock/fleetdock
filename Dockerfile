# syntax=docker/dockerfile:1.7
#
# One image: the Go control plane plus the Next.js dashboard it supervises.
# The Go binary is the only listener (:8080); it serves the API in-process and
# reverse-proxies everything else to a node child on loopback. That is what
# keeps a deployment to one image, one port and one domain.

# ---- dashboard build ----
# Pinned to BUILDPLATFORM: the standalone output is JavaScript, so one native
# build serves every target arch and multi-arch stays cheap. Emulating a Next
# build under QEMU costs 15+ minutes.
FROM --platform=$BUILDPLATFORM node:24-alpine AS ui
WORKDIR /app
ENV NEXT_TELEMETRY_DISABLED=1
COPY frontend/package.json frontend/package-lock.json ./
RUN npm ci
COPY frontend/ ./
# No NEXT_PUBLIC_API_URL build arg by design: the dashboard calls the API on
# whatever origin serves it, so nothing deployment-specific is inlined here and
# this image works unmodified for every self-hoster.
RUN npm run build \
 && mkdir -p /out \
 && cp -a .next/standalone/. /out/ \
 && mkdir -p /out/.next \
 && cp -a .next/static /out/.next/static \
 && cp -a public /out/public

# ---- control plane build ----
FROM --platform=$BUILDPLATFORM golang:1.27-alpine AS api
ARG TARGETARCH
# Stamped into every binary (internal/version); the release workflow passes the
# tag, a local `docker build` reports "dev".
ARG VERSION=dev
ARG COMMIT=
ARG BUILD_DATE=
WORKDIR /src
COPY backend/go.mod backend/go.sum ./
RUN go mod download
COPY backend/ ./
ENV VERSION_PKG=github.com/Fleetdock/fleetdock/backend/internal/version
# Also cross-compiles the agent binaries: the API serves them at
# /agent/v1/binary/{os}/{arch} so `install.sh` works without any external
# release hosting. Both arches ship in every image, because a control plane
# manages servers of either. Their checksums are served next to them, so the
# installer can verify the download.
RUN LDFLAGS="-s -w -X ${VERSION_PKG}.Version=${VERSION} -X ${VERSION_PKG}.Commit=${COMMIT} -X ${VERSION_PKG}.Date=${BUILD_DATE}" \
 && CGO_ENABLED=0 GOOS=linux GOARCH=$TARGETARCH \
      go build -trimpath -ldflags="$LDFLAGS" -o /out/api ./cmd/api \
 && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags="$LDFLAGS" \
      -o /out/agents/fleetdock-agent-linux-amd64 ./cmd/agent \
 && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags="$LDFLAGS" \
      -o /out/agents/fleetdock-agent-linux-arm64 ./cmd/agent \
 && cd /out/agents && sha256sum fleetdock-agent-* > SHA256SUMS

# ---- runtime ----
# alpine (not distroless): the control plane shells out to mariadb-dump /
# mariadb and pg_dump / psql for backups and restores of *external* instances,
# and hosts the dashboard's node runtime.
# 3.23 for nodejs 24 and the PostgreSQL 18 client: a newer pg_dump reads older
# servers, never the reverse, so the client must be at least as new as the
# newest PostgreSQL Fleetdock supports. MySQL is dumped with mariadb-dump
# (Alpine ships no Oracle client); scripts/ci/dump-tools-test.sh checks both
# against every supported engine.
# mariadb-connector-c holds the client's authentication plugins, among them
# caching_sha2_password, MySQL 8's default: without it the client cannot log
# in to MySQL at all, and Alpine's mariadb-client does not pull it in.
# apk upgrade first: the base image's own packages (busybox, openssl) get
# security fixes before the 3.24 tag is rebuilt, and apk add never upgrades
# them; CI's image scan fails on any fixed HIGH/CRITICAL CVE.
FROM alpine:3.24
RUN apk upgrade --no-cache \
 && apk add --no-cache ca-certificates mariadb-client mariadb-connector-c postgresql18-client su-exec nodejs \
 && addgroup -g 1000 fleetdock \
 && adduser -D -H -u 1000 -G fleetdock app \
 && mkdir -p /var/lib/fleetdock/gateway \
 && chown app:fleetdock /var/lib/fleetdock/gateway \
 && chmod 775 /var/lib/fleetdock/gateway
COPY --from=api /out/api /api
COPY --from=api /out/agents /opt/fleetdock/agents
COPY --from=ui  /out /opt/fleetdock/ui
COPY --chmod=0755 backend/docker-entrypoint.sh /docker-entrypoint.sh
# Presence of this directory is what enables the dashboard; a bare `api` binary
# leaves it unset and behaves exactly as it did before the merge.
ENV FLEETDOCK_UI_DIR=/opt/fleetdock/ui
EXPOSE 8080
# Readiness includes the metadata database ping, so an orchestrator without
# compose's own healthcheck still sees a stuck control plane.
HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
  CMD wget -qO- http://127.0.0.1:8080/readyz >/dev/null 2>&1 || exit 1
ENTRYPOINT ["/docker-entrypoint.sh"]
