# OpenSearch platform

OpenSearch is the platform's **search engine, vector database and agentic-RAG
backend**. It is delivered by the official **OpenSearch Kubernetes Operator**
(control plane) plus its companion **`opensearch-cluster` Helm chart** (one
`OpenSearchCluster` per instance), wired into **Argo CD** as the `kind-opensearch`
ApplicationSet. Its primary consumer is **kagent**: agents reach OpenSearch
through **MCP servers** (fronted by agentgateway) as the retrieval layer of an
agentic RAG process.

> **Come back here first.** This page is the single source of truth for what
> OpenSearch can do *today*, what was **deferred**, why each decision was made,
> and what still needs verifying. It is updated at the end of every phase.

> TL;DR of the decisions:
> - **Operator + cluster chart** (both vendored), not the standalone
>   `opensearch`/`opensearch-dashboards` charts. Same shape as CloudNativePG.
> - **Hybrid data-plane model**: one **shared operator** (all namespaces) + one
>   **platform-shared cluster** in `opensearch`; any app that needs isolation
>   deploys its **own** cluster with the same chart in its own namespace.
> - **PKI from the new `cert-manager` product** (platform CA + trust-manager
>   bundle). The operator generates **no** certificates.
> - **Identity-driven authorization**: humans via **Keycloak SSO** (Dashboards),
>   workloads via **Keycloak JWT**, **Kubernetes ServiceAccount JWT** or **mTLS
>   client certs**. Only two internal users exist (break-glass `admin`,
>   `kibanaserver`).
> - **Config-as-code over REST**: roles/mappings in the securityconfig Secret;
>   templates/ISM/(later) AI objects applied by the idempotent
>   `opensearch-config` Job — because the operator's auxiliary CRDs are
>   **deprecated** (removed in operator v4).
> - **REST API is in-cluster only**; Dashboards is the only North/South route.

---

## 1. Capabilities matrix

Legend: ✅ implemented · 🧪 implemented, verified on a throwaway kind cluster,
not yet on the full platform kind cluster · 🟡 partial · ⏸ deferred (see §2) ·
⏳ planned for a later phase · — not applicable

