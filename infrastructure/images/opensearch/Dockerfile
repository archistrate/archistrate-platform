# syntax=docker/dockerfile:1
# ---------------------------------------------------------------------------
# Platform OpenSearch image = upstream OpenSearch + the plugins the stock image
# does not ship:
#   - repository-s3        S3 snapshot repository (dev/prod snapshots via
#                          EKS Pod Identity; see platforms/opensearch/README.md)
#   - prometheus-exporter  /_prometheus/metrics endpoint for Prometheus/AMP
#
# Baked in (not installed at boot) so nodes never download plugins at runtime,
# never need internet egress, and the operator's `monitoring.enable` (which runs
# `opensearch-plugin install` on EVERY start and would fail on an already
# installed plugin) stays OFF.
#
# TAG == OpenSearch version: the opensearch-cluster chart renders the node image
# as <general.image>:<general.version>, so this image MUST be tagged exactly
# like the upstream version (e.g. 3.9.0). Plugin versions are pinned to the
# same version, so a rebuild for the same tag is reproducible.
#
# Built + pushed by scripts/staging/build-images.sh (CI: build-images.yml);
# tracked in ./images.yaml (`build:` block).
# ---------------------------------------------------------------------------
ARG OPENSEARCH_VERSION=3.9.0
FROM docker.io/opensearchproject/opensearch:${OPENSEARCH_VERSION}
ARG OPENSEARCH_VERSION

RUN set -eux; \
    cd /usr/share/opensearch; \
    if ! ./bin/opensearch-plugin list | grep -qx 'repository-s3'; then \
      ./bin/opensearch-plugin install --batch repository-s3; \
    fi; \
    if ! ./bin/opensearch-plugin list | grep -qx 'prometheus-exporter'; then \
      ./bin/opensearch-plugin install --batch \
        "https://github.com/opensearch-project/opensearch-prometheus-exporter/releases/download/${OPENSEARCH_VERSION}.0/prometheus-exporter-${OPENSEARCH_VERSION}.0.zip"; \
    fi; \
    ./bin/opensearch-plugin list

LABEL org.opencontainers.image.source="https://github.com/archistrate/archistrate-platform" \
      org.opencontainers.image.description="OpenSearch ${OPENSEARCH_VERSION} + repository-s3 + prometheus-exporter (archistrate-platform build)"
