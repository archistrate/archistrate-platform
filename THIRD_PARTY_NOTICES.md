# Third-party notices

This repository is licensed under the [Apache License 2.0](LICENSE) ([ADR 0007](docs/adr/0007-licensing.md)). It also
redistributes third-party software, each under its own license, listed below. Keep this file current: every new
vendored chart, vendored manifest or mirrored image adds a row, and anything that is not Apache-2.0, MIT or BSD needs
an explicit review.

## Vendored Helm charts (`infrastructure/charts/`)

Each chart directory is a copy of the upstream chart at the listed version (pinned in
[infrastructure/registry.yaml](infrastructure/registry.yaml)). Upstream `LICENSE`/`NOTICE` files inside a chart
directory are kept as they are. Local changes are applied only as patches in
[infrastructure/chart-patches/](infrastructure/chart-patches/); each patch is the notice of modification that
Apache-2.0 §4(b) requires ([ADR 0005](docs/adr/0005-vendored-charts-and-patch-policy.md)).

| Chart | Version | Upstream | License | Notes |
|---|---|---|---|---|
| `cloudnative-pg-operator` | 0.29.0 | [cloudnative-pg/charts](https://github.com/cloudnative-pg/charts) | Apache-2.0 | subchart cluster (Apache-2.0) |
| `cloudnative-pg-cluster` | 0.8.1 | [cloudnative-pg/charts](https://github.com/cloudnative-pg/charts) | Apache-2.0 |  |
| `plugin-barman-cloud` | 0.9.0 | [cloudnative-pg/charts](https://github.com/cloudnative-pg/charts) | Apache-2.0 |  |
| `external-secrets` | 2.8.0 | [external-secrets/external-secrets](https://github.com/external-secrets/external-secrets) | Apache-2.0 | subchart bitwarden-sdk-server (Apache-2.0) |
| `argo-cd` | 10.8.4 | [argoproj/argo-helm](https://github.com/argoproj/argo-helm) | Apache-2.0 | subchart redis-ha (DandyDeveloper/charts, Apache-2.0) |
| `argo-workflows` | 2.0.0 | [argoproj/argo-helm](https://github.com/argoproj/argo-helm) | Apache-2.0 |  |
| `argo-events` | 2.4.24 | [argoproj/argo-helm](https://github.com/argoproj/argo-helm) | Apache-2.0 |  |
| `kagent-crds` | 1.0.0 | [kagent-dev/kagent](https://github.com/kagent-dev/kagent) | Apache-2.0 |  |
| `kagent` | 1.0.0 | [kagent-dev/kagent](https://github.com/kagent-dev/kagent) | Apache-2.0 | subcharts kagent-tools (kagent-dev/tools), oauth2-proxy (oauth2-proxy/manifests) and its redis-ha; all Apache-2.0; patched: `0001-toolserver-release-namespace.patch` |
| `substrate-crds` | 1.0.1 | [agent-substrate/substrate](https://github.com/agent-substrate/substrate) | Apache-2.0 |  |
| `substrate-podcert` | 1.0.1 | [agent-substrate/substrate](https://github.com/agent-substrate/substrate) | Apache-2.0 |  |
| `substrate-atelet` | 1.0.1 | [agent-substrate/substrate](https://github.com/agent-substrate/substrate) | Apache-2.0 |  |
| `substrate` | 1.0.1 | [agent-substrate/substrate](https://github.com/agent-substrate/substrate) | Apache-2.0 | patched: `0001-credential-provider-namespaced-secret-rbac.patch`, `0002-gvisor-asset-base-url.patch` |
| `strimzi-kafka-operator` | 1.1.0 | [strimzi/strimzi-kafka-operator](https://github.com/strimzi/strimzi-kafka-operator) | Apache-2.0 |  |
| `agentgateway-crds` | v1.7.0 | [agentgateway/agentgateway](https://github.com/agentgateway/agentgateway) | Apache-2.0 |  |
| `agentgateway` | v1.7.0 | [agentgateway/agentgateway](https://github.com/agentgateway/agentgateway) | Apache-2.0 |  |
| `cert-manager` | v1.21.3 | [cert-manager/cert-manager](https://github.com/cert-manager/cert-manager) | Apache-2.0 |  |
| `trust-manager` | v0.25.0 | [cert-manager/trust-manager](https://github.com/cert-manager/trust-manager) | Apache-2.0 |  |
| `opensearch-operator` | 3.0.14 | [opensearch-project/opensearch-k8s-operator](https://github.com/opensearch-project/opensearch-k8s-operator) | Apache-2.0 |  |
| `opensearch-cluster` | 3.3.5 | [opensearch-project/opensearch-k8s-operator](https://github.com/opensearch-project/opensearch-k8s-operator) | Apache-2.0 |  |
| `spark-kubernetes-operator` | 1.8.0 | [apache/spark-kubernetes-operator](https://github.com/apache/spark-kubernetes-operator) | Apache-2.0 | patched: `0001-workload-deletecollection.patch` |
| `clickhouse-operator` | 0.0.9 | [ClickHouse/clickhouse-operator](https://github.com/ClickHouse/clickhouse-operator) | Apache-2.0 | upstream chart `clickhouse-operator-helm`; patched: `0001-manager-role-per-watched-namespace.patch` |
| `clickhouse-cluster` | 0.0.9 | [ClickHouse/clickhouse-operator](https://github.com/ClickHouse/clickhouse-operator) | Apache-2.0 | upstream chart `clickhouse-cluster-helm` |
| `polaris` | 1.8.0 | [apache/polaris](https://github.com/apache/polaris) | Apache-2.0 |  |
| `kube-prometheus-stack` | 93.4.0 | [prometheus-community/helm-charts](https://github.com/prometheus-community/helm-charts) | Apache-2.0 | subcharts grafana (grafana/helm-charts), kube-state-metrics, prometheus-node-exporter, prometheus-windows-exporter, crds; all Apache-2.0 |
| `jaeger` | 4.20.1 | [jaegertracing/helm-charts](https://github.com/jaegertracing/helm-charts) | Apache-2.0 | subchart common (Bitnami, Apache-2.0); patched: `0001-release-scoped-configmaps.patch` |
| `rustfs` | 1.0.7 | [rustfs/helm](https://github.com/rustfs/helm) | Apache-2.0 |  |
| `agentregistry` | 0.4.0 | [agentregistry-dev/agentregistry](https://github.com/agentregistry-dev/agentregistry) | Apache-2.0 |  |

## Vendored Kubernetes manifests

| File | Upstream | License |
|---|---|---|
| `infrastructure/products/keycloak/operator/keycloak-operator.yaml`, `kind/keycloak-operator-manifests.yaml` | [keycloak/keycloak-k8s-resources](https://github.com/keycloak/keycloak-k8s-resources) | Apache-2.0 |
| `infrastructure/products/kafka/monitoring/dashboards/*.json` (Grafana dashboards, unmodified; 1.1.0 `examples/metrics`) | [strimzi/strimzi-kafka-operator](https://github.com/strimzi/strimzi-kafka-operator) | Apache-2.0 |

All other files under `infrastructure/products/` (config jobs, dashboards, monitoring templates) are original to
this repository. The relabelings of `infrastructure/products/kafka/monitoring/podmonitors` follow Strimzi's example
PodMonitor (Apache-2.0).

## Container images

[scripts/staging/mirror-images.sh](scripts/staging/mirror-images.sh) copies these upstream images **unmodified**
(all architectures) to `ghcr.io/archistrate/`. The lists live in `infrastructure/images/*/images.yaml`. Each image
carries its upstream licenses. For the copyleft components, the corresponding source is the upstream source at the
same tag: [grafana/grafana](https://github.com/grafana/grafana) for Grafana (AGPL-3.0), and the Alpine, BusyBox,
Debian and Ubuntu source archives for the base OS layers. If a copyleft component is ever patched or rebuilt here, its source
must be published with it. Images that contain proprietary software (marked below) are mirrored for the owner's
cluster only and their GHCR packages stay private.

| Upstream image | License |
|---|---|
| `cr.agentgateway.dev/agentgateway` | Apache-2.0 |
| `cr.agentgateway.dev/controller` | Apache-2.0 |
| `docker.io/apache/polaris` | Apache-2.0 |
| `docker.io/apache/polaris-admin-tool` | Apache-2.0 |
| `docker.io/apache/spark` | Apache-2.0 |
| `docker.io/apache/spark-kubernetes-operator` | Apache-2.0 |
| `docker.io/clickhouse/clickhouse-keeper` | Apache-2.0; Alpine base (MIT), BusyBox GPL-2.0, glibc LGPL-2.1 |
| `docker.io/clickhouse/clickhouse-server` | Apache-2.0; Ubuntu packages (mixed, incl. GPL) |
| `docker.io/grafana/grafana` | **AGPL-3.0** |
| `docker.io/jaegertracing/jaeger` | Apache-2.0 |
| `docker.io/library/alpine` | MIT (Alpine); BusyBox GPL-2.0 |
| `docker.io/library/busybox` | GPL-2.0 |
| `docker.io/library/nats` | Apache-2.0 |
| `docker.io/library/python` | PSF-2.0; Debian packages (mixed, incl. GPL) |
| `docker.io/natsio/nats-server-config-reloader` | Apache-2.0 |
| `docker.io/natsio/prometheus-nats-exporter` | Apache-2.0 |
| `docker.io/opensearchproject/data-prepper` | Apache-2.0 |
| `docker.io/opensearchproject/opensearch` | Apache-2.0 |
| `docker.io/opensearchproject/opensearch-dashboards` | Apache-2.0 |
| `docker.io/opensearchproject/opensearch-operator` | Apache-2.0 |
| `docker.io/rustfs/rc` | Apache-2.0 |
| `docker.io/rustfs/rustfs` | Apache-2.0 |
| `ghcr.io/agentregistry-dev/agentregistry/server` | Apache-2.0 |
| `ghcr.io/clickhouse/clickhouse-operator` | Apache-2.0 |
| `ghcr.io/cloudnative-pg/cloudnative-pg` | Apache-2.0 |
| `ghcr.io/cloudnative-pg/plugin-barman-cloud` | Apache-2.0 |
| `ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar` | Apache-2.0 |
| `ghcr.io/cloudnative-pg/postgresql` | PostgreSQL; Debian packages (mixed, incl. GPL) |
| `ghcr.io/external-secrets/external-secrets` | Apache-2.0 |
| `ghcr.io/kagent-dev/kagent/claude-harness` | Apache-2.0 (kagent) + **proprietary** Claude Code CLI (Anthropic terms): the mirror stays **private** |
| `ghcr.io/kagent-dev/kagent/codex-harness` | Apache-2.0 (kagent, OpenAI Codex CLI) |
| `ghcr.io/kagent-dev/kagent/controller` | Apache-2.0 |
| `ghcr.io/kagent-dev/kagent/golang-adk` | Apache-2.0 |
| `ghcr.io/kagent-dev/kagent/tools` | Apache-2.0 |
| `ghcr.io/kagent-dev/kagent/ui` | Apache-2.0 |
| `ghcr.io/kagent-dev/substrate/ate-idp-server` | Apache-2.0 |
| `ghcr.io/kagent-dev/substrate/ateapi` | Apache-2.0 |
| `ghcr.io/kagent-dev/substrate/atecontroller` | Apache-2.0 |
| `ghcr.io/kagent-dev/substrate/atelet` | Apache-2.0 |
| `ghcr.io/kagent-dev/substrate/ateworker-gvisor` | Apache-2.0 |
| `ghcr.io/kagent-dev/substrate/kubernetes-secrets` | Apache-2.0 |
| `ghcr.io/kagent-dev/substrate/objectstore-plugin` | Apache-2.0 |
| `ghcr.io/kagent-dev/substrate/podcertcontroller` | Apache-2.0 |
| `quay.io/argoproj/argo-events` | Apache-2.0 |
| `quay.io/argoproj/argo-workflows-crdinstaller` | Apache-2.0 |
| `quay.io/argoproj/argocd` | Apache-2.0 |
| `quay.io/argoproj/argocli` | Apache-2.0 |
| `quay.io/argoproj/argoexec` | Apache-2.0 |
| `quay.io/argoproj/workflow-controller` | Apache-2.0 |
| `quay.io/jetstack/cert-manager-acmesolver` | Apache-2.0 |
| `quay.io/jetstack/cert-manager-cainjector` | Apache-2.0 |
| `quay.io/jetstack/cert-manager-controller` | Apache-2.0 |
| `quay.io/jetstack/cert-manager-startupapicheck` | Apache-2.0 |
| `quay.io/jetstack/cert-manager-webhook` | Apache-2.0 |
| `quay.io/jetstack/trust-manager` | Apache-2.0 |
| `quay.io/keycloak/keycloak` | Apache-2.0 |
| `quay.io/keycloak/keycloak-operator` | Apache-2.0 |
| `quay.io/kiwigrid/k8s-sidecar` | MIT |
| `quay.io/oauth2-proxy/oauth2-proxy` | MIT |
| `quay.io/prometheus-operator/prometheus-config-reloader` | Apache-2.0 |
| `quay.io/prometheus-operator/prometheus-operator` | Apache-2.0 |
| `quay.io/prometheus/alertmanager` | Apache-2.0 |
| `quay.io/prometheus/node-exporter` | Apache-2.0 |
| `quay.io/prometheus/prometheus` | Apache-2.0 |
| `quay.io/strimzi/kafka` | Apache-2.0 |
| `quay.io/strimzi/operator` | Apache-2.0 |
| `registry.k8s.io/kube-state-metrics/kube-state-metrics` | Apache-2.0 |

### Platform-built images

[scripts/staging/build-images.sh](scripts/staging/build-images.sh) builds these from Dockerfiles in this repository
(Apache-2.0) on top of upstream bases, which keep their own licenses:

| Image | Base and contents | Licenses of the base and contents |
|---|---|---|
| `grafana-clickhouse-datasource` | `busybox` + Grafana's ClickHouse data source plugin (unmodified, signed) | GPL-2.0; Apache-2.0 |
| `opensearch` | `opensearchproject/opensearch` + plugins | Apache-2.0 |
| `opensearch-mcp-server` | `python:slim` + `opensearch-mcp-server-py` (PyPI) | PSF-2.0, Debian packages; Apache-2.0 |
| `spark` | `apache/spark` + Maven Central jars | Apache-2.0 |
| `substrate` (bootstrap tools) | `alpine` + `kubectl`, `kubectl-ate` | MIT, GPL-2.0 (BusyBox); Apache-2.0 |