| Capability | kind | dev | prod | Phase | Notes |
|---|---|---|---|---|---|
| Operator (`opensearch-operator` 3.0.14 / app 3.0.0), cluster-wide watch | 🧪 | ⏳ | ⏳ | 1 | `opensearch.org/v1` only (`legacyAPI.enabled: false`) |
| Operator validating webhook (cert-manager-issued serving cert) | 🧪 | ⏳ | ⏳ | 1 | |
| Shared `OpenSearchCluster opensearch` (OpenSearch 3.9.0) | 🧪 | ⏳ | ⏳ | 1 | kind: 3 nodes × all roles |
| Platform-built image (+ `repository-s3`, `prometheus-exporter`) | ✅ | ⏳ | ⏳ | 1 | built locally; CI `build-images.yml` pushes to GHCR |
| TLS HTTP + transport from cert-manager, hot reload | 🧪 | ⏳ | ⏳ | 1 | `CN=opensearch-node`, PKCS#8 |
| Persistent storage (local PVs, claimRef-pinned, one per worker) | ✅ | ⏳ gp3 | ⏳ gp3 | 1 / 3 | PVC names `data-opensearch-nodes-N` verified from operator source |
| PDB (minAvailable 2), hard anti-affinity, PriorityClass `opensearch-data` | ✅ | ⏳ | ⏳ | 1 | |
| OpenSearch Dashboards 3.9.0 behind kgateway (`opensearch.local`) | ✅ | ⏳ | ⏳ | 1 | needs the full kind cluster (Keycloak) to verify live |
| Dashboards **Keycloak SSO** (native OIDC, product-owned client) | ✅ | ⏳ | ⏳ | 1 | roles via `microprofile-jwt` `groups` claim |
| REST authn: break-glass basic (`admin`) | 🧪 | ⏳ | ⏳ | 1 | |
| REST authn: **mTLS client certificate** (`clientcert`) | 🧪 | ⏳ | ⏳ | 1 | `CN=opensearch-config` → `all_access` verified |
| REST authn: **Keycloak JWT** (client-credentials M2M) | ✅ | ⏳ | ⏳ | 1 | same mechanism as the verified K8s JWT domain; live check pending |
| REST authn: **Kubernetes ServiceAccount JWT** (audience `opensearch`) | 🧪 | ⏳ | ⏳ | 1 | wrong audience → 401 verified |
| Identity-driven RBAC (realm roles → backend roles → OpenSearch roles) | ✅ | ✅ realm | ✅ realm | 1 | `platform_rag_read` / `platform_rag_write` |
| Security **audit logging** (`security-auditlog-*`) | 🧪 | ⏳ | ⏳ | 1 | |
| **ISM** retention (`platform-audit-retention`, kind 3d) | 🧪 | ⏳ 14d | ⏳ 90d | 1 | attaches to existing indices too |
| Index/component templates (`rag-*`: k-NN, 1536-dim embedding, `acl_groups`) | 🧪 | ⏳ | ⏳ | 1 | |
| Idempotent REST config Job (`opensearch-config`) | 🧪 | ⏳ | ⏳ | 1 | verified twice against a real 3.9.0 node: unchanged on re-run |
| **NetworkPolicies** (default-deny + allow-lists) | ✅ | ⏳ | ⏳ | 1 | |
| Argo CD health checks (`OpenSearchCluster`, trust-manager `Bundle`) | ✅ | ✅ | ✅ | 1 | verified with `argocd admin settings resource-overrides health` v3.5.2 |
| Vector DB / k-NN / neural + hybrid search (plugins present) | 🟡 | ⏳ | ⏳ | 1 / 2 | plugins + schema ready; embedding model wiring = phase 2 |
| ML Commons **OpenAI connector via agentgateway LLM egress** | ⏳ | ⏳ | ⏳ | 2 | |
| Ingest pipeline (chunk + embed), search pipelines (hybrid, RAG) | ⏳ | ⏳ | ⏳ | 2 | |
| **Built-in MCP server** (`/_plugins/_ml/mcp`) + tool registration | ⏳ | ⏳ | ⏳ | 2 | |
| Standalone **opensearch-mcp-server-py** (platform-built image 0.12.0) | 🟡 | ⏳ | ⏳ | 2 | image built + CI; Deployment = phase 2 |
| agentgateway MCP routes + kagent `RemoteMCPServer`s + sample RAG agent | ⏳ | ⏳ | ⏳ | 2 | |
| **Agentic memory** (OpenSearch 3.3+) | ⏳ | ⏳ | ⏳ | 2 | |
| **Data Prepper** (Kafka `rag-documents` → `rag-*`, mTLS) | ⏳ | ⏳ | ⏳ | 2 | |
| **S3 snapshots** + snapshot policy (Pod Identity) | — | ⏳ | ⏳ | 3 | no S3 on kind |
| Prometheus metrics (`/_prometheus/metrics`) + ServiceMonitor | 🟡 | ⏳ | ⏳ | 1 / 3 | endpoint baked in; kind has no Prometheus Operator CRDs |
| Dedicated tainted node group, zone awareness, HA topology | — | ⏳ | ⏳ | 3 | Terraform `eks` module gains taints |
| **OBO** end-user token propagation + DLS/FLS | ⏳ | ⏳ | ⏳ | 4 | `acl_groups` field already in the schema |

## 2. Deferred / not implemented (and how to add each later)

