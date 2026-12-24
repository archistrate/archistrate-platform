# Agent Registry — curated catalog of MCP servers, agents, skills and prompts

[Agent Registry](https://github.com/agentregistry-dev/agentregistry)
(agentregistry.dev, Apache-2.0) is the platform's single, curated catalog of
AI building blocks: MCP servers, agents, skills, prompts, models and plugins.
People browse it in a web UI, publish to it with `arctl` or the UI, and kagent
agents query it through its read-only MCP server.

| | |
| --- | --- |
| Tier / ApplicationSet | `agentregistry` — [`<env>-agentregistry.yaml`](../../infrastructure/environments/kind/applicationsets/kind-agentregistry.yaml) |
| Namespace | `agentregistry` (no operator, so no `-system` namespace) |
| Chart | `agentregistry` 0.4.0 (`oci://ghcr.io/agentregistry-dev/agentregistry/charts`), vendored, no patches |
| Image | `agentregistry-server` v0.4.0 (mirrored; [images.yaml](../../infrastructure/images/agentregistry/images.yaml)) |
| Database | app-owned CNPG cluster `agentregistry-db` (chart's bundled Postgres disabled) |
| UI / API | `https://agentregistry.kind.archistrate.dev` (kind), `agentregistry.dev.example.com`, `agentregistry.example.com` |
| In-cluster API | `http://agentgateway.agentgateway.svc.cluster.local:8080/agentregistry` (`arctl --registry-url`) |
| MCP | `…agentgateway…:8080/mcp/agentregistry` (Keycloak), `/mcp/actors/agentregistry` (kagent agents) |
| Access | realm roles `agentregistry-user` (read) / `agentregistry-publisher` (write) |

## 1. Summary of decisions

- **No authentication upstream, so the platform supplies it.** The OSS server
  ships no authn/authz (only a hook for integrators) and its API can publish,
  edit, delete and deploy. Keycloak is enforced by oauth2-proxy (UI) and
  agentgateway (API + MCP), and NetworkPolicies make them the only way in (§5).
- **Central data-plane model.** One registry for the platform, like Kafka
  topics or Polaris catalogs. Curation is a role (`agentregistry-publisher`),
  not a separate instance per team.
- **App-owned CNPG database** instead of the chart's bundled dev/eval
  Postgres: TLS-only, backed up to RustFS on kind like every other tier DB.
- **No Kubernetes API access.** v0.4.0 can deploy agents/MCP servers only into
  pre-1.0 kagent APIs, which kagent 1.0 doesn't serve. Its RBAC (cluster-wide
  create/delete on Secrets, Deployments, Services, ConfigMaps by default) is
  disabled and no ServiceAccount token is mounted (§8).
- **kagent + Agent Substrate integration** is the other direction: a
  `RemoteMCPServer` gives kagent agents the registry MCP tools, authenticated
  with per-actor Substrate JWTs (§7).

## 2. Upstream and versions

| Option | Status | Decision |
| --- | --- | --- |
| v0.4.0 release (chart + `server` image) | latest release (Aug 2026) | **used** |
| `main` (unreleased, Oct 2026) | new kagent runtime talks to kagent's **REST** API (`/api/agents`, `/api/toolservers`) | not used: kagent 1.0 replaced that API with its gRPC Session control plane, so `main` can't deploy into it either, and platform tiers pin releases |

Config is environment-only (`AGENT_REGISTRY_*`). Relevant settings:
`DATABASE_URL` (from the CNPG Secret), `MCP_PORT` 31313,
`MCP_REGISTRY_COMPAT_ENABLED` (off: anonymous, cross-namespace `/v0.1`),
`PLATFORM_MODE`. The chart's `enableRegistryValidation` value is not read by
v0.4.0. Telemetry is Prometheus metrics only (`agent_registry_*` on
`/metrics`); the server exports no OTLP traces, so the jaeger tier's producer
allow-list is unchanged.

## 3. Product classification

| Question | Answer |
| --- | --- |
| CRDs / cluster RBAC in the chart? | No CRDs. A ClusterRole (namespaces read + kagent/apps/core CRUD) — **disabled** (`rbac.enabled: false`). |
| Does the chart create the workload? | Yes: one Deployment + Service (`http` 12121→8080, `mcp` 31313). |
| Wave 0 | ExternalSecret, Keycloak clients, CNPG cluster. |
| Wave 1 | server, oauth2-proxy. |
| Images now vs later | server now; oauth2-proxy and postgresql reused from kagent / cloudnative-pg-cluster. Agent / MCP images the server could deploy: none (§8). |
| Namespaces | `agentregistry` only, plus product-owned objects in `keycloak` (clients) and `kagent` (RemoteMCPServer, Agent). |
| Data-plane model | **Central** (one platform catalog). |
| Argo CD health checks | none needed (no new CRDs). |
| Kubernetes floor | none beyond the platform's (1.37). |

## 4. Architecture and sync waves

```mermaid
flowchart LR
  B[Browser] -->|https://agentregistry.kind.archistrate.dev| KG[kgateway edge]
  CLI["arctl (device-flow token)"] --> KG
  KG --> OP[agentregistry-oauth2-proxy<br/>Keycloak SSO, agentregistry-user]
  OP -->|UI pages| AR[agentregistry :8080]
  OP -->|"/v0 + user JWT, Host agentregistry.kind.archistrate.dev"| AGW[agentgateway East/West]
  CI[in-cluster clients] -->|/agentregistry/v0 + Keycloak JWT| AGW
  KA[kagent agent<br/>Substrate actor] -->|atenet-egress injects actor JWT| AGW
  AGW -->|"/v0: GET user, else publisher"| AR
  AGW -->|"MCP, read-only tool allow-list"| MCP[agentregistry :31313]
  AR --> DB[(agentregistry-db<br/>CNPG, TLS only)]
  DB -.->|Barman, kind| S3[(RustFS cnpg-agentregistry-db)]
```

| Wave | Element | What |
| --- | --- | --- |
| -2 | `prereq` | namespace (labels `platform.archistrate.dev/substrate-trust-bundle`, and `platform.archistrate.dev/trust-bundle` on kind), Argo CD Role, DB StorageClass (+ local PV on kind) |
| 0 | `secrets` | ExternalSecret `agentregistry-oauth2-proxy` |
| 0 | `keycloak-client` | `KeycloakOIDCClient` `agentregistry` + `agentregistry-cli` (+ secret) in `keycloak` |
| 0 | `db` | `cloudnative-pg-cluster` → `agentregistry-db` |
| 1 | `server` | `agentregistry` chart |
| 1 | `oauth2-proxy` | Deployment + Service (dev/prod: 2 replicas + PDB) |
| 2 | `networking` | edge HTTPRoutes + NetworkPolicies |
| 3 | `agentgateway` | API and MCP routes, policies, `substrate-idp` backend (optional tier) |
| 3 | `kagent` | `RemoteMCPServer agentregistry` + `Agent agentregistry-catalog-agent` in `kagent` (optional tier) |
| 3 | `monitoring` | ServiceMonitor + `AgentRegistryDown` alert, only if the Prometheus CRDs exist |

Cross-tier prerequisites (in the ApplicationSet header): postgres, shared-infra
(ESO), keycloak, **agentgateway** (the UI's API calls go through it), and on
kind rustfs + cert-manager (backups). kagent + substrate and monitoring are
optional; their elements are last and degrade alone.

Startup: the server runs its schema migrations as the database owner
(serialized with `pg_advisory_lock`, so replicas are safe), then serves. No
setup Job. TLS to the database is enforced server-side (`hostssl` +
`hostnossl reject`); the chart can't mount the CNPG CA, so pgx negotiates TLS
without verifying the certificate.

## 5. Access control

Roles (realm import, every env; groups carry them):

| Realm role (group) | Grants |
| --- | --- |
| `agentregistry-user` (`agentregistry-users`, `agentregistry-admins`) | UI sign-in; `GET`/`HEAD`/`OPTIONS` on `/v0`; registry MCP server |
| `agentregistry-publisher` (`agentregistry-admins`) | every other `/v0` method (publish/apply, edit, delete, deploy) |

| Path | AuthN | AuthZ | File |
| --- | --- | --- | --- |
| UI pages (`/`, assets, `/health`, `/metrics`, `/docs`) | oauth2-proxy OIDC (PKCE) | `allowed-group: agentregistry-user` | [oauth2-proxy.yaml](../../infrastructure/environments/kind/agentregistry/manifests/oauth2-proxy.yaml) |
| `/v0` from the browser / `arctl` | oauth2-proxy (session or bearer) **and** agentgateway `keycloak-jwt` | agentgateway `agentregistry-api`: per HTTP method | [agentgateway.yaml](../../infrastructure/environments/kind/agentregistry/manifests/agentgateway.yaml) |
| `/agentregistry/v0` in-cluster | agentgateway `keycloak-jwt` | same policy | same |
| `/mcp/agentregistry` | agentgateway `keycloak-jwt` (+ MCP OAuth discovery) | `agentregistry-user`; tool allow-list | same |
| `/mcp/actors/agentregistry` | Substrate actor JWT (`aud agentregistry`) | `sub` starts with `actor/<atespace>/` of a listed atespace (`kagent`; on kind also `ex-04-registry`, §7); tool allow-list | same |
| server :8080 / :31313 directly | — | **NetworkPolicy**: :8080 from the proxy, `agentgateway`, Prometheus pods; :31313 from `agentgateway` | [networking.yaml](../../infrastructure/environments/kind/agentregistry/manifests/networking.yaml) |

Mutating endpoints all live under `/v0`; everything else the proxy forwards
straight to the server is read-only (`/logging` answers localhost only). The
model is coarse by design: a publisher can change any entry. Finer rules need
upstream's authorizer hook or CEL on `request.path`.

**CLI.** `arctl` sends `ARCTL_API_TOKEN` as a bearer:

```bash
export ARCTL_API_TOKEN=$(scripts/agentregistry/agentregistry-token.sh)   # device flow, client agentregistry-cli
SSL_CERT_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/archistrate/tls/ca.crt" arctl --registry-url https://agentregistry.kind.archistrate.dev get prompts   # kind: local dev CA (deploy-kgateway.sh)
```

`POST` and `DELETE /v0/apply` answer **200 even when an entry fails**: a script
must check `.results[].status` for `failed` (deleting an absent entry also
counts as `failed`, with the error `not found: …`).

Tokens live 5 minutes. oauth2-proxy accepts them because
`oidc-audience-claim: aud,azp` + `oidc-extra-audience: agentregistry-cli`
(Keycloak puts the client in `azp`; `aud` is absent).

## 6. Integration contract

| Tier | Provides to agentregistry | agentregistry provides / expects |
| --- | --- | --- |
| keycloak | realm `platform`, roles/groups above, `microprofile-jwt` `groups` claim | owns clients `agentregistry` (STANDARD) and `agentregistry-cli` (DEVICE); `sync-keycloak-realm.sh` enables the device grant |
| argo cd | AppProject destination `agentregistry`; namespaced controller Role (prereq) | static ApplicationSet; no new cluster kinds, no health checks |
| agentgateway | Gateway `agentgateway/agentgateway` (`http`, `from: All`), Gateway-wide `keycloak-jwt` | routes `agentregistry-api` (Host `agentregistry.<host>`, `/v0`), `agentregistry-api-internal` (`/agentregistry/v0`), `agentregistry-mcp`, `agentregistry-mcp-actors`; policies in `agentregistry` |
| kgateway (out-of-band) | edge Gateway `archistrate-gateway`, cert SAN `agentregistry.kind.archistrate.dev` (`deploy-kgateway.sh`) | HTTPRoutes `agentregistry`, `agentregistry-http-to-https` |
| kagent | `kagent` namespace, Harness `kagent`, `default-model-config`, `kagent-builtin-prompts` | `RemoteMCPServer agentregistry`, sample `Agent agentregistry-catalog-agent` |
| substrate | actor JWT issuer `https://idp.ate-system.svc`, egress injection, `substrate-ca-bundle` (namespace label) | audience `agentregistry`; accepts atespace `kagent` and the listed agent namespaces (§7) |
| postgres | CloudNativePG operator (+ Barman plugin on kind) | Cluster `agentregistry-db` |
| rustfs (kind) | bucket `cnpg-agentregistry-db`, STS grant `sa:agentregistry:agentregistry-db`, `agentregistry` in the `rustfs-ingress` NetworkPolicy allow-list (:9000) | — |
| monitoring (optional) | Prometheus selecting `release: kube-prometheus-stack` | ServiceMonitor `agentregistry`, PrometheusRule `agentregistry` |
| jaeger | — | no traces exported (metrics only) |

## 7. kagent and Agent Substrate

kagent agents use the registry to **discover** approved building blocks. The
[kagent.yaml](../../infrastructure/environments/kind/agentregistry/manifests/kagent.yaml)
element ships into `kagent`:

- `RemoteMCPServer agentregistry` → `/mcp/actors/agentregistry`,
  `actorJwt: {audiences: [agentregistry], expirationSeconds: 900}`. Substrate's
  egress gateway mints and injects a per-actor JWT; agentgateway checks
  issuer, audience and atespace. No Keycloak client or secret.
- `Agent agentregistry-catalog-agent` (Harness `kagent`) with the 16 list/get
  tools: answers "which MCP server should I use for X?" from the catalog only.

Constraint: kagent rejects an Agent whose RemoteMCPServers on one origin
(agentgateway:8080) ask for different `actorJwt` settings. An Agent that needs
the registry **and** the opensearch servers (`aud opensearch`) must use servers
with identical settings, e.g. `audiences: [agentregistry, opensearch]` on all
of them (each route still checks its own audience).

**Agents in their own namespace** ([ADR 0008](../../docs/adr/0008-kagent-agents-in-application-namespaces.md))
run in their own atespace, which the actor route refuses (403) until it is
listed. To let one read the catalog, add `jwt.sub.startsWith('actor/<ns>/')` to
policy `agentregistry-mcp-actors`
([agentgateway.yaml](../../infrastructure/environments/kind/agentregistry/manifests/agentgateway.yaml)).
The application then ships its own `RemoteMCPServer` with the same URL and
`actorJwt` as above, and its namespace needs no `substrate-ca-bundle`. The grant
is read-only: the REST API accepts only Keycloak tokens, so an actor can't
publish. First one: archistrate-workloads `examples/04-registry` (kind).

## 8. Deploying agents and MCP servers from the registry (not enabled)

Upstream's "deploy" feature registers a `Runtime` and creates workloads
through it. In v0.4.0 the Kubernetes runtime writes `kagent.dev/v1alpha2`
Agents/RemoteMCPServers and kmcp `MCPServer`s; kagent 1.0 serves only
`api.kagent.dev/v1alpha3` (Substrate) and no kmcp. Upstream `main` targets
kagent's former REST API, also gone in 1.0. So:

- no Runtime is registered, `rbac.enabled: false`, and
  `automountServiceAccountToken: false` (the server builds a Kubernetes client
  only when a Runtime exists, so it runs without API access — verified);
- a user who registers a Kubernetes Runtime gets errors, not workloads;
- deploy agents through GitOps (kagent `Agent`/`RemoteMCPServer` in a tier) and
  use the registry as the catalog.

Revisit when an agentregistry release supports kagent 1.0: grant RBAC scoped
with `rbac.watchedNamespaces` (never the default cluster-wide role), mirror
the images it deploys, and add those namespaces' policies.

## 9. Verification

Offline (no cluster):

```bash
scripts/staging/validate-helm.sh kind dev prod
helm template agentregistry infrastructure/charts/agentregistry -n agentregistry \
  -f infrastructure/environments/kind/agentregistry/agentregistry-values.yaml \
  | grep -E 'image:|kind: (ClusterRole|Role)'      # mirrored image, no RBAC objects
```

What was verified before merge:

- Every manifest and rendered chart, all three envs, accepted by
  `kubectl apply --dry-run=server` against the real CRDs (Gateway API,
  agentgateway, kagent 1.0, Keycloak operator, ESO, CNPG, Prometheus Operator)
  with strict field validation.
- oauth2-proxy v7.15.6 + Keycloak 26.7.3 with the kind realm import:
  `agentregistry-cli` tokens for `platform-admin`/`reader` → 200,
  `limited-user` → 403, garbage → 403, browser → 302; without the audience
  settings the CLI token is rejected.
- `sync-keycloak-realm.sh` against the previous realm: adds both roles, both
  groups, the scope mappings, `platform-admin`'s group and the CLI device
  grant; a second run applies 0 changes.
- Throwaway cluster with agentgateway v1.7.0, Keycloak and the real v0.4.0
  server: the matrix below, plus NetworkPolicies (direct :12121/:31313 from
  another namespace time out, the gateway path works).

Live matrix (from any pod; `TOKEN` from §5 or a password grant on a test
client):

| Request | Expected |
| --- | --- |
| `GET …:8080/agentregistry/v0/prompts`, no token | 401 |
| same, `agentregistry-user` | 200 |
| same, user without the role | 403 |
| `POST …/agentregistry/v0/apply`, `agentregistry-user` | 403 |
| same, `agentregistry-publisher` | 200 |
| `GET …:8080/v0/prompts` with `Host: agentregistry.kind.archistrate.dev` | 200 (edge route) |
| MCP `initialize` on `/mcp/agentregistry` without the role | 403 |
| MCP `tools/list` | exactly the 18 allowed tools |

MCP request sequence: [IDENTITIES.md §7.5](../../infrastructure/IDENTITIES.md#75-recipe-expose-an-mcp-server-with-tool-level-access).
The actor route needs a running substrate; check it with the sample Agent
(its tool calls appear in the agentgateway logs with `jwt.sub`
`actor/kagent/…`).

## 10. Environment differences

| | kind | dev / prod |
| --- | --- | --- |
| Images | GHCR mirror | ECR `archistrate-<env>/agentregistry-server`, `oauth2-proxy`, `postgresql` (Terraform `ecr_repositories`) |
| Host | `agentregistry.kind.archistrate.dev` (`/etc/hosts`, edge cert SAN) | `agentregistry.dev.example.com` / `agentregistry.example.com` (listener cert + Route53) |
| Secrets | `agentregistry-local-vault` seeded by `scripts/bootstrap/deploy-agentregistry.sh` | AWS SM `archistrate-<env>/agentregistry` (`oidc-client-secret`, `cookie-secret`) |
| Database | 1 instance, local PV `/opt/agentregistry-db-data/instance-1` (worker 1), Barman → RustFS | 2 (dev) / 3 (prod) instances on gp3, PDB, no backups yet (like every dev/prod CNPG DB) |
| Server / proxy | 1 / 1 replica | 2 / 2 replicas, zone spread, proxy PDB |
| oauth2-proxy TLS to Keycloak | verified (Let's Encrypt edge) | verified |
| IAM | — | none (no AWS API calls) |

## 11. Operations

```bash
# kind: the DB volume is a new kind mount -> recreate kind once (kind/scripts/deploy-kind-argocd.sh);
# deploy-kgateway.sh regenerates tls.crt when the agentregistry.kind.archistrate.dev SAN is missing.
scripts/bootstrap/deploy-agentregistry.sh kind      # /etc/hosts + vault (auto-run by deploy-applicationsets.sh)
scripts/bootstrap/sync-keycloak-realm.sh kind       # existing realm: roles, groups, CLI device grant
scripts/bootstrap/cnpg-backups.sh status            # agentregistry-db generation/backups
kubectl -n agentregistry logs deploy/agentregistry
```

- Grant access by group: `agentregistry-users` (read) or
  `agentregistry-admins` (publish). Changes apply at the next login.
- Break-glass (bypasses every check): `kubectl -n agentregistry port-forward
  svc/agentregistry 12121`.

## 12. Follow-ups

- [ ] Deploy runtime for kagent 1.0 once upstream supports it (§8).
- [ ] Seed the catalog with the platform's own MCP servers (opensearch,
      agentregistry) and sample agents as code (an idempotent `arctl apply`
      Sync-hook Job, ADDING-A-PRODUCT "REST-only configuration").
- [ ] Enable `MCP_REGISTRY_COMPAT_ENABLED` behind agentgateway for IDE MCP
      galleries (VS Code) once a client needs it.
- [ ] Verify the database certificate (needs an `extraVolumes` value upstream,
      or a chart patch, to mount `agentregistry-db-ca`).
- [ ] dev/prod database backups (same S3 + Pod Identity work as the other
      tiers).

## 13. Layout

```
infrastructure/
  registry.yaml                                  # chart pin agentregistry 0.4.0
  charts/agentregistry/                          # vendored chart
  images/agentregistry/images.yaml               # agentregistry-server v0.4.0
  products/agentregistry/monitoring/             # ServiceMonitor + alert (CRD-guarded chart)
  environments/<env>/agentregistry/
    agentregistry-values.yaml  db-cluster-values.yaml
    manifests/
      prereq/        namespaces.yaml  argocd-rbac.yaml  storage.yaml
      external-secrets.yaml  keycloak-client.yaml  oauth2-proxy.yaml
      networking.yaml  agentgateway.yaml  kagent.yaml
  environments/<env>/applicationsets/<env>-agentregistry.yaml
scripts/bootstrap/deploy-agentregistry.sh       # kind seeder (/etc/hosts, vault)
scripts/agentregistry/agentregistry-token.sh    # arctl token (device flow)
```
