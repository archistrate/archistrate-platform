# kagent platform

kagent delivered as a **vendored Helm chart** (`infrastructure/charts/kagent`,
0.9.10) + a **dedicated CloudNativePG database** + **Keycloak SSO via the
bundled oauth2-proxy**, wired into **Argo CD** as its own tier
([`kind-kagent` ApplicationSet](../../infrastructure/environments/kind/applicationsets/kind-kagent.yaml)).
kagent is the platform's **agent runtime**: a controller reconciles Agent and
MCP-server CRs into running workloads, fronted by a web UI.

> TL;DR of the decisions on this page:
> - kagent is delivered on the **app-of-applicationsets** path (a static
>   ApplicationSet), **not** the legacy app-of-apps.
> - **Namespace split by control-plane vs. workload:** `kagent-system` holds the
>   control plane (controller, UI, kagent-tools, kmcp, **database**,
>   **oauth2-proxy**); `kagent` holds the **workloads** (Agent + MCP-server CRs,
>   ModelConfig/prompt CRs). Putting the DB and oauth2-proxy in `kagent-system`
>   is a **deliberate refinement** of the convention (see below) — they are
>   control-plane infra, and colocating them with the controller/UI is what makes
>   their Secret/ConfigMap mounts resolve.
> - The chart's dev-only **bundled PostgreSQL is disabled**; kagent points at a
>   **dedicated 2-replica CNPG cluster** and reads its connection URI from the
>   CNPG-generated `kagent-db-app` Secret.
> - **SSO** runs through a Keycloak `kagent` OIDC client and the chart's bundled
>   **oauth2-proxy**; the controller runs in `trusted-proxy` mode.

---

## Why kagent is a standard chart product

Unlike Keycloak (a vendored operator manifest with no chart), kagent ships a
normal Helm chart, so it follows the mainstream archetype in
[ADDING-A-PRODUCT.md](../../infrastructure/ADDING-A-PRODUCT.md): chart pinned in
[registry.yaml](../../infrastructure/registry.yaml), vendored into
[charts/kagent](../../infrastructure/charts/kagent), images tracked/mirrored in
[images/kagent/images.yaml](../../infrastructure/images/kagent/images.yaml), and
a per-env values overlay
([environments/kind/kagent/values.yaml](../../infrastructure/environments/kind/kagent/values.yaml)).
CRDs ship as a separate chart
([charts/kagent-crds](../../infrastructure/charts/kagent-crds)) installed at
sync-wave `0`, ahead of the controller.

The chart is **not** modified for the environment — all environment-specific
behaviour (namespaces, external DB, SSO) is expressed through the values overlay
and raw manifests under
[environments/kind/kagent/](../../infrastructure/environments/kind/kagent).

---

## Architecture: control plane vs. workloads

kagent is split across **two namespaces**, both managed by Argo CD under the
single per-env `kind` AppProject (kagent is not blast-radius-isolated the way
Keycloak is, so it uses no scoped tenant project).

```
                         Argo CD (app-of-applicationsets)
                                     │
                          kind-kagent ApplicationSet
                 ┌───────────────────┴─────────────────────┐
     CONTROL PLANE (namespace: kagent-system)     WORKLOADS (namespace: kagent)
     ┌─────────────────────────────────────┐      ┌────────────────────────────────────┐
     │ kagent-controller (reconciles CRs)   │───▶ │ Agent CRs  (k8s, promql, helm, …)    │
     │ kagent-ui (web console)              │watch│ MCP servers (grafana-mcp, querydoc)  │
     │ kagent-tools (MCP server)            │     │ ModelConfig CR (OpenAI)              │
     │ kmcp controller                      │     │ builtin-prompts ConfigMap            │
     │ oauth2-proxy (Keycloak SSO)          │     │ kagent-openai Secret (ESO)           │
     │ CNPG Cluster `kagent-db` (2 replicas)│     └────────────────────────────────────┘
     │  • Services kagent-db-rw / -ro       │
     │  • Secret kagent-db-app (uri)        │
     │ HTTPRoute kagent.local ─▶ oauth2-proxy│
     └─────────────────────────────────────┘
```