| Item | Why deferred | How to add it later |
|---|---|---|
| **External REST API exposure** | Decision: REST stays in-cluster (smaller attack surface; agents go through agentgateway/MCP). | Add an HTTPRoute (`opensearch-api.<domain>`) on the existing `:443` listener + a `BackendTLSPolicy` re-encrypting to `opensearch:9200` with the platform CA; extend the `opensearch-nodes` NetworkPolicy to admit `kgateway-system`. TLS passthrough (Kafka-style SNI listener) is the alternative but needs a kind port mapping + cluster recreate. |
| **Dashboards multi-tenancy** | Out of scope for now. | Set `opensearch_security.multitenancy.enabled: "true"`, add `tenants.yml` + `tenantPermissions` in `securityconfig.yaml`, map tenants to realm roles. |
| **Platform log store** (Fluent Bit → OpenSearch) | Not requested now; observability is AMP/Grafana in dev/prod. | Add a Fluent Bit (or Data Prepper OTel) tier writing `logs-*` with an ISM rollover/delete policy and a `platform_logs_write` role mapped to an mTLS client cert. |
| **Dremio coexistence** | Dremio is not planned. Dremio ships its OWN operator fork (`opensearch.dremio.io`) and an app-owned 3-node cluster (ML Commons on, K8s-SA-JWT auth). | If Dremio arrives: keep our operator on `opensearch.org` (no group clash), set `manager.watchNamespace` to an explicit list that EXCLUDES the Dremio namespace, and treat Dremio's cluster as app-owned. |
| **Local/in-cluster ML models** | Decision: remote OpenAI via agentgateway (no GPU/CPU-heavy ML nodes). | Add an `ml`-only node pool, set `plugins.ml_commons.only_run_on_ml_node: "true"`, register a pre-trained model in the config Job (needs egress to `artifacts.opensearch.org` or an uploaded model). |
| **OpenTelemetry → Data Prepper** (traces/logs/metrics) | Only the Kafka RAG pipeline was selected. | Add an `otel-*` pipeline to the Data Prepper values + Observability index templates. |
| **PostgreSQL CDC → OpenSearch** | OpenSearch needs no database; CDC is a future data-integration feature. | Debezium (Kafka Connect, Strimzi) → Kafka topic → Data Prepper → `rag-*`/app indices. |
| **Snapshots on kind** | No S3 and no RWX shared filesystem on kind. | Add MinIO (S3-compatible) or an NFS RWX volume + `path.repo`. |
| **Dashboards in-cluster TLS** | TLS terminates at kgateway; the hop is restricted by NetworkPolicy. | `dashboards.tls.enable: true` with a cert-manager secret + a kgateway `BackendTLSPolicy`. |
| **Operator → OpenSearch via mTLS** | Operator uses the break-glass `admin` basic credentials (upstream default). | Set `security.config.operatorClientCert` to a cert-manager client cert mapped to `all_access`. |
| Phases **2, 3, 4** | Delivered as separate PRs (phased plan). | See §8 "Roadmap". |

## 3. Decisions record (and the research behind them)

