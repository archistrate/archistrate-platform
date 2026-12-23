# Repository Structure Overview

This repository follows an **environment‑first GitOps layout**, where each environment (`kind`, `dev`, `prod`, etc.) contains its own configuration for every platform component (Postgres, Kafka, External Secrets, KAgent, etc.). This structure is intentional and aligns with **canonical GitOps, Argo CD, and platform‑engineering best practices**.

---

## 📁 Top‑Level Layout

```
infrastructure/
  bootstrap/        # Argo CD bootstrap umbrella chart — the one manual step (PRIMARY GitOps entry)
  charts/           # vendored Helm charts (unpacked, in git)
  chart-patches/    # local fixes re-applied to vendored charts by mirror-charts.sh
                    #   (clickhouse-operator, jaeger, kagent, spark-kubernetes-operator, substrate)
  images/           # per-product image tracking (images.yaml) + Dockerfiles of platform-built images
  products/         # environment-agnostic raw manifests / kustomize bases (operators with no Helm chart, config Jobs)
  environments/     # per-environment config + the static ApplicationSets
    kind/
    dev/
    prod/
  registry.yaml     # chart version pins — source of truth for the mirror scripts
  terraform/        # EKS/cloud substrate (VPC, EKS, IAM, ECR) — NOT applied to kind
  ADDING-A-PRODUCT.md  UPGRADING.md  FOLDERS.md   # agent playbooks / runbooks
```

Each directory serves a specific purpose in the GitOps workflow.

> **Product design docs** live outside this tree, in the repo-level
> `platforms/<product>/README.md` (decisions, capabilities matrix, deferred
> items, runbooks) — e.g. [platforms/opensearch](../platforms/opensearch/README.md),
> [platforms/cert-manager](../platforms/cert-manager/README.md).

> **GitOps delivery: app-of-applicationsets (primary).** Products are delivered
> by a self-managed `<env>-applicationsets` root that reconciles the static
> `ApplicationSet` files under `environments/<env>/applicationsets/`, rendered by
> the `bootstrap/` chart. The legacy **app-of-apps** path (`releases/` +
> `projects/`) has been **removed** — see
> [ADDING-A-PRODUCT.md](ADDING-A-PRODUCT.md) and
> [bootstrap/README.md](bootstrap/README.md).

> **Environment status.** `kind` and `dev` are fully built on the ApplicationSet
> pipeline (same product set; `dev` swaps kind's local fakes for AWS-native
> patterns — see [environments/dev/README.md](environments/dev/README.md)).
> `prod` is still the legacy/placeholder shape; migrate it to match `dev` when
> needed. `terraform/` provisions the AWS substrate the cloud environments run
> on (see [terraform/README.md](terraform/README.md)); it does **not** touch
> kind, which keeps its existing local flow.

---

# 🌍 environments/  
### Environment‑First, Product‑Second

GitOps systems (Argo CD, Flux, Weave GitOps) deploy **clusters**, not individual products.  
Each cluster *is* an environment:

- `kind` → local development  
- `dev` → shared development cluster  
- `prod` → production cluster  

Every environment has its own:

- networking rules  
- storage classes  
- RBAC  
- secrets and secret backends  
- resource limits  
- image tags  
- cluster topology  
- compliance requirements  

These differences apply **across all products**, not inside a single product.  
Therefore, the environment must be the top‑level organizing unit.

---

## 📦 Why Products Repeat Inside Each Environment

Each product behaves differently depending on the environment.

Example: **Postgres**

- dev may use `local-path` storage  
- prod may use `gp3` or premium SSD  
- dev may allow open networking  
- prod may enforce strict NetworkPolicies  
- dev may use test databases  
- prod may use regulated databases  

Example: **External Secrets**

- dev may use a dev Vault backend  
- prod may use a production Vault namespace with different RBAC  

Example: **Kafka**

- dev may run a single broker  
- prod may run a multi‑broker HA cluster  

Because each environment needs its own configuration, **products must repeat inside each environment**.

This gives you:

