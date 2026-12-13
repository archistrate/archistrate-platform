# syntax=docker/dockerfile:1
# ---------------------------------------------------------------------------
# substrate-bootstrap — tools for the substrate tier's bootstrap Sync-hook Job
# (infrastructure/products/substrate/bootstrap): kubectl + kubectl-ate.
#
# Agent Substrate's CA pools and actor-JWT pool are per-cluster key material in
# a substrate-specific format that upstream only produces with its own tools
# (kubectl ate install / ate-setup). The Job uses the released kubectl-ate
# binary's `admin make-ca-pool` / `admin make-jwt-pool`, so no format is
# re-implemented here. Every download is pinned and checksum-verified; the
# versions come from build args (images/substrate/images.yaml).
# ---------------------------------------------------------------------------
ARG ALPINE_VERSION=3.24.4
FROM docker.io/library/alpine:${ALPINE_VERSION}
ARG TARGETARCH
ARG KUBECTL_VERSION
ARG KUBECTL_SHA256_AMD64
ARG KUBECTL_SHA256_ARM64
ARG KUBECTL_ATE_VERSION
ARG KUBECTL_ATE_SHA256_AMD64
ARG KUBECTL_ATE_SHA256_ARM64

RUN set -eux; \
    apk add --no-cache bash ca-certificates curl jq; \
    case "${TARGETARCH}" in \
      amd64) k_sha="${KUBECTL_SHA256_AMD64}"; a_sha="${KUBECTL_ATE_SHA256_AMD64}" ;; \
      arm64) k_sha="${KUBECTL_SHA256_ARM64}"; a_sha="${KUBECTL_ATE_SHA256_ARM64}" ;; \
      *) echo "unsupported arch ${TARGETARCH}"; exit 1 ;; \
    esac; \
    curl -fsSLo /usr/local/bin/kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${TARGETARCH}/kubectl"; \
    echo "${k_sha}  /usr/local/bin/kubectl" | sha256sum -c -; \
    curl -fsSLo /usr/local/bin/kubectl-ate "https://github.com/kagent-dev/substrate/releases/download/${KUBECTL_ATE_VERSION}/kubectl-ate-linux-${TARGETARCH}"; \
    echo "${a_sha}  /usr/local/bin/kubectl-ate" | sha256sum -c -; \
    chmod 0755 /usr/local/bin/kubectl /usr/local/bin/kubectl-ate; \
    apk del curl; \
    adduser -D -H -u 65532 bootstrap

USER 65532
ENTRYPOINT ["/bin/bash"]

LABEL org.opencontainers.image.source="https://github.com/archistrate/archistrate-platform" \
      org.opencontainers.image.description="kubectl + kubectl-ate for the substrate bootstrap Job (archistrate-platform build)"