| Decision | Choice | Rationale |
|---|---|---|
| Install method | **Operator chart + `opensearch-cluster` chart** | Operator gives safe rolling upgrades, scaling, TLS hot-reload, securityconfig lifecycle, snapshot repos. The standalone `opensearch`/`opensearch-dashboards` charts (3.9.0, maintained) are plain StatefulSets with none of that. |
| Sharing model | **Hybrid** | OpenSearch behaves like PostgreSQL (shared operator, data plane on demand), **not** Kafka (central cluster + centrally managed topics). Dremio 26 confirms this (bundles a forked operator 3.0.2 and stamps its own cluster). A shared cluster still makes sense for the platform knowledge base + Dashboards. |
| Versions | Operator **3.0.14** chart (app 3.0.0), cluster chart **3.3.5**, OpenSearch/Dashboards **3.9.0** | Latest GA (Sep 2026). Operator 3.0 supports 2.19.2 → latest 3.x. Chart 3.0.15 exists on `main` only (unpublished). |
| API group | `opensearch.org/v1`, `legacyAPI.enabled: false` | Greenfield; `opensearch.opster.io` is deprecated. |
| PKI | **cert-manager product** (CNCF), platform CA `ClusterIssuer` + trust-manager `Bundle` | Operator webhook requires cert-manager; one trust root for every consumer; automatic rotation; reusable by future products. |
| Security objects | **securityconfig Secret** (Git) | `OpensearchUser/Role/UserRoleBinding/ActionGroup/Tenant` CRDs are deprecated (removed in v4). Access is granted by **identity** (Keycloak realm role, SA subject, cert CN), not by per-consumer CRs. |
| Templates/ISM/snapshots/AI | **REST via the `opensearch-config` Job** | Their CRDs are deprecated too; ML/AI objects never had CRDs. Upstream recommends REST/Terraform; a Sync-hook Job is the GitOps-native REST path. |
| Workload auth | Keycloak JWT + K8s SA JWT + mTLS (+ OBO in phase 4) | No shared passwords for workloads. K8s SA JWT is the Dremio pattern (zero secrets). mTLS covers clients that can't send a Bearer token (Data Prepper, config Job). |
| Plugins | **Baked into a platform image** | No runtime downloads/egress; the operator's `monitoring.enable` re-installs the exporter at every start and fails on a baked plugin, so it stays off. |
| Models | Remote **OpenAI via agentgateway** | Reuses the kagent OpenAI key; centrally governed egress; no ML node pool. |
| MCP | **Both** built-in ML Commons MCP and `opensearch-mcp-server-py` | Built-in = zero extra image, tools run in-cluster; py server = richer tool set, multi-cluster, header (Bearer) passthrough for OBO. |
| kind sizing | 3 nodes × 512m heap / 1.5Gi limit | Real quorum + replica placement while fitting a 15 GiB host (~6 GiB total incl. Dashboards). |
| dev/prod placement | Dedicated tainted memory-optimised node group | Isolates JVM/page-cache-heavy pods; predictable capacity. |
| PostgreSQL | **No integration required** | OpenSearch needs no DB; kagent long-term memory stays on **pgvector**. |

**Dremio pattern reviewed** (dremio-helm 3.2.12): forked operator subchart, app-owned
`OpenSearchCluster` (3 × `cluster_manager,data,ml,ingest`, 16Gi/2CPU/100Gi prod,
3Gi/1.5CPU/10Gi minimal, PDB minAvailable 2, hard anti-affinity), ML Commons
`only_run_on_ml_node: false`, Dashboards off, `openid` authc against the Kubernetes
SA issuer (via a small JWKS proxy), audit `noop`, certificates hot-reload. We adopted
the topology, ML settings and SA-JWT idea; we improved on JWKS access (documented
issuer-discovery binding on kind / public EKS issuer), audit (on), and PKI
(cert-manager).

## 4. Architecture

### Namespaces and ownership

| Namespace | Owner | Contents |
|---|---|---|
| `opensearch-system` | opensearch tier | operator Deployment, webhook Service + cert (cert-manager `Issuer`/`Certificate` from the chart) |
| `opensearch` | opensearch tier | `OpenSearchCluster opensearch` (StatefulSet `opensearch-nodes`, bootstrap pod), Dashboards, `opensearch-securityconfig`, Certificates, ExternalSecrets, `opensearch-config` Job, NetworkPolicies, HTTPRoutes |
| `keycloak` | opensearch tier (product-owned CRs) | `KeycloakOIDCClient opensearch-dashboards` + ESO-sourced secret |
| `cert-manager` | **cert-manager product** | ClusterIssuer `platform-internal-ca`, Bundle `platform-ca-bundle` (see [cert-manager README](../cert-manager/README.md)) |

### Operator product decision (ADDING-A-PRODUCT)

| Question | Answer |
|---|---|
| CRDs / cluster RBAC? | Yes: 10 `opensearch.org` CRDs, ClusterRoles (cluster-wide watch), `ValidatingWebhookConfiguration`. All already allowed by the bootstrap ClusterRole. |
| Does the chart create the workload? | No. The `opensearch-cluster` chart (wave 1) creates the `OpenSearchCluster`. |
| Wave 0 | operator, Keycloak client, ExternalSecrets, Certificates, securityconfig |
| Wave 1 | `OpenSearchCluster` (+ Dashboards) |
| Wave 2 / 3 | REST config Job / networking |
| Images now vs later | now: operator, opensearch (built), dashboards, busybox, python; phase 2: mcp-server (built), data-prepper |

