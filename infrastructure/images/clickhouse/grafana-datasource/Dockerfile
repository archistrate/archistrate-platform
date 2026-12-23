# syntax=docker/dockerfile:1
# ---------------------------------------------------------------------------
# Grafana's ClickHouse data source plugin (Apache-2.0, signed by Grafana Labs),
# packaged so that an init container of the Grafana pod can copy it in
# (environments/<env>/monitoring/stack-values.yaml). Nothing is downloaded at run
# time, and the mirrored Grafana image stays unmodified.
#
# To upgrade: the version and both checksums, from
#   https://grafana.com/api/plugins/grafana-clickhouse-datasource/versions/<version>
# and the tag in ../images.yaml and the three stack-values.yaml.
# ---------------------------------------------------------------------------
FROM --platform=$BUILDPLATFORM docker.io/library/busybox:1.37.0 AS fetch
ARG PLUGIN_VERSION
ARG SHA256_AMD64
ARG SHA256_ARM64
ARG TARGETARCH
ADD https://grafana.com/api/plugins/grafana-clickhouse-datasource/versions/${PLUGIN_VERSION}/download?os=linux&arch=${TARGETARCH} /plugin.zip
RUN set -eu; \
    case "$TARGETARCH" in \
      amd64) sum="$SHA256_AMD64" ;; \
      arm64) sum="$SHA256_ARM64" ;; \
      *) echo "unsupported architecture $TARGETARCH"; exit 1 ;; \
    esac; \
    echo "$sum  /plugin.zip" | sha256sum -c -; \
    mkdir /plugin; \
    unzip -q /plugin.zip -d /plugin; \
    chmod 0755 /plugin/grafana-clickhouse-datasource/gpx_*; \
    test -f "/plugin/grafana-clickhouse-datasource/gpx_clickhouse_linux_$TARGETARCH"

FROM docker.io/library/busybox:1.37.0
COPY --from=fetch /plugin /plugin
USER 472:472
CMD ["cp", "-r", "/plugin/.", "/var/lib/grafana/plugins/"]
LABEL org.opencontainers.image.source="https://github.com/archistrate/archistrate-platform" \
      org.opencontainers.image.description="Grafana ClickHouse data source plugin for an init container (archistrate-platform build)"