- clean separation  
- safe upgrades  
- environment‑specific values  
- environment‑specific manifests  
- environment‑specific secrets  
- environment‑specific networking  
- environment‑specific storage  

---

## 📁 Example Environment Structure

```
infrastructure/
  environments/
    kind/
      applicationsets/        # one static ApplicationSet per product tier
        kind-shared-infra.yaml  kind-cert-manager.yaml  kind-postgres.yaml
        kind-kafka.yaml         kind-kagent.yaml        kind-keycloak.yaml
        kind-opensearch.yaml    ...
      bootstrap/
        values.yaml           # per-env overlay for the bootstrap chart:
                              #   AppProject destinationNamespaces, additionalProjects,
                              #   applicationSets include/exclude, Argo CD sizing
      postgres/
        operator-values.yaml
        manifests/
          prereq/             # namespaces.yaml (wave -3) + argocd-rbac.yaml (wave -2)
      kafka/
        values.yaml
        manifests/
      kagent/
        values.yaml
        db-cluster-values.yaml
        manifests/
          prereq/
          external-secrets.yaml  storage.yaml  keycloak-client.yaml  ...
      external-secrets/
        operator-values.yaml
        manifests/
      cert-manager/           # platform PKI product (cert-manager + trust-manager)
        cert-manager-values.yaml  trust-manager-values.yaml
        manifests/
          prereq/
          pki/                # selfSigned Issuer -> root CA -> ClusterIssuer + trust Bundle
      opensearch/             # operator + platform-shared cluster (hybrid model)
        operator-values.yaml  cluster-values.yaml
        manifests/
          prereq/             # namespaces, Argo CD RBAC, local PVs, PriorityClass
          security/           # securityconfig (authn chain, roles, audit)
          config/             # kustomize overlay: REST payloads for the config Job
          certificates.yaml  external-secrets.yaml  keycloak-client.yaml  networking.yaml
      polaris/                # Iceberg REST catalog (no operator; app-owned CNPG DB)
        polaris-values.yaml  db-cluster-values.yaml
        manifests/
          prereq/             # namespace, Argo CD RBAC, DB StorageClass/PV
          bootstrap/          # kustomize overlay: admin-tool bootstrap Sync-hook Job
          config/             # kustomize overlay: files/polaris.json (catalog, principals, grants)
          monitoring/         # Grafana dashboard ConfigMap (all envs)
          external-secrets.yaml  networking.yaml
      monitoring/             # kube-prometheus-stack: operator (monitoring-system) + Prometheus,
                              #   Alertmanager, Grafana + app-owned CNPG DB (monitoring)
        operator-values.yaml  stack-values.yaml  db-cluster-values.yaml
        manifests/
          prereq/             # namespaces, Argo CD RBAC, grafana-db StorageClass/PV (gp3 on EKS)
          external-secrets.yaml  keycloak-client.yaml  networking.yaml  servicemonitors.yaml
      jaeger/                 # Jaeger v2 tracing (no operator -> single namespace `jaeger`):
                              #   chart rendered twice (collector + query), OpenSearch storage
        collector-values.yaml  query-values.yaml
        manifests/
          prereq/             # namespace (trust-bundle label), Argo CD RBAC (+ ListenerPolicies
                              #   in kgateway-system)
          integrations/       # agentgateway.yaml (AgentgatewayPolicy tracing), kgateway.yaml
                              #   (edge ListenerPolicy) + ReferenceGrants
          certificates.yaml  external-secrets.yaml  keycloak-client.yaml
          oauth2-proxy.yaml  networking.yaml
      agentregistry/          # Agent Registry (no operator -> single namespace `agentregistry`):
                              #   server + oauth2-proxy + app-owned CNPG DB
        agentregistry-values.yaml  db-cluster-values.yaml
        manifests/
          prereq/             # namespace (trust-bundle labels), Argo CD RBAC, DB StorageClass/PV
          external-secrets.yaml  keycloak-client.yaml  oauth2-proxy.yaml  networking.yaml
          agentgateway.yaml   # /v0 API + registry MCP routes/policies on the East/West gateway
          kagent.yaml         # RemoteMCPServer (actor JWT) + sample Agent, delivered into `kagent`
      spark/                  # Spark operator (spark-system) + platform data plane (spark)
        operator-values.yaml
        manifests/
          prereq/             # namespaces, Argo CD RBAC
          argo-workflows/     # kustomize overlay -> argo-workflows-system: WorkflowTemplates
                              #   + defaults.json (the env's SparkApplication platform defaults)
          spark-connect/      # Spark Connect SparkApplication + Keycloak-JWT gRPC edge
          monitoring/         # kind only: PodMonitors + Grafana dashboards
          external-secrets.yaml  keycloak-client.yaml  history-server.yaml
          networking.yaml  argo-workflows-rbac.yaml  kafka-integration.yaml
      clickhouse/             # ClickHouse operator (clickhouse-system) + shared cluster (clickhouse)
        operator-values.yaml
        keeper-values.yaml  cluster-values.yaml   # one chart, rendered twice (Keeper first)
        manifests/
          certificates.yaml  external-secrets.yaml  networking.yaml
          keycloak-client.yaml  kafka-integration.yaml   # Kafka ingestion (optional, last wave)
          access/             # kustomize overlay: files/*.sql (users, roles, limits, databases)
          prereq/             # namespaces, Argo CD RBAC, StorageClass
```