### ApplicationSet waves (`kind-opensearch`)

| Wave | Element | Gate (health) |
|---|---|---|
| -2 | `prereq` — namespaces, Argo CD RBAC, StorageClass + 3 local PVs, PriorityClass | — |
| 0 | `operator`, `keycloak-client`, `secrets`, `certificates`, `security` | Certificates Ready, ExternalSecrets synced, KeycloakOIDCClient reconciled |
| 1 | `cluster` (OpenSearchCluster + Dashboards) | Lua: phase `RUNNING` + health green/yellow |
| 2 | `config` (Sync-hook Job) | Job success |
| 3 | `networking` | Routes accepted |

Cross-tier prerequisites: **cert-manager** (`kind-cert-manager.yaml`),
**keycloak**, **shared-infra** (ESO). Host prerequisite: `vm.max_map_count ≥ 262144`.

### Security model

```
                 ┌────────────── authc chain (config.yml) ───────────────┐
 Human ─SSO────▶ │ 2 openid_keycloak  iss=https://iam.local/realms/platform│ roles_key: groups
 Agent/M2M ─JWT▶ │ 2 openid_keycloak  (client-credentials token)           │  → backend roles
 Pod ─SA JWT───▶ │ 3 openid_kubernetes  aud=opensearch                     │ user = system:serviceaccount:ns:sa
 Job/ingest mTLS▶│ 1 clientcert        CN=<name>                           │ user = CN
 Break-glass ──▶ │ 0 basic (internal)  admin / kibanaserver only           │
                 └─────────────────────────────────────────────────────────┘
```

| Keycloak realm role (group) | OpenSearch roles |
|---|---|
| `opensearch-admin` (`opensearch-admins`) | `all_access`, `security_manager`, `kibana_user` |
| `opensearch-user` (`opensearch-users`) | `readall`, `kibana_user` |
| `opensearch-rag-reader` | `platform_rag_read`, `kibana_user` |
| `opensearch-rag-writer` | `platform_rag_write`, `platform_rag_read`, `kibana_user` |

| Subject | Role |
|---|---|
| `admin` (internal, backend role `admin`) | `all_access` (break-glass; operator API user) |
| `kibanaserver` (internal) | `kibana_server` |
| `CN=opensearch-config` (mTLS) | `all_access` (platform REST config) |
| `CN=opensearch-admin` (mTLS, `adminDn`) | super-admin for `securityadmin` only |

Certificates (all from `ClusterIssuer platform-internal-ca`, 90d, renew at 30d):
`opensearch-node-tls` (HTTP + transport, `nodesDn: CN=opensearch-node`),
`opensearch-admin-tls` (`adminDn: CN=opensearch-admin`), `opensearch-config-client-tls`.

## 5. Consumer onboarding guide

### A) Use the platform-shared cluster (default)

1. **Pick an identity**:
   - Agent / service with a Keycloak client → request a client-credentials token;
     grant its **service account** the realm role `opensearch-rag-reader` (or `-writer`).
   - In-cluster pod with no Keycloak client → mount a **projected ServiceAccount
     token** with `audience: opensearch` and send it as `Authorization: Bearer`;
     add `system:serviceaccount:<ns>:<sa>` under the right role in
     `roles_mapping.yml` (opensearch tier PR).
   - Batch/ingestion tool that can't send a Bearer token → a cert-manager
     `Certificate` (client auth) from `platform-internal-ca`; map its CN.
2. **Trust the CA**: label your namespace `platform.devenv/trust-bundle: "true"`
   and mount ConfigMap `platform-ca-bundle` (`ca.crt`).
3. **Endpoint**: `https://opensearch.opensearch.svc.cluster.local:9200` (allow your
   namespace in the `opensearch-nodes` NetworkPolicy, or go through agentgateway).