### 1. Control plane — `kagent-system`

The chart's `namespaceOverride: kagent-system` places all control-plane resources
here:

- **kagent-controller** — watches the `kagent` namespace
  (`controller.watchNamespaces: [kagent]`) and reconciles Agent / MCP-server CRs.
  Runs in `trusted-proxy` auth mode (trusts the JWT oauth2-proxy sets).
- **kagent-ui** — the web console (`kagent-ui:8080`).
- **kagent-tools** — the bundled MCP tool server (subchart, pinned here so its
  tool-server URL resolves).
- **kmcp** — the MCP controller (subchart).
- **oauth2-proxy** — Keycloak SSO frontend (subchart,
  `oauth2-proxy.namespaceOverride: kagent-system`).
- **CNPG `kagent-db` Cluster** + its `kagent-db-app` Secret.
- **HTTPRoutes** (`kagent.local`, HTTP→HTTPS redirect).

### 2. Workloads — `kagent`

The user-facing agent surface. The controller reconciles these:

- **Agent CRs** — `k8s-agent`, `promql-agent`, `kgateway-agent`,
  `observability-agent`, `argo-rollouts-agent`, `helm-agent` (the `istio-agent`
  and `cilium-*` agents are disabled in kind). Built-in agents reuse the
  controller/app image.
- **MCP servers** — `grafana-mcp`, `querydoc`.
- **ModelConfig CR** — the OpenAI model config (`providers.openAI`, model
  `gpt-5`), keyed by the `kagent-openai` Secret.
- **builtin-prompts** ConfigMap and the `kagent-openai` ExternalSecret (ESO).

### The namespace-split refinement (a deliberate divergence)

[ADDING-A-PRODUCT.md](../../infrastructure/ADDING-A-PRODUCT.md) says control-plane
resources go in `<product>-system` and **workloads** (custom resources, agents,
MCP servers) go in the unsuffixed `<product>`. The **database** and **oauth2-proxy**
are control-plane infrastructure (they back the controller and front the UI), not
user workloads — so they belong in `kagent-system`. This also removes three
cross-namespace faults that arise if they sit in `kagent`:

1. the controller (in `kagent-system`) mounting the `kagent-db-app` Secret;
2. oauth2-proxy mounting the parent-chart `kagent-oauth2-proxy-templates`
   ConfigMap (rendered into `kagent-system` via `namespaceOverride`);
3. oauth2-proxy's unqualified `UPSTREAM_URL=http://kagent-ui:8080`, which only
   resolves in the UI's namespace.

`kagent` stays reserved for the agents and MCP servers the controller manages.

---

## Database (external CloudNativePG, not bundled)

The chart bundles a dev-only single PostgreSQL Deployment; it is **disabled**
(`database.postgres.bundled.enabled: false`, section retained for reference) in
favour of a dedicated HA CNPG cluster consuming the **shared** CloudNativePG
operator (from the `kind-postgres` tier).

- **Cluster** — `kagent-db`, **2 instances** (1 primary + 1 read replica),
  defined in
  [db-cluster-values.yaml](../../infrastructure/environments/kind/kagent/db-cluster-values.yaml)
  (the same `cloudnative-pg-cluster` chart Keycloak uses). On single-node kind,
  affinity co-locates the two instances; storage uses kind's default dynamic
  StorageClass.
- **Credential wiring** — with no `initdb.secret` override, CNPG auto-generates
  the `kagent-db-app` Secret including a full `uri`. The controller mounts that
  Secret read-only at `/etc/kagent/db/uri` (`controller.volumes`/`volumeMounts`)
  and consumes it via `database.postgres.urlFile` (`POSTGRES_DATABASE_URL_FILE`).
  No connection string is committed to Git.
- **Ordering** — the DB syncs at wave `1`, before the controller at wave `2`, so
  the Secret exists when the controller starts.

