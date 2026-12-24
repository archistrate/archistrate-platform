# Agent Substrate (substrate tier)

[Agent Substrate](https://ate.dev) is the actor runtime that runs agent-like
workloads in gVisor (or microVM) sandboxes. It snapshots, suspends and resumes
them, gives each actor its own identity, and enforces egress policy on everything
an actor sends. **kagent 1.0 runs every Agent as a substrate actor.**

| | |
| --- | --- |
| Distribution | `kagent-dev/substrate` **v1.0.1**, four Helm charts from `oci://ghcr.io/kagent-dev/substrate/helm` |
| Namespaces | `ate-system` (control plane, its DB) · `podcertificate-controller-system` (pod certificate signer) |
| Delivery | `environments/<env>/applicationsets/<env>-substrate.yaml` |
| Kubernetes floor | **1.37**. PodCertificateRequest + ClusterTrustBundle are GA there (kind node image, EKS `kubernetes_version`) |
| Data-plane model | **Shared operator, app-owned instances**: one control plane per cluster; each consumer owns its `WorkerPool`s and atespaces |

## 1. Design decisions

### 1.1 Independent product, not a kagent subchart

kagent 0.9.x bundled `substrate`/`substrate-crds` as subcharts. kagent 1.0
removed that bundling. Its chart README says "Substrate installed as its own
release", and only `kagent install` (the dev CLI) installs both together. This
platform follows that split:

- **One install per cluster.** Substrate owns cluster-scoped singletons: the
  `ate.dev` CRDs, the cluster-scoped `SandboxConfig`, a node DaemonSet
  (`atelet`, host `/var/lib/ate`), and a pod certificate signer whose signer
  names and ClusterTrustBundles are global. Upstream says "one controller
  serves the cluster". So **installing it twice (once inside kagent and once
  standalone) is not viable** and was rejected.
- **Tenancy happens inside substrate.** Consumers get atespaces, access
  policies and their own WorkerPools in their own namespaces. kagent is the
  first tenant. Any other agent framework can be onboarded the same way,
  without touching kagent.
- **Independent lifecycle.** Substrate has its own version-skew policy and
  upgrade order (§6), its own database and its own snapshot store.

### 1.2 Which distribution

| Option | Verdict |
| --- | --- |
| `agent-substrate/substrate` (upstream) | Installs only through the imperative `ate-setup` Go CLI (builds with ko, `ko://` manifests). It has **no Helm chart**, so it can't be delivered through GitOps without re-implementing the installer. |
| **`kagent-dev/substrate`** (chosen) | A downstream of upstream: **0 commits behind** upstream v1.0.0, plus Helm charts, `kubectl ate install/upgrade` and backports. It is the build kagent 1.0 compiles against (`go.mod` replace) and tests with. It publishes the only Helm charts and versioned images (`ghcr.io/kagent-dev/substrate/*`). |

Use v1.0.1, the newest patch. The skew policy says "patch releases add no API
fields and no schema migrations", and the only change from v1.0.0 is the
`kubectl ate` installer. If upstream later publishes official charts, switch the
four `registry.yaml` entries. The values schema is the same chart lineage.

### 1.3 Namespaces: an established exception

The platform convention ([ADDING-A-PRODUCT.md](../../infrastructure/ADDING-A-PRODUCT.md))
is `<product>-system` for a product's control plane and `<product>` for its
workloads. For the product `substrate` that would be `substrate-system` and
`substrate`. This tier instead keeps upstream's names:

| Convention would give | Used | Holds |
| --- | --- | --- |
| `substrate-system` | **`ate-system`** | ate-api-server, ate-idp-server, ate-controller, atenet router/egress, credential provider, atelet, `substrate-db` |
| (no equivalent) | **`podcertificate-controller-system`** | the cluster-wide pod certificate signer (`substrate-podcert`) |
| `substrate` | none | workloads run in each **consumer's** namespace (kagent → `kagent`) |

That is the exception: the names are not derived from the product name. It is
the same exception the platform already makes for `cnpg-system`. Reasons:

- **Identity is derived from the namespace.** Every SPIFFE ID
  (`spiffe://cluster.local/ns/ate-system/sa/...`), the API audience
  `api.ate-system.svc`, the actor JWT issuer `https://idp.ate-system.svc`
  (the `iss` every relying party pins: agentgateway, OpenSearch) and the
  service-DNS certificate SANs all embed `ate-system`. Renaming changes every
  identity and every relying-party configuration.
- **Consumers default to it.** kagent's `config.substrate` endpoints default to
  `*.ate-system.svc`, and `kubectl ate` defaults to `--namespace ate-system`.
- **Upstream docs and runbooks** (CA rotation, JWT key rotation) use it.

Renaming is possible, because the charts use the release namespace and kagent's
endpoints are configurable. It would mean overriding the issuer, audience,
`bootstrapOwners`, `ingressAllowedSPIFFEIDs`, the authn ConfigMap, every
relying party and every `kubectl ate` call, and diverging from upstream for no
functional gain. **`substrate-db` lives in `ate-system`** with the control plane
(the convention is that an app-owned database lives with its owner).

### 1.4 Version compatibility (pinned set)

| Component | Version | Why |
| --- | --- | --- |
| substrate charts + images | 1.0.1 | Latest 1.0 patch |
| kagent | 1.0.0 | Built against substrate 1.0.0 (patch-compatible with 1.0.1) |
| agentgateway | v1.7.0 | Substrate's router/egress dataplane. The chart pins **the same digest** the agentgateway product mirrors (`sha256:60216aaf…`), so both products share one image |
| Kubernetes | ≥ 1.37 | Pod certificates and ClusterTrustBundles are GA. EKS can't enable beta APIs or feature gates |

## 2. Components and sync waves

| Wave | Element | What |
| --- | --- | --- |
| -2 | `prereq` | Namespaces, Argo CD RBAC, storage (kind: local PVs; EKS: gp3 StorageClass) |
| 0 | `crds` | `substrate-crds` (WorkerPool, SandboxConfig, CSIDriverConfig) |
| 0 | `secrets` | ESO: DB login passwords → connection strings |
| 0 | `rustfs-credentials` | **kind only**: ESO keys of the RustFS IAM users `substrate` (snapshots) and `cnpg-substrate-db` (DB backups) |
| 0 | `bootstrap` | **Sync-hook Job** (`products/substrate/bootstrap`). Creates the CA pools, actor JWT pool and `actor-id-ca-certs`, reconciles `ate-api-authentication`, and publishes the service-DNS CA roots to `cert-manager/substrate-servicedns-ca`. Also creates the break-glass ServiceAccount |
| 0 | `keycloak-client` | Product-owned `KeycloakOIDCClient substrate` (public, DEVICE) |
| 1 | `trust-bundle` | trust-manager `Bundle substrate-ca-bundle`: service-DNS CA → namespaces labelled `platform.archistrate.dev/substrate-trust-bundle=true` (relying parties that verify actor JWTs) |
| 1 | `podcert` | `substrate-podcert`: the cluster-wide pod certificate signer |
| 1 | `db` | `cloudnative-pg-cluster` → app-owned `substrate-db` (shared CNPG operator) |
| 1 | `networking` | Ingress policies for our pods in the default-deny `ate-system` |
| 2 | `db-setup` | **Sync-hook Job** running the vendored upstream `setup.sql` |
| 2 | `atelet` | `substrate-atelet`, upgraded before ate-api-server |
| 3 | `control-plane` | `substrate`: ate-api-server, ate-idp-server, ate-controller, atenet router + egress gateway, k8s credential provider (`atelet.enabled=false`, `rustfs.enabled=false`) |

### Why a bootstrap Job

The charts consume per-cluster key material that only substrate's own tools
create, in a substrate-specific format:

- `service-dns-ca-pool`, `pod-identity-ca-pool`, `postgres-ca-pool`
  (podcert namespace)
- `actor-id-ca-pool`, `egress-mitm-ca-pool`, `actor-id-jwt-pool`,
  `actor-id-ca-certs` (ate-system)

The Job runs the released, checksum-pinned `kubectl-ate` binary
(`admin make-ca-pool` / `make-jwt-pool`) in a platform-built image
(`images/substrate`). That way no format is re-implemented. It
**create-if-absent**s everything, matching `kubectl ate install`. The keys are
generated in the cluster and never reach Git or a vault, and Argo CD never
renders or prunes them.