4. **Indices**: write to `rag-<yourapp>` to inherit the `platform-rag` template
   (k-NN + chunk schema). Need a new role/template? Add it to `securityconfig.yaml`
   / the config Job payloads in an opensearch-tier PR (identity-driven, reviewed).

### B) Own a dedicated cluster (isolation / scale / different lifecycle)

Deploy the vendored `infrastructure/charts/opensearch-cluster` chart in **your**
namespace from **your** ApplicationSet (copy `cluster-values.yaml`,
`certificates.yaml`, `security/`, `external-secrets.yaml`, `config/`), with your
own Certificates (DNS names for your namespace) and securityconfig. The shared
operator (cluster-wide watch) reconciles it. Add your namespace to the AppProject
+ your prereq RBAC. This is exactly what Dremio does with its embedded operator.

## 6. Runbooks

**Break-glass login**
```bash
kubectl -n opensearch get secret opensearch-local-vault -o jsonpath='{.data.admin-password}' | base64 -d; echo   # kind
kubectl -n opensearch port-forward svc/opensearch 9200:9200
curl --cacert <(kubectl -n opensearch get cm platform-ca-bundle -o jsonpath='{.data.ca\.crt}') \
  -u admin:<password> https://localhost:9200/_plugins/_security/authinfo
```

**Change roles / mappings / authn** — edit
`environments/<env>/opensearch/manifests/security/securityconfig.yaml`, push; the
operator re-runs `opensearch-securityconfig-update`. Check:
`kubectl -n opensearch logs job/opensearch-securityconfig-update` (the job re-applies
ALL files: anything created only via the REST API/Dashboards is overwritten).

**Change templates / ISM / settings** — edit `manifests/config/files/*.json`
(+ list new files in `kustomization.yaml`); Argo CD re-runs the `opensearch-config`
Sync hook. Logs: `kubectl -n opensearch logs job/opensearch-config`.

**Rotate a password** — `admin`/`kibanaserver`: change the vault entry (kind:
`opensearch-local-vault`; dev/prod: AWS SM `devenv-<env>/opensearch`); ESO updates the
credentials Secret and the operator re-hashes + re-applies. Dashboards OIDC secret:
same vault key feeds both the Keycloak client and Dashboards (restart Dashboards).

**Certificates** — leaf certs renew automatically and hot-reload. Force:
`cmctl renew -n opensearch opensearch-node`. CA rotation: see the cert-manager README.

**Scaling / disk** — change `nodePools[].replicas` (the operator drains + uses voting
exclusions); `diskSize` expansion needs an expandable StorageClass (gp3 in dev/prod;
kind local PVs are fixed).

**Upgrades** — see [UPGRADING.md](../../infrastructure/UPGRADING.md) "Special case —
OpenSearch".

**kind recreate** — `kind/scripts/deploy-kind-argocd.sh` wipes
`local_mount/opensearch-data/*` (cluster UUID + security index can't survive a fresh
`OpenSearchCluster`) and sets `vm.max_map_count`.

## 7. Open verification items / known gaps (kept current)

| Item | Status |
|---|---|
| Full kind run (recreate cluster after `build-images.yml`/`mirror-images.yml` push the new images to GHCR) | **pending** — throwaway single-node test passed (certs, authn modes, config Job, audit, ISM) |
| Dashboards Keycloak SSO end-to-end (admin vs read-only user) | pending (needs Keycloak) |
| Keycloak JWT authc live (`openid_keycloak_auth_domain`) | pending (mechanism verified via the K8s JWT domain) |
| NetworkPolicy enforcement on kindnet | pending |
| kind memory headroom (~6 GiB) | watch; fallback = Dashboards/Data Prepper replicas 0 on kind |
| `KeycloakOIDCClient` cannot assign service-account roles | phase 2: assign `opensearch-rag-reader` to the kagent SA client via realm import/kcadm |
| agentgateway API-key vs gateway-wide JWT `Strict` policy precedence | phase 2 |
| Data Prepper Kafka OAUTHBEARER support | phase 2 (fallback: Strimzi KafkaUser SCRAM/mTLS) |
| `repository-s3` with EKS Pod Identity credentials | phase 3 (fallback: IRSA, `enable_irsa`) |
| EKS AL2023 default `vm.max_map_count` | phase 3 |
| Bootstrap PVC uses the cluster DEFAULT StorageClass | dev/prod: set `cluster.bootstrap.storageClass` |
| Operator auxiliary CRDs removed in v4 | mitigated: none are used |