A product may ship resources into ANOTHER tier's namespace when it owns them:
product-owned `KeycloakOIDCClient`s land in `keycloak`, and the spark tier's
WorkflowTemplates land in `argo-workflows-system` — toggling the product
removes them with no edit to the host tier.

Each product folder contains **values files** (Helm overrides for that
environment) and a **manifests/** dir (raw resources the chart does not own,
including the `prereq/` bundle: namespaces + Argo CD controller RBAC).

`applicationsets/` and `bootstrap/` are per-environment **wiring**, not products:
`applicationsets/` holds the static `ApplicationSet` files that render each
product's component Applications, and `bootstrap/values.yaml` is the per-env
overlay consumed by the top-level `bootstrap/` chart.

---

# 🧩 charts/  
### Vendored Helm Charts

The `charts/` directory contains **full, unpacked Helm charts** for each product:

```
charts/
  agentgateway/
  agentgateway-crds/
  argo-cd/
  argo-events/
  argo-workflows/
  cert-manager/
  clickhouse-cluster/       # per-instance ClickHouseCluster + KeeperCluster chart
  clickhouse-operator/      # ClickHouse Operator (alpha) + its CRDs
  cloudnative-pg-operator/
  agentregistry/            # Agent Registry server (bundled Postgres disabled)
  cloudnative-pg-cluster/
  external-secrets/
  kagent/
  kagent-crds/
  kube-prometheus-stack/    # rendered twice: operator+CRDs / Prometheus, Alertmanager, Grafana
  opensearch-cluster/       # per-instance OpenSearchCluster chart
  opensearch-operator/
  polaris/                  # Iceberg REST catalog server
  spark-kubernetes-operator/  # Apache Spark K8s Operator (CRDs SparkApplication/SparkCluster)
  strimzi-kafka-operator/
  trust-manager/
```

Vendored charts are **never hand-edited**. Required local fixes live as patches
in `chart-patches/<chart>/*.patch` and are re-applied by
`scripts/staging/mirror-charts.sh` after every vendor run.

Charts are vendored (not referenced remotely) to ensure:

- deterministic deployments  
- PR‑visible diffs  
- chart linting  
- chart validation  
- air‑gapped compatibility  
- reproducible GitOps workflows  

This is the canonical enterprise pattern.

---

# 🖼 images/  
### Image Metadata + Digest Tracking

Each product has its own folder under `images/`, each containing an `images.yaml` file:

```
images/
  agentgateway/
  argo-cd/
  argo-events/
  agentregistry/            # Agent Registry server (mirrored)
  argo-workflows/
  cert-manager/
  clickhouse/               # ClickHouse operator, server, Keeper (mirrored); Grafana plugin (built)
  cloudnative-pg-operator/
  cloudnative-pg-cluster/
  external-secrets/
  kagent/
  keycloak/
  keycloak-operator/
  jaeger/                   # Jaeger v2 image (collector + query)
  monitoring/               # kube-prometheus-stack images (operator, Prometheus, Grafana, ...)
  opensearch/               # images.yaml + Dockerfile (BUILT node image)
  opensearch-mcp-server/    # images.yaml + Dockerfile (BUILT, PyPI-only upstream)
  opensearch-operator/
  polaris/                  # polaris server + admin tool (mirrored)
  spark/                    # images.yaml + Dockerfile (BUILT runtime: Delta, Iceberg/Polaris,
                            #   S3A, Kafka jars baked in) + jobs/ (platform smoke/reference jobs)
  strimzi-kafka/
```

Each `images.yaml` tracks:

- image name  
- role (operator, cluster, bootstrap, sidecar, etc.)  
- source registry  
- tag  
- digest (populated by CI after mirroring or building)  
- `build:` (optional) — the image is **built** by the platform from the
  `Dockerfile` next to `images.yaml` (`scripts/staging/build-images.sh`, CI
  `build-images.yml`) instead of mirrored; `source` is then the base image  

This enables:

- deterministic GitOps deployments  
- safe upgrades  
- drift detection  
- air‑gapped compatibility  
- automated mirroring into GHCR  

---

# 🚀 bootstrap/ + applicationsets/
### Argo CD delivery (app-of-applicationsets)

The **primary** GitOps entry point is the `bootstrap/` umbrella chart plus the
static `ApplicationSet` files under `environments/<env>/applicationsets/`.

```
bootstrap/                       # Argo CD + AppProject + controller RBAC + HTTPRoute
                                 # + the self-managed <env>-applicationsets root
environments/<env>/applicationsets/
  <env>-shared-infra.yaml        # one ApplicationSet per product tier
  <env>-postgres.yaml
  <env>-kagent.yaml
  ...
```

`scripts/bootstrap/deploy-argo-cd.sh <env>` installs the chart, then applies the
ApplicationSets. Each `ApplicationSet` is plain, reviewable YAML — a `list`
generator (one element per component), a `RollingSync` strategy (sync-wave
ordering), and a `templatePatch` that builds each component Application's sources
(vendored chart + `$values`, or a `manifests/` path). Toggle a product by
adding/removing/commenting its file, or scope a subset via
`applicationSets.include`/`exclude` in `environments/<env>/bootstrap/values.yaml`.
See [bootstrap/README.md](bootstrap/README.md) and
[ADDING-A-PRODUCT.md](ADDING-A-PRODUCT.md).

> The legacy **app-of-apps** path (`releases/` component Applications + `projects/`
> AppProjects) has been **removed**. AppProjects are now rendered by the
> `bootstrap/` chart from `environments/<env>/bootstrap/values.yaml`.

---

# 🧱 products/
### Vendored, Environment-Agnostic Raw Manifests

Some operators ship **no Helm chart** — only a raw install manifest (CRDs + RBAC
+ Deployment). These are vendored, environment-agnostic artifacts under
`products/<product>/`:

```
products/
  clickhouse/access-job/    # kustomize BASE: idempotent SQL access Job + script + tests
  clickhouse/backup-job/    # kustomize BASE: backup CronJob (also restores and drills) + script + tests
  clickhouse/grafana-job/   # kustomize BASE: Grafana's organization ClickHouse + data source + tests
  clickhouse/monitoring/    # dashboard ConfigMap; monitors/ = PodMonitors + alerts chart (needs the CRDs)
  keycloak/operator/
  opensearch/config-job/    # kustomize BASE: idempotent REST config Job + script
  polaris/
    bootstrap-job/          # kustomize BASE: admin-tool realm/root bootstrap (Sync hook)
    config-job/             # kustomize BASE: idempotent management-API config Job + tests
    monitoring/             # Grafana dashboard JSON (ConfigMap loaded by the monitoring tier's Grafana)
  spark/
    argo-workflows/         # kustomize BASE: spark-submit WorkflowTemplate + runner
                            #   (spark_submit.py, offline tests) + reference workflows
    monitoring/             # Grafana dashboards (Spark applications, Spark operator)
      podmonitors/          # tiny Helm chart: PodMonitors, rendered only when the
                            #   monitoring.coreos.com CRDs exist (monitoring optional)
  jaeger/
    monitoring/             # tiny Helm chart: ServiceMonitors, PrometheusRule, Prometheus ingress
                            #   for the Monitor tab — rendered only when the CRDs exist
  agentregistry/
    monitoring/             # tiny Helm chart: ServiceMonitor + alert, rendered only when the CRDs exist
  postgres/
```

Unlike `charts/` (templated per environment) these are shared raw manifests
delivered via a `type: path` ApplicationSet element (or referenced as a kustomize
base by an environment overlay — `environments/<env>/opensearch/manifests/config`
adds only that environment's JSON payloads). See the "Operator WITHOUT a Helm
chart" and "REST-only configuration" sections of
[ADDING-A-PRODUCT.md](ADDING-A-PRODUCT.md).

---

# 🗂 registry.yaml
### Chart Pins (mirror source of truth)

`registry.yaml` at the `infrastructure/` root is the **single source of truth**
for the mirror/build scripts (`scripts/staging/mirror-charts.sh`, `mirror-images.sh`,
`build-images.sh`)
and their CI workflows: the GHCR target namespace and each vendored chart's
upstream repo + pinned version. Image tags/digests live per product in
`images/<name>/images.yaml`.

---

# 🏗 terraform/
### Cloud Substrate (EKS, VPC, IAM, ECR)

The `terraform/` directory provisions the AWS infrastructure the **cloud**
environments (`dev`, `prod`) run on — everything Argo CD cannot create for
itself:

```
terraform/
  modules/        vpc, eks, eks-addons, ecr, pod-identity-role, platform
  environments/   dev/, prod/   (thin roots -> module "platform")
  global/         remote-state/ (S3 state bucket + DynamoDB lock table)
```

Terraform owns the **substrate** (VPC, EKS control plane + node groups, baseline
addons, ECR mirror repositories, EKS Pod Identity IAM roles); Argo CD owns
everything **inside** the cluster. The handover point is the bootstrap chart.
This tree is **never applied to kind** — kind keeps its local `kind/scripts/*`
flow. See [terraform/README.md](terraform/README.md).

---

# 🔐 Why Environment‑First Prevents Mistakes

Environment‑first structure prevents accidental cross‑environment contamination such as:

- applying prod StorageClass to dev  
- applying dev ExternalSecret to prod  
- applying dev NetworkPolicy to prod  
- applying prod RBAC to dev  

Each environment is isolated, and each product lives *inside* that isolation boundary.

---

# 📈 Scaling Cleanly

Adding a new product (see [ADDING-A-PRODUCT.md](ADDING-A-PRODUCT.md)):

```
environments/<env>/new-product/                       # values + manifests/prereq
environments/<env>/applicationsets/<env>-new-product.yaml
```

...plus the product's namespaces in `environments/<env>/bootstrap/values.yaml`.

Adding a new environment:

```
environments/perf/
```

No restructuring required.

This structure scales to:

- dozens of products  
- dozens of environments  
- multi‑cluster deployments  
- multi‑team ownership  

---

# ⭐ Summary

**Environment‑first structure is the canonical GitOps pattern.**  
It reflects how clusters are deployed, how configuration differs across environments, and how Argo CD reconciles state.

- Environments are the top‑level boundary.  
- Products repeat inside each environment.  
- Each environment has its own values, manifests, secrets, and overrides.  
- Charts, images, and chart-less product manifests are centralized and environment‑agnostic.
- Static ApplicationSets (rendered by the `bootstrap/` chart) bind everything together for Argo CD.

This structure is safe, scalable, and enterprise‑grade.

---