The Job also renders the `ate-api-authentication` ConfigMap: the
auto-discovered ServiceAccount issuer (EKS issuers are per-cluster) plus
`providers.json` (Keycloak). ate-api-server reads that ConfigMap only at
startup, so the Job restarts ate-api-server when the content changes.

Finally it publishes the **public root certificates** of `service-dns-ca-pool`
(never the keys) as ConfigMap `cert-manager/substrate-servicedns-ca`. That is
the source of the `substrate-ca-bundle` Bundle, through which relying parties
verify ate-idp-server's TLS when they fetch the actor JWT key set. The Job
re-publishes it on every sync, so a CA added to the pool reaches them.

## 3. Storage

| | kind | dev / prod (EKS) |
| --- | --- | --- |
| Database | `substrate-db` (CNPG, 2 instances) on static local PVs (`local_mount/substrate-db-data`) | `substrate-db` (CNPG, 2 dev / 3 prod, zone anti-affinity) on `substrate-db-gp3-retain` |
| Snapshots | the platform-shared **RustFS** ([platforms/rustfs](../rustfs/README.md)), HTTPS S3 API, bucket `ate-snapshots`, web identity for `ate-system/ate-api-server` + `ate-system/atelet` (projected token → RustFS STS; chart patches `0004`/`0002-objectstore-web-identity`) | **S3** `archistrate-<env>-substrate-snapshots` (Terraform), **EKS Pod Identity** with no static keys |
| Sandbox assets (gVisor) | upstream public `gs://gvisor` (anonymous read over the internet) | **S3 mirror** `archistrate-<env>-substrate-assets` (Terraform, versioned). atelet has read-only access. Filled by `scripts/staging/mirror-substrate-assets.sh <env>` |
| Credentials | ESO from `substrate-local-vault` (seeded by `scripts/bootstrap/deploy-substrate.sh`) | ESO from AWS SM `archistrate-<env>/substrate` (`SUBSTRATE_DB_OWNER_PASSWORD`, `SUBSTRATE_DB_READWRITE_PASSWORD`) |

**Local storage for kind: the platform-shared RustFS.** It is the same store
upstream's own kind install bundles (Apache-2.0, S3 API), deployed once for the
whole platform by the `kind-rustfs` tier instead of the chart's
`rustfs.enabled`. Substrate is configured exactly as it is for external S3:
only the endpoint and path-style addressing differ. The platform CA and web
identity (no keys) are injected into the object-store plugin sidecars by the
rustfs tier's MutatingAdmissionPolicy, so the charts stay values-only. The store survives `kind` recreates, and so does `substrate-db`:
it is backed up continuously to RustFS and restored on bootstrap
(`scripts/bootstrap/cnpg-backups.sh`), so actor/tag metadata and the snapshots
it references stay consistent.

Snapshot locations use `gs://<bucket>/<prefix>/` syntax for the S3 backend too
(upstream convention). Prefixes: `substrate/` is the cluster default and
`kagent/` is the kagent Harness. Terraform outputs `substrate_snapshots_bucket`.
Keep `substrate-values.yaml` and `kagent/manifests/runtime/harness.yaml` in sync
with it.

Pod Identity roles (`modules/platform`):

- `ate-system/ate-api-server`: list, get, put, delete and multipart on the
  snapshot bucket (copies and deletes whole snapshots). No access to assets.
- `ate-system/atelet`: list, get, put and multipart on the snapshot bucket
  (never delete), `s3:GetObject` on the assets bucket, and **ECR pull on only
  the three harness repositories** (see §5).

**Sandbox asset mirror (dev/prod).** The chart's `gvisor-default`
SandboxConfig pins each gVisor release by URL and sha256. Chart patch
`0002-gvisor-asset-base-url` makes the URL prefix a value
(`gvisorAssets.baseURL`). dev/prod point it at their assets bucket. kind keeps
the upstream default. `mirror-substrate-assets.sh` renders that SandboxConfig
twice (defaults → source, env values → target). So the asset list is never
duplicated, and a chart bump that adds a gVisor version is mirrored by
re-running the script. The script verifies every download against the pinned
sha256 before uploading, and skips objects already present with that digest.
**Run it before syncing a chart bump.** On the S3 backend, a missing `s3://`
asset is not fetched from the internet as a fallback (only `gs://` URLs are).

