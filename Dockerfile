# syntax=docker/dockerfile:1.7

ARG GO_BASE=golang:1.27.5-trixie@sha256:523e75d7317f946a01ec5c2be132f9b54a7440a23c82cc1c05410652921e8001
ARG DEBIAN_BASE=debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
ARG GO_VERSION=1.27.5
ARG CLOUDFLARED_VERSION=2026.11.2

# ---- Stage 1: build cloudflared and healthcheck binary from official source ----
FROM ${GO_BASE} AS builder

ARG CLOUDFLARED_VERSION
ARG TARGETARCH
ARG BUILD_DATE=unknown
ARG DEBIAN_FRONTEND=noninteractive

RUN expected_arch="${TARGETARCH:-}"; \
    case "${expected_arch}" in \
        386) expected_arch="i386" ;; \
        arm) expected_arch="armhf" ;; \
    esac; \
    actual_arch="$(dpkg --print-architecture)"; \
    if [ -n "${expected_arch}" ] && [ "${actual_arch}" != "${expected_arch}" ]; then \
        echo "ERROR: stage architecture ${actual_arch} does not match TARGETARCH=${TARGETARCH:-}" >&2; \
        exit 1; \
    fi \
    && apt-get update \
    && apt-get -y upgrade \
    && apt-get install -y --no-install-recommends ca-certificates git \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src

# Fetch exact official release tag from cloudflare/cloudflared
RUN git clone --depth 1 --branch "${CLOUDFLARED_VERSION}" \
      https://github.com/cloudflare/cloudflared.git /src/cloudflared

WORKDIR /src/cloudflared

# Build static cloudflared binary with official container metrics runtime flags.
# GOTOOLCHAIN=local ensures the patched builder Go toolchain is always used.
ENV CGO_ENABLED=0 \
    GOOS=linux \
    GOTOOLCHAIN=local \
    GOFIPS140=off \
    CONTAINER_BUILD=1

# Patch fixable module CVEs before compiling the official release tag:
# golang.org/x/net v0.64.0 and OpenTelemetry-Go 1.48.0 (CVE-2026-162188).
# otlplog is not in the cloudflared module graph; the log exporter fix is 0.24.0.
RUN GOARCH="${TARGETARCH:-amd64}" go get \
      golang.org/x/net@v0.64.0 \
      go.opentelemetry.io/otel@v1.48.0 \
      go.opentelemetry.io/otel/sdk@v1.48.0 \
      go.opentelemetry.io/otel/sdk/metric@v1.48.0 \
      go.opentelemetry.io/otel/trace@v1.48.0 \
      go.opentelemetry.io/otel/metric@v1.48.0 \
      go.opentelemetry.io/otel/log@v1.48.0 \
      go.opentelemetry.io/otel/exporters/otlp/otlptrace@v1.48.0 \
    && GOARCH="${TARGETARCH:-amd64}" go mod tidy \
    && GOARCH="${TARGETARCH:-amd64}" go build -trimpath \
      -ldflags="-s -w -X 'main.Version=${CLOUDFLARED_VERSION}' -X 'main.BuildTime=${BUILD_DATE}' -X 'github.com/cloudflare/cloudflared/metrics.Runtime=virtual'" \
      -o /out/cloudflared \
      ./cmd/cloudflared

# Build tiny dependency-free HTTP healthcheck helper
COPY healthcheck/ /src/healthcheck/
WORKDIR /src/healthcheck
RUN GOARCH="${TARGETARCH:-amd64}" go build -trimpath -ldflags="-s -w" -o /out/cloudflared-healthcheck ./main.go

# ---- Stage 2: hardened Debian 13 (trixie-slim) runtime ----
FROM ${DEBIAN_BASE} AS runtime-root

ARG TARGETARCH
ARG CLOUDFLARED_VERSION
ARG GO_VERSION
ARG BUILD_DATE=unknown
ARG IMAGE_REVISION=""
ARG IMAGE_SOURCE="https://github.com/dgcosenza/cloudflared-docker"
ARG DEBIAN_FRONTEND=noninteractive

RUN expected_arch="${TARGETARCH:-}"; \
    case "${expected_arch}" in \
        386) expected_arch="i386" ;; \
        arm) expected_arch="armhf" ;; \
    esac; \
    actual_arch="$(dpkg --print-architecture)"; \
    if [ -n "${expected_arch}" ] && [ "${actual_arch}" != "${expected_arch}" ]; then \
        echo "ERROR: stage architecture ${actual_arch} does not match TARGETARCH=${TARGETARCH:-}" >&2; \
        exit 1; \
    fi \
    && apt-get update \
    && apt-get -y upgrade \
    && apt-get install -y --no-install-recommends ca-certificates tini tzdata \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/* \
    && groupadd --gid 65532 nonroot \
    && useradd --uid 65532 --gid 65532 --create-home --home-dir /home/nonroot \
       --shell /usr/sbin/nologin --comment 'Cloudflared non-root user' nonroot \
    && install -d -m 0750 -o 65532 -g 65532 /etc/cloudflared

COPY --from=builder --chown=0:0 --chmod=0755 /out/cloudflared /usr/local/bin/cloudflared
COPY --from=builder --chown=0:0 --chmod=0755 /out/cloudflared-healthcheck /usr/local/bin/cloudflared-healthcheck

# ---- Final stage: flattened rootfs (zero base-upgrade waste in Dive) ----
FROM scratch AS runtime

ARG CLOUDFLARED_VERSION
ARG GO_VERSION
ARG BUILD_DATE=unknown
ARG IMAGE_REVISION=""
ARG IMAGE_SOURCE="https://github.com/dgcosenza/cloudflared-docker"

# hadolint ignore=DL3067
COPY --from=runtime-root / /

ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

ENV NO_AUTOUPDATE=true \
    SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
    TZ=Etc/UTC

WORKDIR /home/nonroot
USER 65532:65532

HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
    CMD ["/usr/local/bin/cloudflared-healthcheck"]

ENTRYPOINT ["/usr/bin/tini", "--", "cloudflared"]
CMD ["version"]

LABEL org.opencontainers.image.title="Cloudflared (Debian 13)" \
      org.opencontainers.image.description="Source-built multi-arch Cloudflare Tunnel (cloudflared) container image on Debian 13 (trixie-slim), maintained by Daniel G. Cosenza from FNX Labs." \
      org.opencontainers.image.url="https://hub.docker.com/r/dgcosenza/cloudflared" \
      org.opencontainers.image.source="${IMAGE_SOURCE}" \
      org.opencontainers.image.documentation="${IMAGE_SOURCE}#readme" \
      org.opencontainers.image.version="${CLOUDFLARED_VERSION}" \
      org.opencontainers.image.revision="${IMAGE_REVISION}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.licenses="Apache-2.0 AND MIT" \
      org.opencontainers.image.vendor="Daniel G. Cosenza from FNX Labs" \
      org.opencontainers.image.authors="Daniel G. Cosenza from FNX Labs" \
      org.opencontainers.image.base.name="debian:trixie-slim" \
      io.github.dgcosenza.cloudflared.upstream_repo="https://github.com/cloudflare/cloudflared" \
      io.github.dgcosenza.cloudflared.upstream_version="${CLOUDFLARED_VERSION}" \
      io.github.dgcosenza.cloudflared.go_version="${GO_VERSION}"
