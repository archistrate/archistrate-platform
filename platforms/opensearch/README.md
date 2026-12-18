# OpenSearch platform

OpenSearch is the platform's **search engine, vector database and agentic-RAG
backend**. It is delivered by the official **OpenSearch Kubernetes Operator**
(control plane) plus its companion **`opensearch-cluster` Helm chart** (one
`OpenSearchCluster` per instance), wired into **Argo CD** as the `<env>-opensearch`
ApplicationSet (`kind`, and since phase 3 the EKS environments `dev` / `prod`). Its primary consumer is **kagent**: agents reach OpenSearch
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
> - **Phase 2 (AI)**: OpenAI models via the **agentgateway LLM egress** (OpenSearch
>   holds only a gateway API key), server-side embedding + hybrid/RAG search
>   pipelines, **both MCP servers** behind agentgateway with **caller-token
>   passthrough** (tools run as the caller), **per-agent identity** for kagent
>   agents (Substrate Actor JWTs on `/mcp/actors/*`), agentic memory, and
>   **Data Prepper** (Kafka → `rag-*`).
> - **Phase 3 (EKS)**: `dev`/`prod` trees for cert-manager + opensearch (+ the
>   phase-2 kafka/kagent/agentgateway pieces) using the standard dev/prod
>   transforms (ECR, gp3, AWS Secrets Manager, real hostnames); 3 **dedicated
>   cluster managers** + 3 data nodes on a **tainted node group**, multi-AZ with
>   zone awareness; **S3 snapshots** via EKS Pod Identity + an SM policy.

---

## 1. Capabilities matrix

Legend: ✅ implemented · 🧪 implemented, verified on a throwaway kind cluster,
not yet on the full platform kind cluster · 📦 delivered for EKS (GitOps tree +
Terraform, validated offline: `validate-helm.sh`, CRD schemas, kustomize,
`terraform validate`), not yet run on a real EKS cluster · 🟡 partial ·
⏸ deferred (see §2) · ⏳ planned for a later phase · — not applicable