## 4. Authentication and authorization

| Caller | Credential | Principal | Authorization |
| --- | --- | --- | --- |
| Substrate components | SPIFFE pod certificates (podcert signer) | `spiffe://cluster.local/ns/ate-system/sa/<component>` | System roles |
| **kagent controller** | Pod certificate (`controller.substrateClientCertificate.enabled`) | `spiffe://cluster.local/ns/kagent-system/sa/kagent-controller` | **Bootstrap owner** (creates atespaces) + `atenetRouter.ingressAllowedSPIFFEIDs` |
| Break-glass admin | `kubectl -n ate-system create token substrate-admin --audience api.ate-system.svc` | `system:serviceaccount:ate-system:substrate-admin` | Bootstrap owner (global `owner`) |
| **People (Keycloak)** | `scripts/substrate/substrate-token.sh` → ID token from client `substrate` (aud=`substrate`) | the token's `sub` | Access policies (`user:<sub>`) |
| **kagent agents (actors)** | Actor JWT minted per actor by ate-idp-server keys; injected by the egress gateway (`RemoteMCPServer.spec.actorJwt`) | `actor/<atespace>/<actor>` (iss `https://idp.ate-system.svc`) | Relying parties: agentgateway `/mcp/actors/*` (opensearch, agentregistry) + OpenSearch (§4.1) |

- **Keycloak integration.** ate-api-server trusts the `platform` realm as the
  JWT provider `keycloak`. On kind, the issuer `https://iam.kind.archistrate.dev` uses the
  per-machine gateway certificate, which `deploy-substrate.sh` publishes as
  ConfigMap `substrate-oidc-ca`. Inside the cluster, `iam.kind.archistrate.dev` resolves to
  kgateway through the CoreDNS rewrite, exactly like Argo CD SSO. dev/prod use
  the system roots.
- **Authorization stays in substrate.** Access policies name individual
  principals. Substrate has **no group or claim mapping**, so Keycloak realm
  roles and groups can't grant substrate roles. Substrate ignores groups and
  grants access per `sub`. The `sub` is the Keycloak user id, which changes
  whenever the user is recreated, and access policies are live state, not
  Git. So **re-grant people by hand after each rebuild** (and after recreating
  a user). See [infrastructure/IDENTITIES.md](../../infrastructure/IDENTITIES.md).
  Grant people by `sub`:

  ```bash
  scripts/prereqs/install-kubectl-ate.sh                # once: the pinned kubectl-ate
  SUBSTRATE_TOKEN_SUB=1 scripts/substrate/substrate-token.sh   # the user prints their sub
  scripts/substrate/grant-access.sh <sub> owner                # or viewer; -a <atespace>; --revoke
  ```

  `grant-access.sh` acts as `substrate-admin` with a 10-minute token kept in
  a private temp directory, and creates or updates the policy. The local
  identities script's `substrate_grant` calls it for you.

- **No shared `ate-client` owner.** Upstream's kind convenience (every
  `kubectl ate` user without `--token-file` is a global owner) is not
  configured in any environment. Use the `substrate-admin` token.
- **API ingress.** Only namespaces labelled `ate.dev/api-access=true` reach
  ate-api-server (`kagent-system` has the label). Actor ingress is mTLS with an
  allow-list (only the kagent controller).
- **Argo CD.** The tier is delivered and health-gated by Argo CD.
  `WorkerPool` and kagent `Agent` have Lua health checks in
  `bootstrap/values.yaml`. Substrate has no UI, so there is no browser SSO.

### 4.1 Per-agent identity (actor JWTs) for downstream services

Substrate gives **every actor its own identity**: an ES256 JWT with
`iss=https://idp.ate-system.svc`, `sub=actor/<atespace>/<actor>`, and the
claim `actor.ate.dev{atespace, actorName, actorUID}`. The audience is chosen by
the consumer. kagent agents use it for MCP tools, so no shared kagent service
account or secret is involved:

```text
Agent actor ──(placeholder)──▶ atenet-egress ──Bearer <actor JWT, aud=opensearch>──▶
  agentgateway /mcp/actors/opensearch{,-ml}   Strict JWT: ONLY substrate's issuer,
                                              aud opensearch; CEL sub startsWith 'actor/kagent/'
  ──passthrough──▶ MCP server ──▶ OpenSearch  openid_substrate_actor_auth_domain
                                              (sub → user actor/kagent/<actor> → platform_rag_read;
                                               keys via agentgateway /substrate-idp/openid/v1/jwks)
```

- **Minting and injection** are done by substrate. kagent compiles
  `RemoteMCPServer.spec.actorJwt {audiences, expirationSeconds}` into a gateway
  binding. The runtime only ever holds an inert placeholder. Tokens last 300 to
  3600 s (900 here) and are refreshed by the gateway.
- **Separate routes.** Keycloak principals keep `/mcp/opensearch*` (with MCP
  OAuth discovery). Actors use `/mcp/actors/*`, whose route-level policy
  *replaces* the Gateway's Keycloak policy and trusts only substrate's issuer.
  A separate route is needed because `jwtAuthentication.mcp` allows exactly one
  provider. Neither route accepts the other's tokens.
- **`worker-for-actor/…` tokens are rejected.** They share the signing keys,
  hence the `actor/` prefix check.
- **Key set over TLS.** ate-idp-server serves `/openid/v1/jwks` on 443 with a
  pod certificate (only SAN `idp.ate-system.svc`). agentgateway verifies it
  with `substrate-ca-bundle` (§2), pinning SNI and SAN `idp.ate-system.svc`,
  and reloads the bundle whenever it changes. Substrate's own NetworkPolicy
  admits any source to the IdP, because it serves only public documents.
- **No startup ordering.** OpenSearch's security plugin would read a CA file
  only when it builds the auth domain, and Argo CD cannot order or re-trigger
  across ApplicationSets. So OpenSearch holds no substrate CA. It fetches the
  key set lazily over in-cluster HTTP from agentgateway's `substrate-idp-jwks`
  route (`/substrate-idp/openid/v1/jwks`, rewritten to the IdP; GET only, the
  key set only). This is the same split-horizon pattern as Keycloak's JWKS.
  Tiers can sync in any order and converge without restarts.
- **Authorization granularity.** Static policy can only key on the atespace
  (kagent puts every Agent of a namespace in the atespace of the same name).
  The per-actor `sub` is in every audit log, and kagent's
  `AgentIdentityService/ResolveAgentIdentity` resolves a token to the exact
  Agent and Session. Per-*agent* authorization is a follow-up (TODO.md).
