# Argo Workflows platform (with Argo Events + a dedicated PostgreSQL cluster)

GitOps delivery of [Argo Workflows](https://argoproj.github.io/workflows/) and
[Argo Events](https://argoproj.github.io/events/), backed by a **dedicated
PostgreSQL cluster** for the Workflow Archive, made fault-tolerant with a
JetStream EventBus and exposed through kgateway on `*.argo.kind.archistrate.dev` subdomains. It
is a single **product** whose components all live in the `argo-workflows-system`
namespace:

| Component | Chart | Role | Wave |
| --- | --- | --- | --- |
| `argo-workflows` | [`argo-workflows`](../../infrastructure/charts/argo-workflows) (2.0.0, appVersion `v4.1.0`) | workflow controller + server (UI/API) + CRDs | `1` |
| `argo-events` | [`argo-events`](../../infrastructure/charts/argo-events) (2.4.24, appVersion `v1.9.11`) | events controller + CRDs | `0` |
| `postgres-cluster` | [`cloudnative-pg-cluster`](../../infrastructure/charts/cloudnative-pg-cluster) (0.8.1) | a CloudNativePG `Cluster` CR (`argo-workflows-db`) | `0` |

Delivered on the **ApplicationSet path** (the primary onboarding path in
[`infrastructure/ADDING-A-PRODUCT.md`](../../infrastructure/ADDING-A-PRODUCT.md)),
not the legacy app-of-apps. The dedicated database is a **second consumer of the
existing CloudNativePG operator** (installed by the [postgres](../postgres)
product in `cnpg-system`) — **no second operator is installed here**.

Beyond the three Helm components, the product ships raw manifests (wired into the
same ApplicationSet) for robustness and exposure:

- **`storage.yaml`** (wave `0`) — a dedicated `StorageClass` + 3 local PVs backing JetStream.
- **`keycloak-client.yaml`** (wave `0`, lands in `keycloak`) — the product-owned Keycloak `KeycloakOIDCClient` (`argo-workflows`) + its client secret.
- **`sso.yaml`** (wave `0`) — the `argo-server-sso` credentials Secret + the SSO-RBAC ServiceAccounts (admin / read-only). See [SSO (Keycloak OIDC)](#sso-keycloak-oidc).
- **`approval-gates.yaml`** (wave `0`) — the approval gates of applications: namespace, approver, admission policies. See [Approval gates of applications](#approval-gates-of-applications).
- **`eventbus.yaml`** (wave `1`) — a JetStream `EventBus` (`default`, 3 replicas) + a `PodDisruptionBudget` (minAvailable 2).
- **`webhook-eventsource.yaml`** (wave `2`) — the `webhook` `EventSource` (bearer-token protected) + its auth Secret. See [Webhook EventSource & security](#webhook-eventsource--security).
- **`networking.yaml`** (wave `3`) — kgateway `HTTPRoute`s (Workflows UI with `/argo-workflows` prefix strip, Events webhook, root + HTTP→HTTPS redirects) and a kgateway `TrafficPolicy` disabling timeouts on the long-lived UI stream.

## Operator product decision

Recorded per the ADDING-A-PRODUCT.md "Operator product decision" checklist:

| Question | Argo Workflows | Argo Events | postgres-cluster |
| --- | --- | --- | --- |
| Chart bundles CRDs? | yes (via a hook `Job`, `crds.full=true`) | yes (rendered as templates) | no (CRDs owned by the postgres product's operator) |
| Chart bundles cluster RBAC? | yes (aggregate `ClusterRole`s, `createAggregateRoles: true`) | no (namespaced by default) | no |
| Chart creates the workload? | yes — controller + server | controller now; a JetStream `EventBus` is deployed via raw manifest (EventSource/Sensor are future CRs) | yes — the `Cluster` CR |
| What starts at wave `0`? | — | events controller + CRDs | the `argo-workflows-db` Cluster |
| What starts at wave `1`? | workflow controller + server + CRDs | — | — |
| Images now vs later | controller/executor/server/crdinstaller now | events controller + JetStream (nats/exporter/reloader) now; eventsource/sensor share the argo-events image, added when those CRs exist | reuses the already-mirrored `postgresql` image |

All cluster-scoped kinds these charts create (CRDs, aggregate `ClusterRole`s,
admission webhooks) are already covered by the Argo CD bootstrap `ClusterRole`
([`bootstrap/templates/cluster-rbac.yaml`](../../infrastructure/bootstrap/templates/cluster-rbac.yaml));
**no novel cluster kind** was added.

## Waves & dependency ordering

Argo Workflows' archive backend is PostgreSQL, so the database must be Healthy
before the workflow controller starts. RollingSync rolls the components out in
sync-wave steps and gates each step on the previous one's health:

```
wave -2  prereq            namespace + Argo CD controller RBAC
wave  0  postgres-cluster  argo-workflows-db (CNPG Cluster)   ┐
wave  0  argo-events       events controller + CRDs           │ roll out together,
wave  0  storage           JetStream StorageClass + local PVs │ roll out together,
wave  0  keycloak-client   Keycloak OIDC client (ns keycloak) │ gate wave 1
wave  0  sso               argo-server-sso + SSO-RBAC SAs     ┘
wave  1  argo-workflows    workflow controller + server + CRDs  (waits for the DB)
wave  1  eventbus          JetStream EventBus (3 replicas) + PDB
wave  2  webhook-eventsource  `webhook` EventSource + auth Secret (waits for the EventBus)
wave  3  networking        kgateway HTTPRoutes + TrafficPolicy (waits for every backend Service)
```

Argo Events has no database dependency, so it sits at wave `0` alongside the DB.

## Layout

```
infrastructure/
├── registry.yaml                                     # pins argo-workflows 2.0.0, argo-events 2.4.24
├── charts/
│   ├── argo-workflows/                               # vendored chart (unpacked source)
│   └── argo-events/                                  # vendored chart (unpacked source)
├── images/
│   ├── argo-workflows/images.yaml                    # controller, argoexec, argocli, crdinstaller
│   └── argo-events/images.yaml                       # events controller + JetStream (nats, exporter, reloader)
├── environments/kind/argo-workflows/
│   ├── argo-workflows-values.yaml                    # workflow chart overrides (+ archive → DB)
│   ├── argo-events-values.yaml                       # events chart overrides (+ JetStream image map)
│   ├── postgres-cluster-values.yaml                  # argo-workflows-db Cluster config
│   └── manifests/
│       ├── prereq/namespaces.yaml                    # argo-workflows-system namespace (wave -3)
│       ├── prereq/argocd-rbac.yaml                   # per-namespace controller RBAC (wave -2)
│       ├── storage.yaml                              # JetStream StorageClass + 3 local PVs (wave 0)
│       ├── keycloak-client.yaml                      # KeycloakOIDCClient argo-workflows + secret (wave 0, ns keycloak)
│       ├── sso.yaml                                  # argo-server-sso + SSO-RBAC ServiceAccounts (wave 0)
│       ├── approval-gates.yaml                       # applications' approval gates (wave 0, ADR 0011)
│       ├── eventbus.yaml                             # JetStream EventBus + PodDisruptionBudget (wave 1)
│       ├── webhook-eventsource.yaml                  # webhook EventSource + bearer-token Secret (wave 2)
│       └── networking.yaml                           # kgateway HTTPRoutes + TrafficPolicy (wave 3)
└── environments/kind/applicationsets/
    └── kind-argo-workflows.yaml                      # the static ApplicationSet (all components)

kind/kind-config.yaml                                 # JetStream local-PV extraMounts (worker)
kind/scripts/deploy-kind.sh                           # creates/wipes JetStream data dirs + fills mounts
kind/scripts/deploy-kgateway.sh                       # gateway cert SANs incl. *.argo.kind.archistrate.dev
infrastructure/bootstrap/values.yaml                  # argo-workflows-system in destinationNamespaces; Argo CD domain cd.argo.kind.archistrate.dev
scripts/staging/validate-helm.sh                      # argo-workflows + argo-events in CHART_VALUES
platforms/argo-workflows/README.md                    # this doc
```

## Design decisions

- **Assume-default Helm (baseline).** Chart behaviour is left at its defaults
  (cluster-wide controllers, `crds.full=true` installer Job for Workflows,
  server/UI enabled, CNPG auto-generated DB credential) and only images are
  repointed at the GHCR mirror. The archive wiring is the one functional
  override. Refactor (ESO credentials, managed roles, single-namespace scope,
  event workloads) is a follow-up stage.
- **One namespace per product.** All components deploy into
  `argo-workflows-system`; the CNPG operator (cluster-wide watch from
  `cnpg-system`) reconciles the `Cluster` CR there, and the cluster-wide
  argo-events controller reconciles the `EventBus` there.
- **Vendor charts, mirror images.** Charts are unpacked into
  `infrastructure/charts/` and committed; images are mirrored to GHCR and pinned
  in `infrastructure/images/**/images.yaml`.

## Deploy (ApplicationSet path)

`scripts/bootstrap/deploy-argo-cd.sh` applies every file under
`environments/<env>/applicationsets/`, including `kind-argo-workflows.yaml`:

```bash
# Re-run to (re)generate the product's Applications:
scripts/bootstrap/deploy-argo-cd.sh kind

# Local branch test (repoints every generated Application at the branch):
ARGOCD_TARGET_REVISION=<branch> scripts/bootstrap/deploy-argo-cd.sh kind
```

Toggle the whole product by adding/removing (or commenting elements in)
`environments/kind/applicationsets/kind-argo-workflows.yaml`.

> **Before the first deploy:** the image digests in `images/**/images.yaml` are
> empty until mirrored. Push the branch so the `mirror-images` workflow copies
> them to GHCR, or run `scripts/staging/mirror-images.sh argo-workflows argo-events`
> with GHCR push credentials. The `postgresql` image is already mirrored; the
> JetStream `nats` / `prometheus-nats-exporter` / `nats-server-config-reloader`
> images are tracked under `images/argo-events` and mirrored by the same command.

## The dedicated PostgreSQL cluster

[`postgres-cluster-values.yaml`](../../infrastructure/environments/kind/argo-workflows/postgres-cluster-values.yaml)
renders a single-instance CNPG `Cluster` named `argo-workflows-db` from the
mirrored `postgresql:18.4` image:

```
argo-workflows-db-rw.argo-workflows-system.svc.cluster.local:5432   # read-write (primary)
argo-workflows-db-ro.argo-workflows-system.svc.cluster.local:5432   # read-only (replicas)
```

- Database + owner role: `argo_workflows` (underscore — Postgres-idiomatic; the
  Kubernetes objects use the hyphenated `argo-workflows`).
- Credential secret: `argo-workflows-db-app` (auto-generated by CNPG — no ESO
  wiring yet), keys `username` / `password`.
- Superuser access disabled; single instance, `2Gi`, kind default StorageClass.

## Workflow Archive wiring

`argo-workflows-values.yaml` sets `controller.persistence` so the workflow
controller archives completed workflows into the dedicated database:

```yaml
controller:
  persistence:
    archive: true
    archiveTTL: 5d
    nodeStatusOffLoad: true            # also offload live node status to the DB
    connectionPool: { maxIdleConns: 50, maxOpenConns: 80 }
    postgresql:
      host: argo-workflows-db-rw
      port: 5432
      database: argo_workflows
      tableName: argo_workflows
      userNameSecret: { name: argo-workflows-db-app, key: username }
      passwordSecret: { name: argo-workflows-db-app, key: password }
      ssl: true
      sslMode: require                # CNPG serves TLS with its own CA (no CA verification)
```

The controller and the `argo-workflows-db-app` secret are in the **same**
`argo-workflows-system` namespace, as the chart requires. The chart's own
`server.httproute` is disabled — routing is done by raw manifests (below).

## Fault tolerance: JetStream EventBus

Argo Events runs on a **JetStream (NATS)** `EventBus` (`default`) for durability
and recovery ([`manifests/eventbus.yaml`](../../infrastructure/environments/kind/argo-workflows/manifests/eventbus.yaml)):

- **Network layer** — `replicas: 3` form a RAFT quorum; the bus survives a single
  node/pod loss. A `PodDisruptionBudget` (`minAvailable: 2`) preserves the
  majority during drains/rollouts.
- **Disk layer** — `persistence` binds each replica to a dedicated local PV
  (`volumeSize: 100Mi`) from the `argo-events-jetstream-local-path` StorageClass
  ([`manifests/storage.yaml`](../../infrastructure/environments/kind/argo-workflows/manifests/storage.yaml)),
  so stream state survives pod teardowns.
- **Images** — the `version: "2.10.10"` image set (nats + exporter + reloader) is
  resolved from `configs.jetstream.versions` in `argo-events-values.yaml`,
  repointed at the GHCR mirror.

On kind, the PV host paths (`/opt/argo-events-jetstream-data/node-{0,1,2}`) are
bind-mounted into the worker by `deploy-kind.sh` (see `kind-config.yaml`
`extraMounts`) and wiped on a full recreate so a fresh EventBus re-inits cleanly.
In production, drop `storage.yaml` and point `persistence.storageClassName` at a
cloud SSD class (dynamic provisioning).

### Event pipelines of applications

The controller is cluster-wide, so an application runs its **own** `EventBus`,
`EventSource`s and `Sensor`s in its own namespace. They find a bus only in their own
namespace, so they can't use this one. The application's Argo CD project must allow
the three kinds (`examples` does, in the kind bootstrap values). First user:
archistrate-workloads `examples/07-ambient-agent`. What it had to work around in v1.9.11:

- the bus defaults to three stream replicas, so a one-replica bus needs `streamConfig: "replicas: 1"`;
- sizes in `streamConfig` are plain numbers: `50MB` is read as 0, no limit;
- `retryStrategy.factor` is a bare number: with quotes the Sensor is Ready and drops every event;
- a Sensor doesn't start without a ServiceAccount token, even if it needs no rights;
- the image runs as root, so `runAsNonRoot` needs a `runAsUser`;
- the Kafka EventSource's default protocol version is too old for Kafka 4: set `version`;
- the **Kafka trigger** turns off TLS verification whenever TLS is on, and reports success
  before the broker has the record. Don't use it with credentials or for dead letters;
- an HTTP trigger can send only a fixed `Authorization` header, so it can't call anything
  that needs a Keycloak token;
- a trigger's `rateLimit` lets ten requests through at once after a quiet time;
- Argo CD has a health check for `EventBus` only: an Application stays Healthy while its
  `EventSource` or `Sensor` is broken. Check their `status.conditions`.

### Approval gates of applications

An application's workflow can wait for a person before it acts
([ADR 0011](../../docs/adr/0011-approval-gates-for-application-workflows.md), kind only). The gate is
a namespace of its own, and
[`manifests/approval-gates.yaml`](../../infrastructure/environments/kind/argo-workflows/manifests/approval-gates.yaml)
(Application `kind-argo-workflows-approval-gates`) holds what the application must not own:
the namespace, the approver's SSO account and Role, a quota, and two admission policies. First user:
archistrate-workloads `examples/08-approval-gate`.

To add one, copy its block in that file and change the namespace, the realm role, the template's name, its
parameters and the form of the name. Then, in the application's `WorkflowTemplate`:

- **Set a default that doesn't approve.** A `suspend` with a `duration` ends by *resuming*, so silence must yield
  another value than the approving one. Make the decision a `supplied` output with `default: no-answer`.
- **Give the suspend step one input with the same name,** with an `enum`. The UI sends every input back as an output, so
  a second input breaks the form.
- **Make the choice obvious.** The form is a dropdown, and the parameter's name is its only label: name it
  `approve-or-reject`, and make `choose` its default. Approvers send a preselected answer without noticing.
- **Quote both sides of `when`:** unquoted, `no-answer == approve` is a subtraction, and the workflow ends with an error.
- **Check the approval again in the gated step:** the decision, and the labels `workflows.argoproj.io/action`
  (`Resume`), `/actor` and `/actor-preferred-username`.
- **Turn log archiving off** (`archiveLogs: false`, also in each template's `archiveLocation`), unless its
  ServiceAccounts have a RustFS grant.
- **Give its ServiceAccounts `create` and `patch` on `workflowtaskresults`,** or its steps fail.
- **Send the approvers a link:** `/argo-workflows/workflows/<namespace>/<name>`. The UI's lists show only
  `argo-workflows-system`. In the graph they click the suspended step and its own RESUME button. The one above the
  graph sends no decision.

`argo submit` and the UI's Submit button don't work for such a namespace: with `--namespaced`, argo-server doesn't
find its templates. The application creates the workflow through the Kubernetes API.

## Networking & exposure (kgateway)

All routes attach to the shared `archistrate-gateway` (kgateway-system) on
`*.argo.kind.archistrate.dev` subdomains (added to the gateway cert SANs in
[`deploy-kgateway.sh`](../../kind/scripts/deploy-kgateway.sh); `/etc/hosts`
entries seeded by `deploy-argo-cd.sh`). See
[`manifests/networking.yaml`](../../infrastructure/environments/kind/argo-workflows/manifests/networking.yaml):

| Route | Host / listener | Behaviour |
| --- | --- | --- |
| `argo-workflows-server` | `workflows.argo.kind.archistrate.dev` (https) | `/argo-workflows` → `argo-workflows-server:2746`, **prefix stripped** (`URLRewrite` `ReplacePrefixMatch: /`) |
| `argo-workflows-root-redirect` | `workflows.argo.kind.archistrate.dev` (https) | exact `/` → `/argo-workflows` (301) |
| `argo-http-to-https` | `workflows`/`events.argo.kind.archistrate.dev` (http :80) | → https (301) |
| `argo-events-webhook` | `events.argo.kind.archistrate.dev` (https) | `/` → `webhook-eventsource-svc:12000` (webhook EventSource) |

A kgateway **`TrafficPolicy`** (`argo-workflows-stream-timeouts`) targets the
Workflows route and sets `timeouts.request: "0s"` + `timeouts.streamIdle: "0s"`
(kgateway treats `0` as "no timeout") so the UI's long-lived SSE watch stream is
not severed with a 504.

> **Why the prefix strip.** `server.baseHref: /argo-workflows/` only rewrites the
> UI's `<base href>`; argo-server itself serves `/api/`, `/oauth2/*` and the UI
> assets at **root** paths. The `argo-workflows-server` route therefore rewrites
> `/argo-workflows/<x>` → `/<x>` — without it the SSO callback
> (`/argo-workflows/oauth2/callback`) and API calls would fall through to
> `index.html`.

> The `webhook-eventsource-svc` backend is created by argo-events from the
> `webhook` `EventSource` (wave `2`); networking syncs after it (wave `3`) so the
> route is Healthy on first sync.

> Argo CD itself now lives at `cd.argo.kind.archistrate.dev` (was `argocd.local`); Workflows at
> `workflows.argo.kind.archistrate.dev`, Events at `events.argo.kind.archistrate.dev`.

## Webhook EventSource & security

[`manifests/webhook-eventsource.yaml`](../../infrastructure/environments/kind/argo-workflows/manifests/webhook-eventsource.yaml)
deploys a `webhook` `EventSource`: argo-events runs an HTTP server (Deployment +
`webhook-eventsource-svc:12000`) that accepts `POST /trigger` and publishes each
request to the `default` EventBus. It is the generic HTTP entry point for
external triggers (GitHub, CI, `curl`); a `Sensor` (not yet deployed) turns those
events into Workflows.

> **Security.** The `argo-events-webhook` route exposes this endpoint **outside
> the cluster**, and once a Sensor exists any accepted request can start a
> Workflow. The EventSource therefore sets `authSecret`: requests without
> `Authorization: Bearer <token>` are rejected. Treat the token like a
> deploy credential — never commit a real value, rotate it if leaked, and give
> each caller only what it needs. TLS terminates at the gateway, so the token is
> never sent in clear over the public listener (`:80` only redirects to https).

| | kind | dev / prod |
| --- | --- | --- |
| Endpoint | `https://events.argo.kind.archistrate.dev/trigger` | `https://events.dev.example.com/trigger` / `https://events.example.com/trigger` |
| Token source | ESO `ExternalSecret` `argo-events-webhook-auth` from `argo-workflows-local-vault` (generated) | ESO `ExternalSecret` `argo-events-webhook-auth` from AWS Secrets Manager `archistrate-<env>/argo-workflows` key `webhook-token` (synced before the EventSource) |
| Before first sync | nothing | add `webhook-token` to the AWS SM secret, or the EventSource never becomes Healthy and RollingSync stalls before networking |

Further hardening when a Sensor is added:

- Scope the Sensor's trigger to a fixed `WorkflowTemplate` and validate the
  payload with `dependencies[].filters` — never pass the raw body into a
  Workflow spec.
- Give the Sensor its own ServiceAccount allowed only to `create` Workflows in
  `argo-workflows-system`.
- For provider webhooks (e.g. GitHub), prefer the provider-specific EventSource,
  which verifies the HMAC signature, over the generic bearer token.

Test (kind):

```bash
TOKEN=$(kubectl -n argo-workflows-system get secret argo-events-webhook-auth -o jsonpath='{.data.token}' | base64 -d)
curl -k -X POST https://events.argo.kind.archistrate.dev/trigger \
  -H "Authorization: Bearer $TOKEN" -d '{"hello":"world"}'   # accepted
curl -k -X POST https://events.argo.kind.archistrate.dev/trigger -d '{}'                                  # rejected
```

## SSO (Keycloak OIDC)

The Argo Workflows UI authenticates humans through Keycloak, mirroring
[Argo CD's SSO](../keycloak/README.md#argo-cd-sso-keycloak-oidc--break-glass)
in kind, dev and prod. `server.authModes: [client, sso]` — `client` (a
Kubernetes bearer token, e.g. `argo auth token` / `kubectl create token`) stays
enabled as the **break-glass** path if Keycloak is down.

| Piece | Where | Notes |
| --- | --- | --- |
| OIDC client `argo-workflows` | `manifests/keycloak-client.yaml` (ns `keycloak`) | **Product-owned** `KeycloakOIDCClient` (not in the realm import). `STANDARD` flow; redirect `https://<workflows-host>/argo-workflows/oauth2/callback` |
| `argo-server-sso` Secret | `manifests/sso.yaml` (ns `argo-workflows-system`) | Keys `client-id` / `client-secret`; argo-server reads it from its own namespace |
| `server.sso.*` | `argo-workflows-values.yaml` | issuer = Keycloak public URL (`/realms/platform`), scopes `openid profile email microprofile-jwt`, `customGroupClaimName: groups`, `rbac.enabled: true` |
| Roles | `keycloak/manifests/realm-import.yaml` | realm role `argo-workflows-admin` (group `argo-workflows-admins`) and `argo-workflows-viewer` (group `argo-workflows-viewers`) |
| SSO RBAC | `manifests/sso.yaml` | SA `argo-workflows-sso-admin` (rule `'argo-workflows-admin' in (get($env, 'groups') ?? [])`, precedence 1 → `argo-workflows-admin` ClusterRole) and `argo-workflows-sso-readonly` (rule `'argo-workflows-viewer' in (get($env, 'groups') ?? [])`, precedence 0 → `argo-workflows-view`); a user matching neither gets no SA, so argo-server denies every request, each with a `<sa>.service-account-token` Secret. Both are bound in `argo-workflows-system` only, plus: Roles `argo-workflows-sso-events-{admin,view}` for `eventsources`/`sensors`/`eventbus` (the aggregate roles don't cover Argo Events kinds), and ClusterRoles `argo-workflows-sso-cluster-templates-{admin,view}` for the cluster-scoped `clusterworkflowtemplates` (deliberately not `argo-workflows-admin` cluster-wide) |

**Groups claim.** `KeycloakOIDCClient` cannot declare protocol mappers, so the
product-owned client cannot add Argo CD's group-membership mapper. Instead the
argo-server requests Keycloak's built-in optional **`microprofile-jwt`** scope,
whose `groups` claim carries the user's effective **realm roles** (including
roles inherited from groups). Put admins in the `argo-workflows-admins` group
and read-only users in `argo-workflows-viewers`. Every other authenticated
user gets **no access**, the same model as Argo CD (`argocd-admins` /
`argocd-viewers`, empty default role).

> **Role scope mapping (required).** Operator-created clients have
> `fullScopeAllowed: false`, and the `KeycloakOIDCClient` CRD cannot change
> that or add scope mappings. A role therefore only reaches the token if a scope
> maps it, so the realm import maps `argo-workflows-admin` and
> `argo-workflows-viewer` onto the `microprofile-jwt` client scope (`scopeMappings`). Without it the `groups`
> claim is **omitted entirely** and every login fails with
> `{"code":7,"message":"not allowed"}`.
>
> **Missing-claim-safe rule.** Users with no mapped role still get no `groups`
> claim, and argo-server aborts RBAC on the first rule that errors rather than
> trying the next one. The admin rule is therefore
> `'argo-workflows-admin' in (get($env, 'groups') ?? [])`, not
> `'argo-workflows-admin' in groups`. The read-only rule uses the same form
> for `argo-workflows-viewer`. A user with neither role matches no SA and is
> denied.
>
> **Namespaced server.** The SSO SAs are bound with `RoleBinding`s in
> `argo-workflows-system` only (the sole `controller.workflowNamespaces` entry).
> argo-server runs with `--namespaced` (`server.extraArgs`) so the UI lists that
> namespace instead of all namespaces, which would fail with `Permission denied,
> you are not allowed to list workflows in namespace ""`. The flag limits the lists,
> not the rest: a workflow in another namespace opens and resumes through its own URL if
> the user's SA has rights there ([Approval gates](#approval-gates-of-applications)). If users
> should *browse* more namespaces later, drop the flag and bind the SSO SAs in each one.

**Per environment.**

| | kind | dev / prod |
| --- | --- | --- |
| Issuer | `https://iam.kind.archistrate.dev/realms/platform` (CoreDNS rewrite in-cluster) | `https://iam.dev.example.com/realms/platform` / `https://iam.example.com/realms/platform` |
| UI | `https://workflows.argo.kind.archistrate.dev/argo-workflows` | `https://workflows.dev.example.com/argo-workflows` / `https://workflows.example.com/argo-workflows` |
| TLS | Let's Encrypt gateway cert, `insecureSkipVerify: false` | CA-signed, `insecureSkipVerify: false` |
| Client secret | ESO from `argo-workflows-local-vault` (generated) into both namespaces | ESO from AWS Secrets Manager `archistrate-<env>/argo-workflows` key `oidc-client-secret` into **both** `argo-workflows-oidc-client` (keycloak) and `argo-server-sso` |
| Test user | `platform-admin`, generated password ([IDENTITIES.md](../../infrastructure/IDENTITIES.md)) (member of `argo-workflows-admins`) | federate/assign real users to `argo-workflows-admins` |

> **Existing realms.** `KeycloakRealmImport` only **creates** a realm — it does
> not update one that already exists. On a cluster whose `platform` realm was
> imported before this change, create the role + group once by hand (the client
> itself is reconciled by the operator from the `KeycloakOIDCClient`):
>
> ```bash
> NS=keycloak; POD=keycloak-0
> USER=$(kubectl -n $NS get secret keycloak-bootstrap-admin -o jsonpath='{.data.username}' | base64 -d)
> PASS=$(kubectl -n $NS get secret keycloak-bootstrap-admin -o jsonpath='{.data.password}' | base64 -d)
> KC="kubectl -n $NS exec $POD -- /opt/keycloak/bin/kcadm.sh"
> $KC config credentials --server http://localhost:8080 --realm master --user "$USER" --password "$PASS"
> $KC create roles  -r platform -s name=argo-workflows-admin
> $KC create groups -r platform -s name=argo-workflows-admins
> $KC add-roles     -r platform --gname argo-workflows-admins --rolename argo-workflows-admin
> # let the role through microprofile-jwt (see "Role scope mapping" above)
> SID=$($KC get client-scopes -r platform --fields id,name | python3 -c 'import sys,json;print(next(s["id"] for s in json.load(sys.stdin) if s["name"]=="microprofile-jwt"))')
> $KC create client-scopes/$SID/scope-mappings/realm -r platform -b "[$($KC get roles/argo-workflows-admin -r platform --fields id,name)]"
> # then add users to the group (Admin Console → Users → Groups → Join group)
> ```

Verify:

```bash
kubectl -n keycloak get keycloakoidcclient argo-workflows
kubectl -n argo-workflows-system get secret argo-server-sso
kubectl -n argo-workflows-system get sa argo-workflows-sso-admin argo-workflows-sso-readonly
kubectl -n argo-workflows-system logs deploy/argo-workflows-server | grep -i sso   # "SSO enabled"
```

## Artifact repository (S3)

kind stores artifacts and archived logs in the platform-shared
[RustFS](../rustfs/README.md) over HTTPS (bucket `argo-workflows-artifacts`, CA
`caSecret: platform-ca-bundle`) with **STS web identity**, the kind analog of
Pod Identity, so there are no keys. Same values as dev/prod
(`useStaticCredentials: false`, `useSDKCreds: true`), plus the RustFS endpoint
and CA:

- ServiceAccounts `argo-workflows` (workflow pods: the `init`/`wait`
  executors load and save artifacts, read/write) and `argo-workflows-server`
  (the UI reads artifacts and archived logs, read-only) are opted in to the
  `rustfs-web-identity` admission policy, which injects the token and AWS SDK
  settings. Their grants are `sa:` lines in RustFS `iam.yaml`.
- A WorkflowTemplate that runs under **another** ServiceAccount gets no S3
  access until that ServiceAccount is opted in and granted too, just as with
  Pod Identity.
- Pods created before the policy existed have no injection; resubmit the
  workflow or restart `argo-workflows-server`.

See [AUTH.md §4.12](../../infrastructure/AUTH.md#412-workloads--object-storage--static-keys-vs-web-identity).
dev and prod store artifacts in S3 using **EKS Pod Identity** — no static keys:

```yaml
useStaticCredentials: false
artifactRepository:
  archiveLogs: false
  s3:
    bucket: archistrate-<env>-argo-workflows-artifacts
    endpoint: s3.amazonaws.com
    region: us-east-1
    insecure: false
    useSDKCreds: true            # AWS default credential chain → Pod Identity
    encryptionOptions:
      enableEncryption: true
```

Terraform ([`terraform/modules/platform`](../../infrastructure/terraform/modules/platform/main.tf))
creates the bucket (SSE, public access blocked) and two Pod Identity roles:

| ServiceAccount (ns `argo-workflows-system`) | Used by | S3 access |
| --- | --- | --- |
| `argo-workflows` | workflow pods (executor `wait`, artifact GC) | `Get/Put/DeleteObject`, `ListBucket` |
| `argo-workflows-server` | argo-server (UI artifact/log view) | `GetObject`, `ListBucket` |

The workflow SA name is pinned by `workflow.serviceAccount.name: argo-workflows`
so it matches `controller.workflowDefaults.spec.serviceAccountName` and the
Pod Identity association. Keep the bucket name in the values file in sync with
the Terraform `argo_workflows_artifacts_bucket` output (S3 names are global —
change `name_prefix` or the local if it collides).

## Access

```bash
# Argo Workflows UI/API via kgateway (after /etc/hosts + gateway are up)
#   → https://workflows.argo.kind.archistrate.dev/argo-workflows   ("/" redirects here)
#   → "LOGIN" via Keycloak (SSO) or paste a bearer token (client mode)

# Or port-forward directly (server on :2746)
kubectl -n argo-workflows-system port-forward svc/argo-workflows-server 2746:2746

# Inspect the archive database
kubectl -n argo-workflows-system port-forward svc/argo-workflows-db-rw 5432:5432
PGPASSWORD=$(kubectl -n argo-workflows-system get secret argo-workflows-db-app -o jsonpath='{.data.password}' | base64 -d) \
  psql "host=localhost sslmode=require dbname=argo_workflows user=argo_workflows"
```

The events controller runs as `argo-events-controller-manager`; the JetStream
bus runs as `EventBus/default`. Additional event workloads (EventSource/Sensor)
are added later as custom resources.

## CRD lifecycle

- **Argo Workflows** uses `crds.full=true`: the full CRDs are applied by a
  pre-install/pre-upgrade **hook `Job`** running the `argo-workflows-crdinstaller`
  image (server-side apply), not as ordinary templates. On upgrade, review the
  CRD diff and let the installer Job apply them — do **not** assume a normal Helm
  template sync upgrades these CRDs. See the upstream
  [CRD installer docs](https://argo-workflows.readthedocs.io/en/latest/crd-installer/).
- **Argo Events** renders its CRDs as normal templates (`crds.install: true`,
  `crds.keep: true`).

## Upgrade

1. Bump the chart `version` in
   [`infrastructure/registry.yaml`](../../infrastructure/registry.yaml)
   (`argo-workflows` and/or `argo-events`).
2. Re-vendor and review the diff:
   `scripts/staging/mirror-charts.sh argo-workflows argo-events`.
3. Bump the image `tag`s in
   [`images/argo-workflows/images.yaml`](../../infrastructure/images/argo-workflows/images.yaml)
   / [`images/argo-events/images.yaml`](../../infrastructure/images/argo-events/images.yaml)
   **and** the matching `tag`s in the values files together.
4. `scripts/staging/validate-helm.sh kind dev prod`.
5. Re-check the SSO/S3 overrides still render (Helm silently ignores renamed
   keys): `helm template argo-workflows infrastructure/charts/argo-workflows -n argo-workflows-system -f infrastructure/environments/dev/argo-workflows/argo-workflows-values.yaml | grep -A20 -E '^ +(sso|artifactRepository):'`.
6. Push/merge; `mirror-images.yml` mirrors the images and Argo CD reconciles the
   chart from `main`. For a Workflows CRD bump, confirm the installer `Job`
   completed.

## Related docs

- [`infrastructure/ADDING-A-PRODUCT.md`](../../infrastructure/ADDING-A-PRODUCT.md) — the onboarding playbook this product follows.
- [`platforms/postgres/README.md`](../postgres/README.md) — the CloudNativePG operator that reconciles this product's `Cluster`.
- [`infrastructure/bootstrap/README.md`](../../infrastructure/bootstrap/README.md) — the ApplicationSet bootstrap chart.
- [`platforms/argo-cd/README.md`](../argo-cd/README.md) — the namespace-scoped Argo CD RBAC model.