> **Future hardening:** a dedicated static Retain StorageClass + PVs (mirroring
> [keycloak's storage.yaml](../../infrastructure/environments/kind/keycloak/manifests/storage.yaml))
> if the kagent DB must survive `kind delete`; enable `vectorEnabled` only with a
> pgvector-capable image if long-term memory is needed.

---

## SSO (Keycloak OIDC via bundled oauth2-proxy)

kagent authenticates users through the shared Keycloak `platform` realm (the same
issuer Argo CD uses), using the chart's bundled **oauth2-proxy** subchart.

- **oauth2-proxy** (`kagent-system`) validates the Keycloak login and forwards
  the JWT on the `Authorization` header; the **controller** runs in
  `controller.auth.mode: trusted-proxy`, which **decodes that JWT without
  verifying its signature or expiry**.
- **Who may sign in** — only users with realm role `kagent-user` (group
  `kagent-users`, in the realm import). oauth2-proxy requests
  `openid profile email microprofile-jwt` (realm roles arrive in `groups`) and
  sets `allowed-group: kagent-user`. `cookie-refresh: 4m` keeps the forwarded
  token fresh (Keycloak's default token lifetime is 5m).
- **Controller API behind agentgateway** — oauth2-proxy sends `/api/` to the
  agentgateway East/West Gateway instead of the UI nginx. agentgateway verifies
  the JWT (Gateway-level Strict `AgentgatewayPolicy`), requires `kagent-user`
  (route `AgentgatewayPolicy`), strips `X-Agent-Name`/`X-User-Id`, then forwards
  to `kagent-controller:8083`
  ([controller-gateway.yaml](../../infrastructure/environments/kind/kagent/manifests/controller-gateway.yaml)).
  `/api/agentharnesses/` stays on the UI path (it is skip-auth, no token).
- **NetworkPolicies** ([networking.yaml](../../infrastructure/environments/kind/kagent/manifests/networking.yaml)) —
  the UI accepts traffic only from oauth2-proxy; the controller only from
  agentgateway, the UI (server-side calls) and kagent-managed agent pods. Agents
  and the UI still reach the controller directly with unverified tokens; that is
  the remaining trust boundary until upstream support below.
- **Client** — kagent **owns its own** confidential `kagent` client as a
  [`KeycloakOIDCClient` CR](../../infrastructure/environments/kind/kagent/manifests/keycloak-client.yaml)
  delivered by the kagent tier (into the `keycloak` namespace, where the
  Keycloak CR + its secretRef must live), **not** embedded in the keycloak realm
  import. `metadata.name` is the clientId.
- **Secrets (ESO, one source of truth)** — the client secret and oauth2-proxy
  cookie secret are generated once into the kagent vault (`kagent-local-vault`,
  seeded by [deploy-kagent.sh](../../scripts/bootstrap/deploy-kagent.sh)) and
  fanned out by two ExternalSecrets: `kagent-oauth2-proxy` in `kagent-system`
  (oauth2-proxy `config.existingSecret`) and `kagent-oidc-client` in `keycloak`
  (the CRD's `auth.secretRef`). Both read the **same** vault entry, so client
  secrets always match. Swap the SecretStore to a real vault in dev/prod.
- **Issuer / DNS** — `https://iam.local/realms/platform`, resolved in-cluster by
  the CoreDNS `iam.local` rewrite (wired by
  [deploy-kgateway.sh](../../kind/scripts/deploy-kgateway.sh)); `ssl-insecure-skip-verify`
  is set for the kind self-signed dev cert (same as Argo CD SSO).
- **Exposure** — [networking.yaml](../../infrastructure/environments/kind/kagent/manifests/networking.yaml)
  publishes `https://kagent.local` at the shared kgateway and 301-redirects HTTP
  to HTTPS; the route lives in `kagent-system` (same namespace as the oauth2-proxy
  Service, so no ReferenceGrant is needed).

> **LOCAL DEV ONLY:** the vault (`kagent-local-vault`) is a mock in-cluster
> Secret and the generated client/cookie secrets never leave the cluster. In
> dev/prod, point the ESO SecretStore at a real vault (Azure Key Vault / AWS SM)
> — the ExternalSecrets and consumers stay unchanged.

> **TODO — adopt upstream controller-side JWT validation.** kagent (0.9.10)
> offers only `unsecure` and `trusted-proxy` auth modes, so the controller itself
> never verifies a token; agentgateway + NetworkPolicies compensate. When kagent
> ships a mode that validates JWTs against the issuer/JWKS (signature, expiry,
> audience), switch `controller.auth.mode` to it, then reconsider the
> agentgateway hop (`controller-gateway.yaml`, the oauth2-proxy `/api/` upstream)
> and relax the controller NetworkPolicy. Track kagent's
> `docs/architecture/oidc-proxy-authentication.md` and release notes.

### Secret management: how prod-like is this?

The ESO wiring here is the **production pattern**, not a local-only shortcut —
moving to AKS (or EKS) is a **provider swap**, not a redesign.

**Portable as-is (the prod-like parts):**

- `ExternalSecret` → k8s `Secret` → consumer (`oauth2-proxy.config.existingSecret`,
  `KeycloakOIDCClient.auth.secretRef`).
- **One source of truth** fanned out to two namespaces so the values can't drift.
- **Pull + refresh** (`refreshInterval: 15m`); rotation is just updating the
  backing entry.

To run on AKS you change **only the `SecretStore.provider`** from `kubernetes` to
`azurekv`, and the `remoteRef.key`/`property` from mock-Secret keys to Key Vault
secret names. The `ExternalSecret`s, materialized Secrets, oauth2-proxy, and the
CRD are untouched — so it is equivalent to **Azure Key Vault surfaced into AKS
via ESO**.

**Still local-only (the honest gaps vs. prod):**

1. **Backing store is a mock.** Today it's the ESO Kubernetes provider reading
   the in-cluster `kagent-local-vault` Secret; in prod that becomes real Azure
   Key Vault. That Secret is the only non-prod object.
2. **Vault auth differs.** The mock authenticates with a k8s ServiceAccount +
   RBAC; AKV would use **Azure Workload Identity / managed identity** (federated)
   — a real trust boundary the mock doesn't have.
3. **Secret origin differs.** In kind, `deploy-kagent.sh` *generates* the secret
   and seeds the mock vault. In prod the value is provisioned **into AKV** by
   IaC/pipeline and ESO only reads it — the generate-and-seed step is the local
   convenience.

> Note on terminology: this is **ESO** (pull-based, materializes k8s Secrets).
> If "mirrored to AKS" means the **Azure Key Vault Provider for Secrets Store CSI
> Driver**, that's a different mechanism with the same AKV→Secret outcome; this
> repo standardizes on ESO, so the AKS path is "ESO + `azurekv` provider".

---

## M2M identity for MCP tools behind agentgateway (`kagent-agentgateway-egress`)

MCP servers behind the agentgateway East/West Gateway (e.g. OpenSearch's
`/mcp/opensearch`, `/mcp/opensearch-ml`) require a Keycloak JWT on every
request, but `RemoteMCPServer` only supports static headers. The kagent tier
therefore runs `kagent-agentgateway-egress` (Deployment + Service in `kagent`,
base [infrastructure/products/kagent/agentgateway-egress](../../infrastructure/products/kagent/agentgateway-egress)):
point a `RemoteMCPServer` at
`http://kagent-agentgateway-egress.kagent.svc.cluster.local:8080/mcp/<route>` and
the proxy forwards to agentgateway with a client-credentials token of the
**`kagent`** Keycloak client (scope `microprofile-jwt`; caller `Authorization`
dropped; `/mcp/` paths only; token cached and refreshed on 401; SSE streamed).

- The `kagent` client gains the `SERVICE_ACCOUNT` flow; its service account's
  realm roles are listed in the annotation
  `platform.devenv/service-account-realm-roles` (today `opensearch-rag-reader`)
  and applied by `scripts/bootstrap/sync-keycloak-realm.sh <env>` (Keycloak 26.7's
  client API can't). Run it once after the client exists.
- Secret: `kagent-agentgateway-egress-client` via ESO from the same entry as the
  client — kind: `kagent-local-vault/kagent-oidc-client-secret`; dev/prod: AWS SM
  `devenv-<env>/kagent` `oidc-client-secret` (shared ClusterSecretStore).
- Overlays: `environments/<env>/kagent/manifests/agentgateway-egress` (kind, dev,
  prod; `TOKEN_FORWARDED_HOST` = the env's public Keycloak host).
- NetworkPolicy: only `kagent` and `kagent-system` (agents + controller tool
  discovery) may reach it — everything that can, acts as `service-account-kagent`.
- Tests: `python3 -m unittest discover -s infrastructure/products/kagent/agentgateway-egress/tests`.

The kagent vault's `OPENAI_API_KEY` is also read by the agentgateway tier for
its OpenAI LLM-egress route (RoleBinding `external-secrets-secret-reader-agentgateway`).

---

## Argo CD delivery: ApplicationSet + sync waves

kagent is a static ApplicationSet reconciled by the self-managed
`kind-applicationsets` root. Every element uses the privileged `kind` AppProject;
the `kagent` and `kagent-system` namespaces are whitelisted in
[environments/kind/bootstrap/values.yaml](../../infrastructure/environments/kind/bootstrap/values.yaml)
`project.destinationNamespaces`, and the product file is in the
`applicationSets.include` set.

### Sync-wave ordering (RollingSync)

```
-2  prereq (namespaces kagent-system + kagent, Argo CD controller RBAC)   [kagent-system]
 0  CRDs (kagent-crds chart)                                              [kagent-system]
 0  storage (kagent-local-path StorageClass + PV — legacy, see note)      [kagent]
 0  secrets (ESO SecretStore + kagent-openai ExternalSecret)              [kagent]
 0  modelconfig, builtin-prompts, grafana-mcp/querydoc pull secrets       [kagent]
 1  database (CNPG Cluster kagent-db, 2 replicas)                         [kagent-system]
 2  controller/UI/kmcp/tools/oauth2-proxy (kagent chart)                  [kagent-system + kagent]
 2  networking (HTTPRoute kagent.local + HTTP→HTTPS redirect)             [kagent-system]
```

RollingSync gates the controller (wave 2) behind the DB (wave 1) and the wave-0
`kagent-secrets` ExternalSecret (Healthy only once ESO has materialised
`kagent-openai`). Cross-tier readiness (the CNPG / ESO operators from other tiers)
is handled by Argo CD sync retry/backoff.

> **Note — `storage.yaml` is now legacy.** The `kagent-local-path` StorageClass +
> `kagent-pv-1` PV backed the *bundled* PostgreSQL, which is disabled; the CNPG
> cluster uses kind's default dynamic StorageClass. The element is retained for a
> quick fallback to the bundled DB.

---

## Images

Tracked/mirrored in
[images/kagent/images.yaml](../../infrastructure/images/kagent/images.yaml)
(mirrored to `ghcr.io/senglehardt/images/<name>:<tag>`; the values files reference
the mirror). Image-pull auth is node-level (kubelet `config.json`), so no
`imagePullSecrets` are used.

| Image | Role | Tag |
| --- | --- | --- |
| `kagent-controller` | controller | 0.9.10 |
| `kagent-app` | agent runtime (built-in Agent CRs) | 0.9.10 |
| `kagent-skills-init` | skills init container | 0.9.10 |
| `kagent-ui` | web console | 0.9.10 |
| `kagent-tools` | MCP tool server | 0.2.1 |
| `kmcp-controller` | kmcp controller | 0.3.0 |
| `kagent-postgres` | bundled DB (disabled) | 18.3-alpine |
| `grafana-mcp` | observability MCP | latest |
| `querydoc` | document-query MCP (doc2vec) | 1.1.14 |

The `kagent-db` CNPG cluster reuses the mirrored `postgresql:18.4` image (shared
with Keycloak).

---

## Local access

Add a hosts entry:

```
127.0.0.1   kagent.local
```

- kagent UI: `https://kagent.local` — log in via Keycloak (`platform` realm).

The OpenAI key is the one **out-of-band** secret Argo CD can't hold in Git. Export
it before bootstrap so the seeder script populates the local backing vault:

```bash
export OPENAI_API_KEY=sk-...
scripts/bootstrap/deploy-kagent.sh kind   # seeds kagent-local-vault (optional; deploy-argo-cd.sh also does this)
```

The wave-0 `kagent-openai` ExternalSecret then materialises the Secret for the
controller and Agent workloads.

---

## Layout

```
infrastructure/
├── charts/kagent/                                        # vendored chart (0.9.10)
├── charts/kagent-crds/                                   # CRDs chart (wave 0)
├── images/kagent/images.yaml                             # image mirror inventory
├── environments/kind/kagent/
│   ├── values.yaml                                       # chart overlay: namespaces, external DB, SSO
│   ├── db-cluster-values.yaml                            # dedicated CNPG cluster (2 replicas)
│   ├── TODO.md                                           # status + follow-ups
│   └── manifests/
│       ├── prereq/namespaces.yaml                        # wave -3: kagent-system + kagent
│       ├── prereq/argocd-rbac.yaml                       # wave -2: controller RBAC per ns
│       ├── external-secrets.yaml                         # ESO SecretStore + kagent-openai
│       ├── modelconfig.yaml                              # OpenAI ModelConfig CR
│       ├── builtin-prompts.yaml                          # prompts ConfigMap
│       ├── grafana-mcp-pull-secret.yaml                  # MCP pull secret
│       ├── querydoc-pull-secret.yaml                     # MCP pull secret
│       ├── keycloak-client.yaml                          # kagent-owned KeycloakOIDCClient (→ keycloak ns)
│       ├── storage.yaml                                  # legacy StorageClass + PV (bundled DB)
│       └── networking.yaml                               # HTTPRoute kagent.local + HTTP→HTTPS
├── environments/kind/applicationsets/kind-kagent.yaml    # the kagent tier
└── environments/kind/keycloak/manifests/realm-import.yaml # argocd OIDC client (kagent owns its own, see kagent manifests)
scripts/bootstrap/deploy-kagent.sh                        # standalone OPENAI vault seeder
```

## Deploy

kagent ships with the environment's normal bootstrap (it is in the kind
`applicationSets.include` set):

```bash
export OPENAI_API_KEY=sk-...
scripts/bootstrap/deploy-argo-cd.sh kind    # one-time; then GitOps takes over
```

Then push + sync (or wait for auto-sync). Verify:

```bash
kubectl -n argocd get applications | grep kagent
kubectl -n kagent-system get deploy kagent-controller kagent-ui kagent-oauth2-proxy
kubectl -n kagent-system get cluster kagent-db
kubectl -n kagent get agents,remotemcpservers,modelconfig
```

## Operations / gotchas

- **Upgrades:** bump the chart pin in [registry.yaml](../../infrastructure/registry.yaml),
  re-vendor with `scripts/staging/mirror-charts.sh kagent`, and bump the image
  tags in [images/kagent/images.yaml](../../infrastructure/images/kagent/images.yaml)
  together (image ↔ values coupling) — see
  [UPGRADING.md](../../infrastructure/UPGRADING.md). Keep the `kagent-crds` chart
  at wave `0` and review the CRD diff.
- **Namespace moves:** if the DB or oauth2-proxy previously synced into `kagent`,
  delete the stale objects there (`kubectl delete cluster kagent-db -n kagent`)
  so Argo CD doesn't leave orphaned PVCs/pods behind.
- **Secrets are placeholders** (`change-me-…`) for local dev. Rotate them and, in
  dev/prod, source the OIDC client/cookie secrets and the OpenAI key from a real
  vault / `ExternalSecret` rather than inline in Git.
- **Optional demo tools** (extra agents, additional MCP images) are toggled in the
  values overlay; enable them **and** mirror their images before turning them on.