- **Substrate never authorizes end users.** It authenticates the kagent
  controller (SPIFFE) and the actors. The user's bearer token and `X-User-Id`
  do pass through the router to the runtime as A2A metadata, but Substrate
  does not inspect them. Per-user tool and data access is user token passthrough
  (`tokenPassthrough`, Pattern A). Which users may start which agents is
  kagent's `Authorizer` (Pattern B). See
  [IDENTITIES.md §7.6](../../infrastructure/IDENTITIES.md#76-per-user-access-to-agents-and-tools-in-practice).
- **One token per origin.** Substrate injects one credential per
  (origin, header), and kagent rejects conflicting ones. So every actorJwt
  RemoteMCPServer on `agentgateway:8080` must use identical `actorJwt`
  settings (the audience list may hold several audiences).

### 4.2 Least privilege

Substrate's own policies are authoritative. This platform never widens them:

- **Actor egress: substrate's default, no routes.** An actor has **no** egress
  unless its atespace's egress policy grants a destination, and the platform
  adds none: no `EgressPolicy` objects, no Harness/WorkerPool egress settings,
  no chart default-allow. (An application may ship its own `EgressPolicy` in its
  agent namespace.) The only grants are the exact origins kagent compiles
  per agent from what that agent references:

  | Grant | Why | Agents |
  | --- | --- | --- |
  | kagent controller (runtime API) | runtime control plane, kagent-runtime Actor JWT | every agent (built in) |
  | `https://api.openai.com:443` | its `ModelConfig` (API key injected by the gateway) | every agent on `default-model-config` |
  | `http://agentgateway.agentgateway.svc.cluster.local:8080` | its `RemoteMCPServer`s (Actor JWT injected) | `opensearch-rag-agent` |

  Each rule is an exact scheme, host and port: no wildcards, no other ports,
  and it is not shared with other agents. Anything more must be an explicit
  `EgressPolicy` the Agent references (`spec.egressPolicyRefs`), reviewed in
  Git. Golden-snapshot initialization (`GoldenEgressPolicy` gate) gets only
  the controller.
- **Network.** The chart installs a default-deny ingress policy for all of
  `ate-system` plus per-component allows. Platform NetworkPolicies select
  **only platform pods** (`substrate-db`, bootstrap). They never
  select a substrate component, so they cannot open a path substrate closes.
  The `substrate-db` policy admits only ate-system clients and the CNPG
  operator pod. Consumer-side policies only admit `atenet-egress` where a
  granted destination lives (the kagent controller). They never add
  destinations.
- **Secrets.** Chart patch `0001-credential-provider-namespaced-secret-rbac`
  replaces upstream's cluster-wide Secret `get` ClusterRole for the
  credential provider with a namespaced Role per
  `credentialProvider.namespacePolicies[].allowedNamespaces` (`kagent`; in an
  agent namespace with a credential of its own, that one Secret). No grant means
  no Secret access, enforced by Kubernetes RBAC as well as by the provider. The
  platform sets `secretReaderRbac: false` and
  ships those Roles itself (`substrate/manifests/credential-provider-rbac*.yaml`):
  the `kagent` namespace belongs to a later ApplicationSet wave, so its Role
  is deployed by the kagent tier (`<env>-kagent.yaml`, step w0), before any
  agent needs it. A new grant needs both the
  `namespacePolicies` entry and its Role + RoleBinding.
- **Admin.** No shared `ate-client` owner. The bootstrap owners are the kagent
  controller's SPIFFE ID and the break-glass `substrate-admin` ServiceAccount.
  The bootstrap Job's RBAC is pinned by `resourceNames` wherever it reads or
  patches.
- **Cloud.** atelet can read assets but not write or list them. ECR pull is
  limited to the harness repositories. ate-api-server has no asset or ECR
  access.
- **Accepted as-is.** The remaining substrate ClusterRoles are functional
  (pods/nodes/CRDs, signer verbs pinned by `resourceNames`), with no Secret
  access.

## 5. Integration contract with kagent (consumer)

| Setting | Substrate side | kagent side |
| --- | --- | --- |
| API / router / issuer | `api.ate-system.svc:443`, `atenet-router.ate-system.svc:443`, `ateApi.actorJWTIssuer: https://idp.ate-system.svc` | `config.substrate.{apiEndpoint,routerUrl,actorJwtIssuer}` |
| Client identity | `bootstrapOwners` + `ingressAllowedSPIFFEIDs` list the controller SPIFFE ID | `controller.substrateClientCertificate.enabled: true`; namespace label `ate.dev/api-access=true` |
| Preview gates | `preview: [PerTemplateSnapshotLocation, GoldenEgressPolicy]` (substrate **and** atelet) | Harness `substrate.snapshotPolicy.location` |
| Capacity | (`SandboxConfig gvisor-default`) | `WorkerPool kagent-default` in `kagent` with labels `kagent.dev/worker-pool-name/-namespace`; `Harness kagent` references it |
| Network | Actor egress leaves via `atenet-egress` | kagent NetworkPolicies admit `ate-system/app=atenet-egress` to the controller |
| Secret credentials | `credentialProvider.namespacePolicies: [{atespace: kagent, allowedNamespaces: [kagent]}]`, plus one `{atespace: <ns>, allowedNamespaces: [kagent]}` per kagent agent namespace, with `<ns>` added if it injects a Secret of its own ([ADR 0008](../../docs/adr/0008-kagent-agents-in-application-namespaces.md)) | ModelConfig API-key Secrets in `kagent` (`shared-openai` for agent namespaces) |
| Actor identity | issuer `https://idp.ate-system.svc`, `substrate-ca-bundle` | `RemoteMCPServer.spec.actorJwt` (opensearch tier's `kagent-rag.yaml`) |
| Tracing | `otel.traces` (substrate + atelet values) → `jaeger-collector.jaeger.svc:4317`; the atenet router (agentgateway) joins each actor request to the caller's trace | `config.runtimeDefaults.telemetry` → kagent compiles the OTLP origin into each agent's egress grants (actor spans leave via `atenet-egress`); `config.telemetry` for the controller — [platforms/jaeger](../jaeger/README.md) |

**Actor images are pulled by atelet, not the kubelet.** atelet authenticates
only through kubelet credential-provider exec plugins.

- **EKS:** the node's `ecr-credential-provider`
  (`atelet.imageCredentialProvider*`) runs with atelet's environment, which is
  atelet's Pod Identity role (granted ECR pull). The harness images come from
  the ECR mirror.
- **kind:** nodes have no plugin, so actor images are pulled **anonymously**.
  kubelet's own GHCR auth (`/var/lib/kubelet/config.json`) does not apply to
  atelet. The kind harness images are pinned by digest, and must be public
  (GitHub → package → Package settings → Change visibility):
  - `ghcr.io/archistrate/images/golang-adk` (GHCR mirror)
  - `ghcr.io/archistrate/images/kagent-codex-harness` (GHCR mirror)
  - `ghcr.io/kagent-dev/kagent/claude-harness` (upstream, same digest as the
    mirror: it bundles the proprietary Claude Code CLI, so the
    `kagent-claude-harness` mirror must not be public; ADR 0007)

  Every other mirrored image is pulled by the kubelet and stays private.

## 6. Upgrades

The version-skew order is `substrate-crds` → `substrate-podcert` →
`substrate-atelet` → `substrate` → clients (kagent). The sync waves encode this
order. See [UPGRADING.md "Special case — Agent Substrate"](../../infrastructure/UPGRADING.md).
Patch and minor releases within 1.x are compatible. Bump the four charts
together, then the component images. Upgrade kagent only after substrate.

Every re-vendor re-applies `infrastructure/chart-patches/substrate/*.patch`
(0001 credential-provider RBAC, 0002 gVisor asset base URL). A patch that no
longer applies fails `mirror-charts.sh`: rebase it, or drop it if upstream
fixed the issue. After a bump, run `scripts/staging/mirror-substrate-assets.sh
dev|prod` **before** syncing dev/prod, so new gVisor versions are in S3.

## 7. Runbooks

- **CA expiry.** CA pools are valid for one year and nothing renews them.
  Before expiry, add a new CA to the pool (or recreate the pool Secrets
  following upstream's rotation guidance), then restart the substrate
  components and the kagent controller. Track the expiry with
  `kubectl -n ate-system get secret actor-id-ca-pool -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -enddate`.
- **Actor JWT key rotation.** Use `kubectl ate admin add-jwt-key` /
  `activate-jwt-key` / `remove-jwt-key` against `ate-system/actor-id-jwt-pool`
  (upstream `docs/guides/actor-jwt-key-rotation.md`).
- **Changing JWT providers.** Edit `manifests/bootstrap/providers.json` and
  sync. The bootstrap Job rewrites the ConfigMap and restarts ate-api-server.
- **kind.** `scripts/bootstrap/deploy-substrate.sh kind` seeds the vault and
  the Keycloak CA. It runs automatically from `deploy-applicationsets.sh`.
  `scripts/bootstrap/sync-keycloak-realm.sh kind` enables the client's device
  grant.

## 8. Verified on a live cluster

The design was exercised end to end on a throwaway kind v1.37.0 cluster:

- The bootstrap Job ran with its least-privilege RBAC, re-runs were
  idempotent, and a provider change restarted ate-api-server.
- Trust bundles were published with **no feature gates**.
- CNPG `substrate-db` worked with `setup.sql` over TLS and through the
  NetworkPolicies.
- atelet and the control plane came up with these values.
- `kubectl ate` worked as `substrate-admin`.
- kagent's WorkerPool resolved `gvisor-default` and was Healthy by the Lua
  check.
- A gVisor actor's golden snapshot was published to RustFS, and
  suspend/resume round-tripped through the default-deny namespace.

That run found two issues, both fixed: OTLP export spam with no collector
(since then only traces are on, exported to the jaeger tier; metrics/logs
stay off) and the worker-selection labels (now documented).

## 9. Known gaps / follow-ups

Open items (bucket names, HA replicas, per-agent authorization, …) are tracked
in [TODO.md](TODO.md).