## 8. Roadmap

- **Phase 1 (this change)** — cert-manager product; operator; shared cluster; TLS;
  securityconfig (4 authn modes, roles, audit); Dashboards + Keycloak SSO;
  REST config Job (templates, ISM); NetworkPolicies; custom images + CI; kind.
- **Phase 2** — agentgateway LLM egress (OpenAI); config Job AI payloads
  (connector, model, ingest/search pipelines, MCP tools, agentic memory);
  `opensearch-mcp-server-py` Deployment; agentgateway MCP routes; kagent
  `RemoteMCPServer`s + sample RAG agent; Data Prepper (Kafka → `rag-*`).
- **Phase 3** — dev/prod trees (cert-manager + opensearch); Terraform (taints +
  dedicated node group, S3 snapshot bucket + Pod Identity, ECR repos); snapshot
  policy; ServiceMonitor/AMP scrape; HA topology with dedicated cluster managers.
- **Phase 4** — OBO: user-JWT passthrough agentgateway → MCP → OpenSearch,
  DLS on `acl_groups`, demo with two users.

## 9. Layout

```
infrastructure/
  registry.yaml                                  # opensearch-operator 3.0.14, opensearch-cluster 3.3.5
  charts/opensearch-operator/                     # vendored
  charts/opensearch-cluster/                      # vendored
  images/opensearch/{Dockerfile,images.yaml}      # BUILT node image + dashboards/busybox/python mirrors
  images/opensearch-operator/images.yaml
  images/opensearch-mcp-server/{Dockerfile,images.yaml}   # BUILT (phase 2 consumer)
  products/opensearch/config-job/                 # env-agnostic kustomize base: Job + opensearch_config.py
  environments/kind/applicationsets/kind-opensearch.yaml
  environments/kind/opensearch/
    operator-values.yaml
    cluster-values.yaml
    manifests/
      prereq/{namespaces,argocd-rbac,storage}.yaml
      keycloak-client.yaml  external-secrets.yaml  certificates.yaml  networking.yaml
      security/{securityconfig,k8s-issuer-discovery}.yaml
      config/{kustomization.yaml,files/*.json}
scripts/bootstrap/deploy-opensearch.sh            # kind vault seeder (+ /etc/hosts)
scripts/staging/build-images.sh                   # builds images.yaml entries with `build:`
.github/workflows/build-images.yml
```

## 10. Deploy (kind)

```bash
# 1. Push the branch so CI builds/mirrors the images into GHCR
#    (build-images.yml: opensearch, opensearch-mcp-server; mirror-images.yml: the rest).
# 2. Recreate kind (new extraMounts + vm.max_map_count; needs sudo once):
kind/scripts/deploy-kind-argocd.sh
# 3. Bootstrap / hand over to Argo CD (also seeds opensearch-local-vault + /etc/hosts):
scripts/bootstrap/deploy-argo-cd.sh kind
# Branch testing: ARGOCD_TARGET_REVISION=<branch> scripts/argocd/deploy-applicationsets.sh kind
# 4. Existing Keycloak realm? deploy-argo-cd.sh already ran the realm sync (--if-ready);
#    to (re)apply the opensearch roles/groups/scope mappings explicitly:
scripts/bootstrap/sync-keycloak-realm.sh kind        # dev|prod for EKS; honours $KUBECONFIG
# 5. Browse https://opensearch.local (argocd-admin is in opensearch-admins on kind).
```
