# syntax=docker/dockerfile:1
# ---------------------------------------------------------------------------
# opensearch-mcp-server-py (Model Context Protocol server for OpenSearch).
# Upstream publishes only a PyPI package, no container image, so the platform
# builds one. Runs the Streamable-HTTP transport for kagent (via agentgateway).
#
# Pinned package version == image tag (images.yaml). Non-root, no shell tools
# beyond the slim base. Built + pushed by scripts/staging/build-images.sh
# (CI: build-images.yml).
# ---------------------------------------------------------------------------
ARG PYTHON_VERSION=3.13
FROM docker.io/library/python:${PYTHON_VERSION}-slim
ARG MCP_SERVER_VERSION=0.12.0

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

RUN set -eux; \
    pip install "opensearch-mcp-server-py==${MCP_SERVER_VERSION}"; \
    useradd --uid 10001 --create-home --shell /usr/sbin/nologin mcp

USER 10001
EXPOSE 9900
ENTRYPOINT ["python", "-m", "mcp_server_opensearch"]
# --host defaults to loopback; bind all interfaces so the Service can reach it.
CMD ["--transport", "stream", "--host", "0.0.0.0", "--port", "9900", "--log-format", "json"]

LABEL org.opencontainers.image.source="https://github.com/archistrate/archistrate-platform" \
      org.opencontainers.image.description="opensearch-mcp-server-py ${MCP_SERVER_VERSION} (archistrate-platform build)"