| Capability | kind | dev | prod | Phase | Notes |
|---|---|---|---|---|---|
| Operator (`opensearch-operator` 3.0.14 / app 3.0.0), cluster-wide watch | 🧪 | 📦 | 📦 | 1 | `opensearch.org/v1` only (`legacyAPI.enabled: false`) |
| Operator validating webhook (cert-manager-issued serving cert) | 🧪 | 📦 | 📦 | 1 | |
| Shared `OpenSearchCluster opensearch` (OpenSearch 3.9.0) | 🧪 | 📦 | 📦 | 1 | kind: 3 nodes × all roles; dev/prod: 3 dedicated cluster managers + 3 data/ingest/ml nodes, one of each per AZ |
| Platform-built image (+ `repository-s3`, `prometheus-exporter`) | ✅ | 📦 | 📦 | 1 | built locally; CI `build-images.yml` pushes to GHCR; dev/prod: push the same build to ECR `archistrate-<env>/opensearch` |
| TLS HTTP + transport from cert-manager, hot reload | 🧪 | 📦 | 📦 | 1 | `CN=opensearch-node`, PKCS#8 |
| Persistent storage (local PVs, claimRef-pinned, one per worker) | ✅ | 📦 gp3 | 📦 gp3 | 1 / 3 | kind: PVC names `data-opensearch-nodes-N` verified from operator source; dev/prod: dynamic gp3 `opensearch-gp3-retain` (bootstrap pod: `opensearch-gp3-ephemeral`) |
| PDB (minAvailable 2), hard anti-affinity, PriorityClass `opensearch-data` | ✅ | 📦 | 📦 | 1 | dev/prod: per pool (managers, nodes) + zone topology spread |
| OpenSearch Dashboards 3.9.0 behind kgateway (`opensearch.kind.archistrate.dev`) | ✅ | 📦 | 📦 | 1 | dev/prod: `opensearch.<env domain>`, 2 replicas; needs the full kind cluster (Keycloak) to verify live |
| Dashboards **Keycloak SSO** (native OIDC, product-owned client) | ✅ | 📦 | 📦 | 1 | roles via `microprofile-jwt` `groups` claim |
| REST authn: break-glass basic (`admin`) | 🧪 | 📦 | 📦 | 1 | |
| REST authn: **mTLS client certificate** (`clientcert`) | 🧪 | 📦 | 📦 | 1 | `CN=opensearch-config` → `all_access` verified |
| REST authn: **Keycloak JWT** (client-credentials M2M) | 🧪 | 📦 | 📦 | 1 | verified on the kind cluster with a client-credentials service account |
| REST authn: **Substrate Actor JWT** (`openid_substrate_actor_auth_domain`, kagent agents) | 📦 | 📦 | 📦 | 2 | CRs schema-validated; live test pending (§7) |
| REST authn: **Kubernetes ServiceAccount JWT** (audience `opensearch`) | 🧪 | 📦 | 📦 | 1 | wrong audience → 401 verified; dev/prod: EKS OIDC issuer (placeholder id until `terraform output cluster_oidc_issuer_url`) |
| Identity-driven RBAC (realm roles → backend roles → OpenSearch roles) | ✅ | ✅ realm | ✅ realm | 1 | `platform_rag_read` / `platform_rag_write` |
| Security **audit logging** (`security-auditlog-*`) | 🧪 | 📦 | 📦 | 1 | |
| **ISM** retention (`platform-audit-retention`, kind 3d) | 🧪 | 📦 14d | 📦 90d | 1 | attaches to existing indices too |
| Index/component templates (`rag-*`: k-NN, 1536-dim embedding, `acl_groups`) | 🧪 | 📦 | 📦 | 1 | |
| Idempotent REST config Job (`opensearch-config`) | 🧪 | 📦 | 📦 | 1 | verified twice against a real 3.9.0 node: unchanged on re-run |
| **NetworkPolicies** (default-deny + allow-lists) | ✅ | 📦 | 📦 | 1 | |
| Argo CD health checks (`OpenSearchCluster`, trust-manager `Bundle`) | ✅ | ✅ | ✅ | 1 | verified with `argocd admin settings resource-overrides health` v3.5.2 |
| Argo CD diff normalisation for `OpenSearchCluster` (operator-written empty refs) | ✅ | ✅ | ✅ | 1 | `resource.customizations.ignoreDifferences` in bootstrap values; verified on the full kind cluster |
| Vector DB / k-NN / neural + hybrid search | ✅ | 📦 | 📦 | 1 / 2 | `rag-*` default ingest pipeline embeds `content`; default search pipeline normalises `hybrid` queries |
| ML Commons **OpenAI connectors via agentgateway LLM egress** | 🧪 | 📦 | 📦 | 2 | `platform-embedding` (text-embedding-3-small), `platform-chat`, `platform-memory-llm` (gpt-5.4-mini); connectors pinned to the gateway URL |
| agentgateway **LLM egress route** `/llm/openai` (API-key authn, OpenAI key injected) | 🧪 | 📦 | 📦 | 2 | agentgateway tier; route-level policy overrides the Gateway's Strict JWT (§3) |
| Ingest pipeline (embed), search pipelines (hybrid, RAG) | ✅ | 📦 | 📦 | 2 | `platform-rag-ingest`, `platform-rag-hybrid`, `platform-rag-qa` (`retrieval_augmented_generation`); chunking is upstream (§2) |
| Config Job AI kinds (model group, connectors, models, MCP tools, memory container, `${ref:}`/`${secret:}`) | 🧪 | 📦 | 📦 | 2 | applied on the kind cluster (3.9.0); a re-run reports every object `unchanged`; fake-server tests (`config-job/tests`) also cover secret rotation and ML Commons' safe-text rule |
| **Built-in MCP server** (`/_plugins/_ml/mcp`) + tool registration | 🧪 | 📦 | 📦 | 2 | tools `RagSemanticSearch` (VectorDBTool), `RagQuerySearch` (SearchIndexTool). VectorDBTool parameters are strings: `source_field` is a JSON-encoded string; an array made ML Commons skip the tool (`ClassCastException`) |
| Standalone **opensearch-mcp-server-py** 0.12.0 Deployment | ✅ | 📦 | 📦 | 2 | no own credentials: forwards the caller's Bearer (`OPENSEARCH_HEADER_AUTH`), URL pinned |
| agentgateway MCP routes `/mcp/opensearch`, `/mcp/opensearch-ml` (+ role authz, token passthrough) | ✅ | 📦 | 📦 | 2 | product-owned, attach to the shared East/West Gateway |
| kagent identity: `kagent` client service account → `opensearch-rag-reader` | 🧪 | 📦 | 📦 | 2 | `sync-keycloak-realm.sh <env>` grants the role; token (`iss=https://iam.kind.archistrate.dev/...`) → OpenSearch `platform_rag_read`: search 200, write 403, in-cluster MCP `tools/list` OK |
| kagent per-agent identity (`RemoteMCPServer.spec.actorJwt` → agentgateway `/mcp/actors/*`) | 📦 | 📦 | 📦 | 2 | replaces the retired shared-identity egress proxy |
| kagent `RemoteMCPServer`s + sample `opensearch-rag-agent` | ✅ | 📦 | 📦 | 2 | delivered into `kagent` by the opensearch tier |
| **Agentic memory** (container `platform-agents`, role `platform_agent_memory`) | ✅ | 📦 | 📦 | 2 | semantic + preference + summary strategies; MCP memory tools on the py server |
| **Data Prepper** 2.16.0 (Kafka `rag-documents` → `rag-platform`) | ✅ | 📦 | 📦 | 2 | Kafka: OAuth-over-PLAIN (`data-prepper` client); sink: mTLS `CN=data-prepper` |
| **S3 snapshots** + snapshot policy (Pod Identity) | ✅ repo | 📦 | 📦 | 3 | kind: repository `platform-s3` on the shared [RustFS](../rustfs/README.md) (bucket `opensearch-snapshots`, web identity for `opensearch/opensearch`: projected token + repository-s3 IRSA keystore settings + `-Daws.stsEndpointOverride`, JVM truststore with the platform CA built by an init container); no SM policy on kind. dev/prod: Terraform bucket `archistrate-<env>-opensearch-snapshots` + Pod Identity role for `opensearch/opensearch`; repository `platform-s3` (operator); SM policy `platform-daily-snapshots` (dev daily/14d, prod 6-hourly/30d). Credential chain to confirm on the first EKS run (§7) |
| Prometheus metrics (`/_prometheus/metrics`) + ServiceMonitor | 🟡 | ⏸ | ⏸ | 1 / 3 | endpoint baked in; the in-cluster Prometheus (monitoring tier) exists in every env, the client-cert ServiceMonitor is still to do (§2) |
| Dedicated tainted node group, zone awareness, HA topology | — | 📦 | 📦 | 3 | Terraform node group `opensearch` (label `workload=opensearch`, taint `dedicated=opensearch:NoSchedule`, AL2023); `node.attr.zone` awareness via `general.nodeAttributes` |
| **End-user identity** (user token passthrough today; OAuth OBO via token exchange later) + DLS/FLS | ⏳ | ⏳ | ⏳ | 4 | `acl_groups` field already in the schema. Mechanism available in kagent 1.0.0: `RemoteMCPServer.tokenPassthrough` to `/mcp/opensearch` ([Pattern A](../../infrastructure/IDENTITIES.md#76-per-user-access-to-agents-and-tools-in-practice)) |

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
| **Dashboards in-cluster TLS** | TLS terminates at kgateway; the hop is restricted by NetworkPolicy. | `dashboards.tls.enable: true` with a cert-manager secret + a kgateway `BackendTLSPolicy`. |
| **Operator → OpenSearch via mTLS** | Operator uses the break-glass `admin` basic credentials (upstream default). | Set `security.config.operatorClientCert` to a cert-manager client cert mapped to `all_access`. |
| **In-pipeline chunking** | Kafka messages are already chunks (producer-side chunking): the schema is one document per chunk, and `text_chunking` + `text_embedding` would produce nested vectors. | Data Prepper `split_event`/a custom processor, or a nested `knn_vector` schema with the `text_chunking` processor. |
| **Per-agent authorization** | Each kagent agent authenticates as its own substrate actor, but OpenSearch/agentgateway authorize per **atespace** (`actor/kagent/*`). | Namespace-per-trust-level, or ext-authz via kagent `ResolveAgentIdentity` ([platforms/substrate/TODO.md](../substrate/TODO.md)); end-user tokens via `tokenPassthrough` (user token passthrough, phase 4, [Pattern A](../../infrastructure/IDENTITIES.md#76-per-user-access-to-agents-and-tools-in-practice)). Note that any `kagent-user` can invoke any agent (kagent's `NoopAuthorizer`), so an actor's access is effectively every kagent user's; restricting who starts which agent is [Pattern B](../../infrastructure/IDENTITIES.md#76-per-user-access-to-agents-and-tools-in-practice). |
| **kagent LLM traffic via agentgateway** | kagent's ModelConfig still calls OpenAI directly with its key. | Point the ModelConfig `baseUrl` at `/llm/openai` and give kagent an API key (or route its JWT through a `jwtAuthentication`-protected LLM route). |
| **Updating an existing memory container** | Its models/indices are fixed at creation; the config Job only creates it and warns on drift. | Delete + recreate deliberately (memories are lost) or use the update API once needed. |
| **Metrics** | `/_prometheus/metrics` sits on the secured REST port (TLS + authn), so a plain scrape fails. The in-cluster Prometheus now exists ([platforms/monitoring](../monitoring/README.md)). | Ship a ServiceMonitor (`scheme: https`, CA `platform-ca-bundle`) with a cert-manager client cert `CN=opensearch-metrics` mapped to a `platform_metrics` role (`cluster:monitor/*`, `indices:monitor/*`) in `securityconfig.yaml`, and admit the Prometheus namespace on :9200 in `networking.yaml`. |
| **Snapshot restore runbook automation** | Restores are rare and destructive; done by hand (§6). | A `restore` Job/Argo Workflow template parameterised by snapshot name. |
| Phase **4** | Delivered as a separate PR (phased plan). | See §8 "Roadmap". |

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
| Workload auth | Keycloak JWT + K8s SA JWT + mTLS (+ end-user tokens in phase 4: passthrough, then token exchange) | No shared passwords for workloads. K8s SA JWT is the Dremio pattern (zero secrets). mTLS covers clients that can't send a Bearer token (Data Prepper, config Job). |
| Plugins | **Baked into a platform image** | No runtime downloads/egress; the operator's `monitoring.enable` re-installs the exporter at every start and fails on a baked plugin, so it stays off. |
| Models | Remote **OpenAI via agentgateway** | Reuses the kagent OpenAI key; centrally governed egress; no ML node pool. |
| MCP | **Both** built-in ML Commons MCP and `opensearch-mcp-server-py` | Built-in = zero extra image, tools run in-cluster; py server = richer tool set, multi-cluster, header (Bearer) passthrough for end-user tokens. |
| kind sizing | 3 nodes × 512m heap / 1.5Gi limit | Real quorum + replica placement while fitting a 15 GiB host (~6 GiB total incl. Dashboards). |
| dev/prod placement | Dedicated tainted memory-optimised node group | Isolates JVM/page-cache-heavy pods; predictable capacity. |
| PostgreSQL | **No integration required** | OpenSearch needs no DB; kagent long-term memory stays on **pgvector**. |
| LLM egress auth (phase 2) | **Gateway API key** on `/llm/openai`; OpenAI key injected by agentgateway | ML connectors can only send static headers. agentgateway merges policies per field (Gateway < Listener < Route < Route rule): the route sets `jwtAuthentication` `Optional` (replacing the Gateway's Strict for this route only) and adds `apiKeyAuthentication` Strict. OpenSearch never holds the OpenAI key; connectors may only call the gateway URL. |
| MCP auth (phase 2) | Caller's **Keycloak JWT end-to-end** (agentgateway Strict + route role check → `passthrough` → MCP server → OpenSearch) | No standing MCP-server credentials; OpenSearch RBAC/audit see the real caller; the same chain carries end-user tokens (user token passthrough; token exchange for true OBO) in phase 4. mTLS for the py server was rejected: the `clientcert` domain (order 1) would win over the forwarded JWT. |
| kagent identity | **Substrate Actor JWT per agent** (`RemoteMCPServer.spec.actorJwt`, aud `opensearch`) on a dedicated route `/mcp/actors/*` | kagent 1.0 + substrate mint, inject and refresh a per-actor token at the egress gateway, so no shared service account or secret is needed. (Replaces the phase-2 `kagent` client service account + identity proxy.) Trade-off: no controller-side tool discovery, because the runtime discovers tools itself. |
| Service-account roles (phase 2) | Annotation on the product-owned client, applied by `sync-keycloak-realm.sh` | Keycloak 26.7's client API v2 (the operator's) exposes `serviceAccountRoles` read-only; the realm import can't reference operator-created clients. |
| Data Prepper auth (phase 2) | Kafka **OAuth-over-PLAIN** (Keycloak client `data-prepper`); OpenSearch **mTLS** `CN=data-prepper` | Its Kafka source supports only SASL/PLAIN or MSK IAM (no OAUTHBEARER/mTLS); Strimzi's OAuth-over-PLAIN keeps Keycloak as the Kafka identity. The sink supports client certs since 2.16.0. Raw manifests (one Deployment + ConfigMap), no chart. |
| Remote models | Three models / connectors (embedding, chat `messages`, memory `system_prompt`/`user_prompt`) | The RAG processor and agentic memory need different request interfaces. |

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
| `opensearch` | opensearch tier | `OpenSearchCluster opensearch` (StatefulSet `opensearch-nodes`, dev/prod also `opensearch-managers`; bootstrap pod), Dashboards, `opensearch-securityconfig`, Certificates, ExternalSecrets, `opensearch-config` Job, NetworkPolicies, HTTPRoutes; phase 2: `opensearch-mcp-server`, `data-prepper`, agentgateway `HTTPRoute`/`AgentgatewayBackend`s/`AgentgatewayPolicy` for MCP |
| `keycloak` | opensearch tier (product-owned CRs) | `KeycloakOIDCClient opensearch-dashboards`, `data-prepper` + ESO-sourced secrets |
| `kagent` | opensearch tier (product-owned CRs) | `RemoteMCPServer opensearch`, `opensearch-ml`, `Agent opensearch-rag-agent` |
| `agentgateway`, `kagent`, `kafka` | their own tiers (phase-2 dependencies) | LLM egress route + keys; kagent Harness/RemoteMCPServer CRDs (actor identity from the `substrate` tier: issuer + `substrate-ca-bundle`); `internal` listener, `rag-documents`, KafkaUser `data-prepper`, CA reader RBAC |
| `cert-manager` | **cert-manager product** | ClusterIssuer `platform-internal-ca`, Bundle `platform-ca-bundle` (see [cert-manager README](../cert-manager/README.md)) |

### Operator product decision (ADDING-A-PRODUCT)

| Question | Answer |
|---|---|
| CRDs / cluster RBAC? | Yes: 10 `opensearch.org` CRDs, ClusterRoles (cluster-wide watch), `ValidatingWebhookConfiguration`. All already allowed by the bootstrap ClusterRole. |
| Does the chart create the workload? | No. The `opensearch-cluster` chart (wave 1) creates the `OpenSearchCluster`. |
| Wave 0 | operator, Keycloak client, ExternalSecrets, Certificates, securityconfig |
| Wave 1 | `OpenSearchCluster` (+ Dashboards) |
| Wave 2 / 3 | REST config Job / networking |
| Images now vs later | phase 1: operator, opensearch (built), dashboards, busybox, python; phase 2: opensearch-mcp-server (built), data-prepper (mirrored, `images/data-prepper`); phase 3: the same set as ECR repos `archistrate-<env>/<image>` (Terraform `ecr_repositories`) |

### ApplicationSet waves (`<env>-opensearch`)

| Wave | Element | Gate (health) |
|---|---|---|
| -2 | `prereq` — namespaces, Argo CD RBAC, PriorityClass; kind: StorageClass + 3 local PVs; dev/prod: gp3 StorageClasses | — |
| 0 | `operator`, `keycloak-client`, `secrets`, `certificates`, `security` | Certificates Ready, ExternalSecrets synced, KeycloakOIDCClient reconciled |
| 1 | `cluster` (OpenSearchCluster + Dashboards) | Lua: phase `RUNNING` + health green/yellow |
| 2 | `config` (Sync-hook Job), `mcp-server` | Job success; Deployment available |
| 3 | `networking`, `agentgateway-mcp`, `data-prepper` | Routes accepted; Deployment available |
| 4 | `kagent` (RemoteMCPServers + sample agent, into `kagent`) | — |

Cross-tier prerequisites: **cert-manager** (`<env>-cert-manager.yaml`),
**keycloak**, **shared-infra** (ESO). Phase-2 elements also need **agentgateway**,
**kagent** and **kafka** (only those elements degrade without them). Host
prerequisite: `vm.max_map_count ≥ 262144` (kind: set on the host by
`deploy-kind-argocd.sh`; EKS: the AL2023 AMI default is 524288).

### dev / prod (EKS) topology (phase 3)

```
 general node group (m6i)                 opensearch node group (r6i, 3 AZs)
 ─────────────────────────                label workload=opensearch
 operator, Dashboards ×2,                 taint dedicated=opensearch:NoSchedule
 MCP server ×2, Data Prepper ×2,          ┌── AZ a ──┐ ┌── AZ b ──┐ ┌── AZ c ──┐
 config Job                               │ manager-0│ │ manager-1│ │ manager-2│
                                          │ nodes-0  │ │ nodes-1  │ │ nodes-2  │
                                          └──────────┘ └──────────┘ └──────────┘
                                           gp3 PVCs (Retain), node.attr.zone
            S3 archistrate-<env>-opensearch-snapshots  <── repository-s3 (Pod Identity, SA opensearch/opensearch)
```

| Concern | kind | dev | prod |
|---|---|---|---|
| Node pools | `nodes` ×3 (all roles) | `managers` ×3 (cluster_manager, 512m heap, 10Gi) + `nodes` ×3 (data/ingest/ml, 2g heap / 4Gi, 50Gi) | `managers` ×3 (1g / 2Gi, 20Gi) + `nodes` ×3 (8g / 16Gi, 200Gi) |
| Placement | one per kind worker | Terraform node group `opensearch` (3× r6i.large); hard per-host anti-affinity + zone `topologySpreadConstraints` (`DoNotSchedule`) per pool | same, 3–6× r6i.xlarge |
| Shard placement | — | `cluster.routing.allocation.awareness.attributes: zone` (operator init container copies `topology.kubernetes.io/zone` into `node.attr.zone`) | same |
| Storage | local PVs (`opensearch-local-path`) | gp3 `opensearch-gp3-retain` (bootstrap: `opensearch-gp3-ephemeral`, Delete) | same |
| Secrets | `opensearch-local-vault` (seeded by `deploy-opensearch.sh`) | AWS SM `archistrate-dev/opensearch` via ClusterSecretStore `aws-secrets-manager` | `archistrate-prod/opensearch` |
| Snapshots | — | repository `platform-s3` (operator) + SM policy daily, 14d | every 6h, 30d |
| Audit retention (ISM) | 3d | 14d | 90d |
| Hostnames | `opensearch.kind.archistrate.dev`, `iam.kind.archistrate.dev` | `opensearch.dev.example.com`, `iam.dev.example.com` | `opensearch.example.com`, `iam.example.com` |
| ServiceAccount JWT issuer | `https://kubernetes.default.svc.cluster.local` (+ anonymous JWKS discovery binding) | EKS OIDC issuer (public; placeholder id) | same |
| Data Prepper / MCP server / Dashboards replicas | 1 / 1 / 1 | 2 / 2 / 2 (zone spread) | same |

### Security model

```
                 ┌────────────── authc chain (config.yml) ───────────────┐
 Human ─SSO────▶ │ 2 openid_keycloak  iss=https://iam.kind.archistrate.dev/realms/platform│ roles_key: groups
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
| `opensearch-agent-memory` | `platform_agent_memory` (memories in container `platform-agents`) |

| Subject | Role |
|---|---|
| `admin` (internal, backend role `admin`) | `all_access` (break-glass; operator API user) |
| `kibanaserver` (internal) | `kibana_server` |
| `CN=opensearch-config` (mTLS) | `all_access` (platform REST config) |
| `CN=opensearch-admin` (mTLS, `adminDn`) | super-admin for `securityadmin` only |
| `CN=data-prepper` (mTLS) | `platform_rag_write` (ingestion) + `platform_ingest_sink` (sink startup checks) |
| `actor/kagent/*` (Substrate Actor JWT, `openid_substrate_actor_auth_domain`) | `platform_rag_read` (kagent agents via MCP, each as its own actor) |
| `CN=jaeger-collector` (mTLS) | `platform_jaeger_write` (jaeger tier: install the `jaeger-span`/`jaeger-service` templates, bulk-write `jaeger-*`) |
| `CN=jaeger-query` (mTLS) | `platform_jaeger_read` (jaeger tier: search `jaeger-*` only) |

`platform_rag_read` also allows the in-cluster MCP server
(`cluster:admin/opensearch/ml/mcp/server`), `ml/predict` (neural queries, RAG)
and index discovery on `rag-*`. `platform_rag_write` adds
`ml/models/get`, because the `rag-*` default ingest pipeline (`text_embedding`)
runs as the writer. `platform_ingest_sink` holds only what Data Prepper's sink
checks at startup (`cluster:monitor/state`, `indices:admin/aliases/get` on
`*`, `indices:admin/data_stream/get` on `rag-*`). Without it the sink retries
`Forbidden` forever, never opens its API port, and the liveness probe (and
the retry loop's memory growth: OOMKilled) restarts it.

**Model access.** The `platform-remote-models` group is `access_mode:
public`. ML Commons model access control is on, and a group registered
without a mode by `CN=opensearch-config` (no backend roles) is **private**, so
every non-admin (Data Prepper, readers' neural queries, kagent actors) got
`User doesn't have privilege to perform this operation on this model`. Who may
use the models is still decided by role permissions: only the platform roles
grant `ml/predict`.

Certificates (all from `ClusterIssuer platform-internal-ca`, 90d, renew at 30d):
`opensearch-node-tls` (HTTP + transport, `nodesDn: CN=opensearch-node`),
`opensearch-admin-tls` (`adminDn: CN=opensearch-admin`), `opensearch-config-client-tls`,
`data-prepper-client-tls`; the jaeger tier issues its own
`jaeger-{collector,query}-opensearch-client-tls` in `jaeger`.

**Jaeger traces (jaeger tier).** Daily `jaeger-span-YYYY-MM-DD` /
`jaeger-service-YYYY-MM-DD` indices (templates installed by the collector),
deleted by ISM policy `platform-jaeger-retention` (config Job payload `41`:
kind 3d, dev 7d, prod 14d) and excluded from the dev/prod daily snapshots
(`-jaeger-*`) — traces are short-lived telemetry, not data to restore. The
`opensearch-nodes` NetworkPolicy admits `jaeger` on :9200. Note that
`opensearch-user` (`readall`) can read these indices in Dashboards. See
[platforms/jaeger](../jaeger/README.md).

### AI data flow (phase 2)

```
 producer --Kafka rag-documents (chunks)--> Data Prepper --mTLS--> rag-platform
                                                                    | default_pipeline platform-rag-ingest
                                                                    v text_embedding (platform-embedding)
 OpenSearch ML connectors --x-api-key--> agentgateway /llm/openai --OpenAI key--> api.openai.com

 kagent agent (actor) -> substrate egress gateway (+ Actor JWT, aud opensearch)
   -> agentgateway /mcp/actors/opensearch-ml | /mcp/actors/opensearch (Strict substrate JWT + atespace CEL, passthrough)
   -> /_plugins/_ml/mcp | opensearch-mcp-server -> OpenSearch (caller = actor/kagent/<actor>)
```

## 5. Consumer onboarding guide

### A) Use the platform-shared cluster (default)

1. **Pick an identity**:
   - Agent / service with a Keycloak client → request a client-credentials token
     (scope `microprofile-jwt`); grant its **service account** the realm role
     `opensearch-rag-reader` (or `-writer`, `opensearch-agent-memory`) with the
     annotation `platform.archistrate.dev/service-account-realm-roles` on your
     `KeycloakOIDCClient` (loginFlows incl. `SERVICE_ACCOUNT`), then run
     `scripts/bootstrap/sync-keycloak-realm.sh <env>`.
   - In-cluster pod with no Keycloak client → mount a **projected ServiceAccount
     token** with `audience: opensearch` and send it as `Authorization: Bearer`;
     add `system:serviceaccount:<ns>:<sa>` under the right role in
     `roles_mapping.yml` (opensearch tier PR).
   - Batch/ingestion tool that can't send a Bearer token → a cert-manager
     `Certificate` (client auth) from `platform-internal-ca`; map its CN.
2. **Trust the CA**: label your namespace `platform.archistrate.dev/trust-bundle: "true"`
   and mount ConfigMap `platform-ca-bundle` (`ca.crt`).
3. **Endpoint**: `https://opensearch.opensearch.svc.cluster.local:9200` (allow your
   namespace in the `opensearch-nodes` NetworkPolicy, or go through agentgateway).
4. **Indices**: write to `rag-<yourapp>` to inherit the `platform-rag` template
   (k-NN + chunk schema). Need a new role/template? Add it to `securityconfig.yaml`
   / the config Job payloads in an opensearch-tier PR (identity-driven, reviewed).

### C) Use it from agents (MCP) or feed it (Kafka)

- **kagent agents**: reference `RemoteMCPServer` `opensearch-ml` (curated RAG
  tools) and/or `opensearch` (general tools) in the `kagent` namespace; each
  agent calls `/mcp/actors/*` with its own Substrate Actor JWT
  (`actorJwt`). Other MCP clients call `http://agentgateway.agentgateway.svc.cluster.local:8080/mcp/opensearch[-ml]`
  with their own Keycloak JWT carrying a RAG role in `groups`.
- **Ingestion**: produce one JSON message per **chunk** to Kafka topic
  `rag-documents` (`document_id`, `chunk_index`, `title`, `content`, `uri`,
  `source`, `content_type`, `tags`, `acl_groups`, `metadata`); Data Prepper
  indexes it into `rag-platform` (id `<document_id>-<chunk_index>`) and the
  ingest pipeline adds the embedding. Your producer needs its own KafkaUser
  with `Write` on `rag-documents` (kafka-tier PR).
- **RAG answer in one call**: `POST rag-*/_search?search_pipeline=platform-rag-qa`
  with a `hybrid`/`neural` query and `ext.generative_qa_parameters`
  (`llm_model`, `llm_question`, `context_size`).

### B) Own a dedicated cluster (isolation / scale / different lifecycle)

Deploy the vendored `infrastructure/charts/opensearch-cluster` chart in **your**
namespace from **your** ApplicationSet (copy `cluster-values.yaml`,
`certificates.yaml`, `security/`, `external-secrets.yaml`, `config/`), with your
own Certificates (DNS names for your namespace) and securityconfig. The shared
operator (cluster-wide watch) reconciles it. Add your namespace to the AppProject
+ your prereq RBAC. This is exactly what Dremio does with its embedded operator.

## 6. Runbooks

**Load and delete knowledge-base documents (`rag-platform`)**
```bash
export KUBECONFIG=~/.kube/config-remote GATEWAY_IP=<kind host IP>   # GATEWAY_IP defaults to 127.0.0.1
# Chunk Markdown/text files and publish them to Kafka rag-documents (as kafka-app);
# Data Prepper indexes them and the ingest pipeline embeds them. -v waits until searchable.
scripts/opensearch/rag-load.sh -v -s platform-docs \
  -u https://github.com/archistrate/archistrate-platform/blob/main/infrastructure infrastructure/IDENTITIES.md
scripts/opensearch/rag-load.sh -n docs/          # dry run: print the JSON chunks only
# Delete by source, document or everything (index, mapping and pipeline are kept)
scripts/opensearch/rag-delete.sh -n --source platform-docs   # count only
scripts/opensearch/rag-delete.sh --document-id identities     # asks to confirm; -y skips
```
Every setting is a flag or an env var (chunk size/overlap, tags, topic, client,
gateway, image, index, …): see each script's header. Loading a file again
overwrites its chunks (`chunk_id = <document_id>-<chunk_index>`); delete the
document first if it shrank. Deleting does not re-ingest from Kafka (the
consumer offsets are committed).

**Break-glass login**
```bash
kubectl -n opensearch get secret opensearch-local-vault -o jsonpath='{.data.admin-password}' | base64 -d; echo   # kind
aws secretsmanager get-secret-value --secret-id archistrate-<env>/opensearch --query SecretString --output text | jq -r '."admin-password"'   # dev/prod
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
`opensearch-local-vault`; dev/prod: AWS SM `archistrate-<env>/opensearch`); ESO updates the
credentials Secret and the operator re-hashes + re-applies. Dashboards OIDC secret:
same vault key feeds both the Keycloak client and Dashboards (restart Dashboards).

**Certificates** — leaf certs renew automatically and hot-reload. Force:
`cmctl renew -n opensearch opensearch-node`. CA rotation: see the cert-manager README.

**Scaling / disk** — change `nodePools[].replicas` (the operator drains + uses voting
exclusions); `diskSize` expansion needs an expandable StorageClass (gp3 in dev/prod;
kind local PVs are fixed).

**Upgrades** — see [UPGRADING.md](../../infrastructure/UPGRADING.md) "Special case —
OpenSearch".

**AI objects (phase 2)** — logs: `kubectl -n opensearch logs job/opensearch-config`
(prints `create/update/unchanged` per connector/model/tool). Inspect with the
break-glass session above: `GET _plugins/_ml/models/_search` (`model_state` must
be `DEPLOYED`), `GET _plugins/_ml/mcp/tools/_list`,
`GET _plugins/_ml/memory_containers/platform-agents`. Smoke test the embedding
path end to end (OpenSearch → agentgateway → OpenAI):
```bash
kubectl -n opensearch get cm platform-ca-bundle -o jsonpath='{.data.ca\.crt}' > ca.crt   # + the port-forward above
MID=$(curl -s --cacert ca.crt -u admin:<pw> -XPOST https://localhost:9200/_plugins/_ml/models/_search \
  -H 'content-type: application/json' -d '{"query":{"match_phrase":{"name":"platform-embedding"}}}' | jq -r '.hits.hits[0]._id')
curl -s --cacert ca.crt -u admin:<pw> -XPOST https://localhost:9200/_plugins/_ml/_predict/text_embedding/$MID \
  -H 'content-type: application/json' -d '{"text_docs":["hello"]}' | jq '.inference_results[0].output[0].shape'   # [1536]
```
A `401` from agentgateway = the gateway API key differs (re-sync ESO /
re-run the config Job); `403 ... endpoint` = `trusted_connector_*_regex`.

**Rotate the LLM gateway API key** — change `llm-gateway-api-key` in
`opensearch-local-vault` (dev/prod: AWS SM). ESO refreshes both
`opensearch-config-secrets` and agentgateway's `llm-egress-api-keys`; re-sync the
`kind-opensearch-config` app: the connectors' `platform_credential_hash` changes,
so the Job undeploys → updates → redeploys the three models.

**kagent can't use the MCP tools** — check `kubectl -n kagent get remotemcpserver,agent`
(conditions; `EgressPoliciesApplied`) and agentgateway's logs
(`kubectl -n agentgateway logs deploy/agentgateway`): `401` = the actor JWT was
rejected (issuer/audience, or the JWKS fetch failed — is ConfigMap
`opensearch/substrate-ca-bundle` present?); `403` = the subject is not
`actor/kagent/...`. If agentgateway accepts it but OpenSearch returns 401,
check that OpenSearch can fetch the keys:
`curl http://agentgateway.agentgateway.svc.cluster.local:8080/substrate-idp/openid/v1/jwks`
from a pod in `opensearch` (route `substrate-idp-jwks`).

**Ingest a test chunk** — with the host Kafka client from
`environments/kind/kafka/oauth-smoke-test.sh` (`kafka-app` may write
`rag-documents`):
`echo '{"document_id":"doc-1","chunk_index":0,"title":"Hello","content":"OpenSearch is the platform RAG store.","source":"manual"}' | kafka-console-producer.sh --bootstrap-server kafka-oauth.kind.archistrate.dev:9095 --producer.config client-oauth.properties --topic rag-documents`,
then `GET rag-platform/_doc/doc-1-0` (has `embedding`). Data Prepper logs:
`kubectl -n opensearch logs deploy/data-prepper`.

**kind recreate** — `kind/scripts/deploy-kind-argocd.sh` wipes
`local_mount/opensearch-data/*` (cluster UUID + security index can't survive a fresh
`OpenSearchCluster`) and sets `vm.max_map_count`.

**Snapshots (dev/prod)** — repository `platform-s3` is registered by the operator
(`general.snapshotRepositories`); the schedule is SM policy
`platform-daily-snapshots` (config Job `50-*`). With the break-glass session above:
```bash
GET  _snapshot/platform-s3                                  # repository registered?
POST _snapshot/platform-s3/_verify                          # every node can reach S3 (credentials!)
GET  _plugins/_sm/policies/platform-daily-snapshots/_explain  # last creation/deletion + errors
GET  _snapshot/platform-s3/_all?verbose=false               # list snapshots
PUT  _snapshot/platform-s3/manual-$(date +%Y%m%d%H%M)?wait_for_completion=false   # ad-hoc (pre-upgrade)
```
Restore (destructive — close or delete the target indices first; never restore
`.opendistro_security`, the security config is GitOps):
`POST _snapshot/platform-s3/<snapshot>/_restore {"indices":"rag-*","include_global_state":false}`.
A `_verify` 403/`AccessDenied` means the Pod Identity association or the bucket
policy; a credentials error means the plugin did not pick up Pod Identity (§7).

**Node group / taint changes (dev/prod)** — the `opensearch` node group is
dedicated (`dedicated=opensearch:NoSchedule`); roll it one node at a time
(`update_config.max_unavailable = 1` in Terraform): the PDBs (`minAvailable: 2`
per pool) and `drainDataNodes` keep the cluster green. EBS volumes are AZ-bound,
so a replacement node must come up in the SAME AZ — keep `min_size` ≥ 3 so every
AZ always has a node.

## 7. Open verification items / known gaps (kept current)

| Item | Status |
|---|---|
| Full kind run (recreate cluster after `build-images.yml`/`mirror-images.yml` push the new images to GHCR) | **phase 1 done**: all `kind-opensearch-*` apps Synced/Healthy, cluster RUNNING/green (3 nodes), config Job applied templates/ISM/settings |
| Dashboards Keycloak SSO end-to-end (admin vs read-only user) | pending (needs Keycloak) |
| Keycloak JWT authc live (`openid_keycloak_auth_domain`) | **verified** (kind): client-credentials token (the since-retired `service-account-kagent`), backend role `opensearch-rag-reader` → `platform_rag_read` |
| Actor JWT authc (`openid_substrate_actor_auth_domain`) + `/mcp/actors/*` | pending live test |
| NetworkPolicy enforcement on kindnet | pending |
| kind memory headroom (~6 GiB + phase 2: Data Prepper ≤ 768 MiB, MCP server ≤ 256 MiB) | watch; fallback = Dashboards/Data Prepper replicas 0 on kind |
| `KeycloakOIDCClient` cannot assign service-account roles | **resolved**: the operator enables the service account, but `serviceAccountRoles` is read-only in Keycloak 26.7's client API v2 → `sync-keycloak-realm.sh` grants the roles from the client annotation (verified on the kind cluster). Needs one run after the clients exist, also on fresh clusters |
| agentgateway API-key vs gateway-wide JWT `Strict` policy precedence | **resolved** (upstream docs): field-level merge, more specific wins → the LLM route overrides `jwtAuthentication` (`Optional`) and adds `apiKeyAuthentication`; MCP routes keep Strict JWT |
| Data Prepper Kafka OAUTHBEARER support | **resolved**: not supported (SASL/PLAIN or MSK IAM only) → Strimzi OAuth-over-PLAIN on a new `internal` listener |
| Phase 2 live run on kind | **in progress** — verified: LLM egress (`_predict` on `platform-embedding` → 1536-dim via agentgateway), config Job convergence, Keycloak JWT authc, in-cluster MCP with the kagent token, Kafka OAuth-over-PLAIN. After the first push the vault seeder must be re-run (new keys `llm-gateway-api-key`, `data-prepper-oidc-client-secret`) — `deploy-applicationsets.sh` does it |
| ML Commons input validation | **fixed**: connector/model/model-group names + descriptions must match `[letters digits space .,!?():@-_'/"]` (no `;`, backticks, `—`, `*`) — the first live run failed on it; the fake-server tests now enforce it |
| ML connector/model convergence on a real 3.9 node (`action_type`, string parameters, re-run = `unchanged`) | **verified** (memory container needed its server defaults declared) |
| agentgateway OpenAI backend: `/v1/embeddings` via `routes` + URL rewrite | **verified** |
| agentgateway MCP backends at a route path prefix; `passthrough` re-attaching the validated JWT | pending (wave 3 after the config fix syncs). Note: agentgateway matches routes before authn (unknown path = 404 even without a token) |
| opensearch-mcp-server-py 0.12.0 forwarding `Authorization: Bearer` (`OPENSEARCH_HEADER_AUTH`) | pending (documented upstream) |
| agent tool calls with Actor JWTs (`actorJwt`; no controller-side discovery by design) | pending |
| Strimzi 1.1.0 OAuth-over-PLAIN (`JaasServerOauthOverPlainValidatorCallbackHandler`, `oauth.check.issuer=false`) | **verified**: `kafka-app` produced and `data-prepper` consumed `rag-documents` on `:9096` (probe chunk `probe-doc` left in the topic → expect `rag-platform/_doc/probe-doc-0` once Data Prepper runs) |
| Data Prepper 2.16 sink client cert (PKCS#8 key) + Kafka truststore from Strimzi `ca.p12` | pending |
| Data Prepper opensearch-sink startup permissions | **verified** (kind): `platform_ingest_sink` + `platform_rag_write` (`ml/models/get`) + public model group. A chunk produced to `rag-documents` was indexed into `rag-platform` with a 1536-dim embedding and found by `RagSemanticSearch` as a `opensearch-rag-reader` client |
| `repository-s3` with EKS Pod Identity credentials | **researched, wired, pending on EKS**: OpenSearch's `S3Service` (no keystore keys, no IRSA settings) uses the SDK `ContainerCredentialsProvider` whenever `AWS_CONTAINER_CREDENTIALS_FULL_URI` is set — exactly what the Pod Identity agent injects — so Terraform binds `opensearch/opensearch` via Pod Identity. Open: the plugin's security policy grants no explicit read on the token file (`/var/run/secrets/pods.eks.amazonaws.com/...`); confirm with `POST _snapshot/platform-s3/_verify` on the first EKS run. Fallback: IRSA (the OIDC provider already exists, `enable_irsa`) — role trusting `system:serviceaccount:opensearch:opensearch`, `s3.client.default.role_arn` + `identity_token_file` pointing at a projected token mounted under the OpenSearch config dir |
| EKS AL2023 default `vm.max_map_count` | **resolved**: the EKS AL2023 AMI's `/etc/sysctl.conf` sets `vm.max_map_count=524288` (awslabs/amazon-eks-ami); Terraform pins `ami_type = AL2023_x86_64_STANDARD`, so `setVMMaxMapCount: false` |
| Bootstrap PVC uses the cluster DEFAULT StorageClass | **resolved** (dev/prod): `cluster.bootstrap.storageClass: opensearch-gp3-ephemeral` (Delete; EKS has no default class) |
| EKS OIDC issuer in `securityconfig.yaml` (`openid_kubernetes_auth_domain`) | placeholder id `EXAMPLED539D4633E53DE1B71EXAMPLE` until `terraform output cluster_oidc_issuer_url`; JWKS fetched over public TLS with the JVM default trust store — verify a projected SA token (aud `opensearch`) → 200 on the first EKS run |
| Zone awareness (`general.nodeAttributes` init container; the operator binds its `opensearch-node-attributes` ClusterRole to the cluster SA) | pending (EKS): `GET _cat/nodeattrs?v` must list `zone` for every node |
| SM policy `platform-daily-snapshots` convergence on a real node | pending: the fake-server tests (`config-job/tests`, dev + prod payloads) converge; if a real 3.9 node echoes extra `snapshot_config` defaults the Job would report `update` each run (harmless — then declare them in `50-*`) |
| Phase 3 end-to-end on EKS | pending — validated offline only: `validate-helm.sh kind dev prod`, CRD-schema checks of every new CR, kustomize builds, `terraform validate` (dev + prod) and a mocked `terraform test` of the node-group taints |
| Operator auxiliary CRDs removed in v4 | mitigated: none are used |
| `kind-opensearch-cluster` stuck OutOfSync → RollingSync never reached config/networking | **fixed** (full kind run): the operator writes empty refs (`tls.*.caSecret`, `dashboards.tls.*`, `config.operatorClientCert`) that the CRD defaults to `{name: ""}`, while Argo CD's predicted state has `{}`. `bootstrap/values.yaml` ignores those refs **only while empty**; re-run `scripts/bootstrap/deploy-argo-cd.sh <env>` to install it |

## 8. Roadmap

- **Phase 1 (kind, delivered)** — cert-manager product; operator; shared cluster; TLS;
  securityconfig (4 authn modes, roles, audit); Dashboards + Keycloak SSO;
  REST config Job (templates, ISM); NetworkPolicies; custom images + CI; kind.
- **Phase 2 (kind, delivered)** — agentgateway LLM egress (OpenAI); config Job
  AI payloads (connectors, models, ingest/search pipelines, MCP tools, agentic
  memory); `opensearch-mcp-server-py` Deployment; agentgateway MCP routes; kagent
  egress identity + `RemoteMCPServer`s + sample RAG agent; Data Prepper (Kafka →
  `rag-*`); realm-sync service-account roles.
- **Phase 3 (dev/prod EKS, delivered — not yet run on a real cluster)** —
  dev/prod trees (cert-manager + opensearch, incl. the phase-2 components and the
  kagent/agentgateway/kafka pieces) with the ADDING-A-PRODUCT dev/prod transforms;
  Terraform (node-group `taints` + `ami_type` in `modules/eks`, dedicated
  `opensearch` node group, S3 snapshot bucket + Pod Identity role, ECR repos,
  `cluster_oidc_issuer_url` output); S3 snapshot repository + SM policy; HA
  topology with dedicated cluster managers, zone spread + shard allocation
  awareness. **Not delivered**: ServiceMonitor scrape of the OpenSearch
  nodes — needs a client-cert ServiceMonitor (§2). Open items: §7.
- **Phase 4** — end-user identity: user-JWT passthrough agentgateway → MCP → OpenSearch
  (works on kind with `kagent/opensearch-obo-agent`), then true OBO with
  Keycloak token exchange and required audiences
  ([IDENTITIES.md §7.6](../../infrastructure/IDENTITIES.md#user-token-passthrough-is-not-oauth-obo)),
  DLS on `acl_groups`, demo with two users. The kagent side is
  `RemoteMCPServer.spec.tokenPassthrough: true` on `/mcp/opensearch` (Go
  runtime only; label `kagent.dev/discovery: disabled`). The gateway and
  OpenSearch sides already pass the token through.
  See [IDENTITIES.md §7.6 Pattern A](../../infrastructure/IDENTITIES.md#76-per-user-access-to-agents-and-tools-in-practice).

## 9. Layout

```
infrastructure/
  registry.yaml                                  # opensearch-operator 3.0.14, opensearch-cluster 3.3.5
  charts/opensearch-operator/                     # vendored
  charts/opensearch-cluster/                      # vendored
  images/opensearch/{Dockerfile,images.yaml}      # BUILT node image + dashboards/busybox/python mirrors
  images/opensearch-operator/images.yaml
  images/opensearch-mcp-server/{Dockerfile,images.yaml}   # BUILT (phase 2 consumer)
  products/opensearch/config-job/                 # env-agnostic kustomize base: Job + opensearch_config.py (+ tests/)
  images/data-prepper/images.yaml                 # mirrored Data Prepper 2.16.0
  environments/kind/applicationsets/kind-opensearch.yaml
  environments/kind/opensearch/
    operator-values.yaml
    cluster-values.yaml
    manifests/
      prereq/{namespaces,argocd-rbac,storage}.yaml
      keycloak-client.yaml  external-secrets.yaml  certificates.yaml  networking.yaml
      security/{securityconfig,k8s-issuer-discovery}.yaml
      config/{kustomization.yaml,files/*.json}     # 11-16 = AI objects (phase 2)
      mcp-server.yaml  agentgateway-mcp.yaml  kagent-rag.yaml
      data-prepper/{kustomization,external-secrets,deployment}.yaml + pipelines.yaml
  environments/kind/agentgateway/manifests/llm-egress{,-secrets}.yaml   # LLM egress (agentgateway tier)
  environments/kind/kafka/manifests/cluster/{kafka-cluster,kafka-topic,kafka-user,kafka-ca-readers}.yaml
  environments/{dev,prod}/                        # phase 3 (EKS): same files as kind, with the dev/prod transforms
    applicationsets/<env>-{cert-manager,opensearch}.yaml   (+ llm-egress element
                                                  #  in <env>-agentgateway.yaml)
    cert-manager/                                 # see platforms/cert-manager
    opensearch/
      operator-values.yaml  cluster-values.yaml   # managers + nodes pools, tolerations, zone awareness, S3 repo
      manifests/prereq/{namespaces,argocd-rbac,storage}.yaml   # gp3 classes (no local PVs)
      manifests/security/securityconfig.yaml      # no k8s-issuer-discovery (EKS issuer is public)
      manifests/config/files/50-snapshot-policy-platform-daily.json        # SM policy (dev/prod only)
      manifests/...                               # rest as kind; ExternalSecrets -> aws-secrets-manager
    agentgateway/manifests/llm-egress{,-secrets}.yaml
    kafka/manifests/cluster/{kafka-cluster,kafka-topic,kafka-user,kafka-ca-readers}.yaml
  terraform/modules/eks/                          # node_groups[*].taints + ami_type (AL2023)
  terraform/modules/platform/main.tf              # opensearch snapshot bucket + Pod Identity role
  terraform/environments/{dev,prod}/main.tf       # `opensearch` node group, ECR repos
scripts/bootstrap/deploy-opensearch.sh            # kind vault seeder (+ /etc/hosts; + LLM gateway key, data-prepper secret); no-op for dev/prod
scripts/bootstrap/sync-keycloak-realm.sh          # realm roles/groups/scopes + client service-account roles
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
# 5. Browse https://opensearch.kind.archistrate.dev (platform-admin is in opensearch-admins on kind).
# Phase 2 (AI):
#  - export OPENAI_API_KEY before step 3 (deploy-kagent.sh seeds kagent-local-vault;
#    agentgateway injects it on /llm/openai for the OpenSearch connectors).
#  - kagent agents use their own Substrate Actor JWTs (substrate tier) — no
#    Keycloak service-account grant is needed for them.
#  - the kafka listener change rolls the brokers once; Data Prepper waits for the
#    Strimzi CA secret, the config Job for opensearch-config-secrets.
#  - try it: kagent UI -> agent opensearch-rag-agent (after ingesting a chunk, §6).
# Offline tests:
python3 -m unittest discover -s infrastructure/products/opensearch/config-job/tests
```

## 11. Deploy (dev / prod on EKS)

Full environment runbook: [environments/dev/README.md](../../infrastructure/environments/dev/README.md)
(prod: same with `prod`). OpenSearch-specific steps:

```bash
# 1. Terraform (infrastructure/terraform/environments/<env>): creates the dedicated
#    `opensearch` node group (taint dedicated=opensearch:NoSchedule), the S3 bucket
#    archistrate-<env>-opensearch-snapshots + Pod Identity role (opensearch/opensearch),
#    and the ECR repos (cert-manager-*, trust-manager, opensearch*, data-prepper,
#    busybox, python).
terraform apply
terraform output cluster_oidc_issuer_url
# 2. Replace the EKS OIDC placeholder (EXAMPLED539D4633E53DE1B71EXAMPLE) in
#    environments/<env>/opensearch/manifests/security/securityconfig.yaml with that URL
#    (required_issuer + jwks_uri = <issuer>/keys), and 111122223333 with the account id.
# 3. Push the images into ECR archistrate-<env>/<image> — opensearch and opensearch-mcp-server
#    are platform-BUILT (build-images.yml), not the upstream tags.
# 4. AWS Secrets Manager entry archistrate-<env>/opensearch (keys: admin-password,
#    kibanaserver-password, dashboards-oidc-client-secret, dashboards-cookie-password,
#    llm-gateway-api-key, data-prepper-oidc-client-secret); archistrate-<env>/kagent must
#    hold OPENAI_API_KEY (agentgateway LLM egress).
# 5. DNS/TLS: opensearch.<domain> on the kgateway listener certificate + Route53.
# 6. Bootstrap (dev-cert-manager.yaml + dev-opensearch.yaml are in applicationSets.include):
scripts/bootstrap/deploy-argo-cd.sh dev
# 7. Once the KeycloakOIDCClients (kagent, data-prepper, opensearch-dashboards) exist:
scripts/bootstrap/sync-keycloak-realm.sh dev
# 8. Verify (break-glass session, §6): GET _cluster/health (green, 6 nodes),
#    GET _cat/nodeattrs?v (zone), POST _snapshot/platform-s3/_verify,
#    GET _plugins/_sm/policies/platform-daily-snapshots/_explain.
```
