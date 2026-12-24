# Identities — users, M2M clients, agents and MCP servers

How to (re)create the **identities** the platform's auth flows need: break-glass
accounts, seeded test users, your own SSO user, machine (M2M) clients, and
kagent agents / Agent Substrate actors. Companion to [AUTH.md](AUTH.md), which
explains *how* each product authenticates and authorizes. This page covers
*who* exists, where each identity comes from, and what you must recreate after
a cluster rebootstrap.

---

## 1. Identity inventory

| Identity | Kind | Lives in | Created by | Purpose |
| --- | --- | --- | --- | --- |
| `admin` (`keycloak-bootstrap-admin`) | human, break-glass | Keycloak **master** realm | Keycloak CR `spec.bootstrapAdmin` ([keycloak-instance.yaml](environments/kind/keycloak/manifests/keycloak-instance.yaml)); password from [db-secrets.yaml](environments/kind/keycloak/manifests/db-secrets.yaml) (kind) / AWS SM (dev/prod) | Administers Keycloak itself (console, `kcadm`). Cannot sign in to any app: apps trust only the `platform` realm. |
| `keycloak-operator` | machine | master realm | Keycloak CR `spec.bootstrapAdmin.service` | The operator's Admin API identity. |
| Per-product break-glass | human/machine | each product | the product's chart/manifests | Works when Keycloak is down: Argo CD local `admin`, Argo Workflows `client` mode (K8s token), Grafana local `admin`, OpenSearch internal `admin`, Polaris `root`, Substrate `substrate-admin` ServiceAccount, CNPG superusers. See [AUTH.md §1](AUTH.md#1-summary-table--every-component-that-does-auth). |
| `platform-admin` | human, **kind test user** | `platform` realm | realm import ([kind realm-import.yaml](environments/kind/keycloak/manifests/realm-import.yaml)) | One SSO identity that is admin in every product. Password `change-me-platform-admin`. |
| `limited-user` | human, **kind test user** | `platform` realm | realm import | Least privilege (only group `agentgateway-ui-users`). Use it to confirm that other products deny or downgrade access. Password `change-me-limited-user`. |
| Your own users | human | `platform` realm | **you**, with the untracked [local script](#5-the-local-identities-script) | Personal SSO accounts, never in Git. |
| Product clients (`agentregistry`, `argo-workflows`, `clickhouse`, `grafana`, `jaeger`, `kagent`, `rustfs`, `spark`, `kafka-app`, …) | machine / SSO client | `platform` realm | each product's `KeycloakOIDCClient` (Argo CD) | Registered applications. Service-account roles come from the annotation `platform.archistrate.dev/service-account-realm-roles` + [sync-keycloak-realm.sh](../scripts/bootstrap/sync-keycloak-realm.sh). |
| Your own M2M clients | machine | `platform` realm | Git (`KeycloakOIDCClient`) **or** the local script | Client-credentials identities for workloads or laptop tools. See §6. |
| kagent agents (Substrate actors) | workload | Agent Substrate | Substrate, automatically per actor | Actor JWTs (`sub=actor/<atespace>/<actor>`). No Keycloak identity. See §7. |
| MCP servers | workload | the product's namespace | nothing, by default | Usually **no identity of their own**: they forward the caller's token. A server whose backend can't validate tokens gets its own least-privilege credential. See §7.7. |
| Platform workloads | workload | Kubernetes / cert-manager / substrate | ServiceAccounts, pod certificates, cert-manager | SA JWTs, SPIFFE and mTLS identities. Nothing to bootstrap by hand. |
| Object-storage identities (kind) | workload | Kubernetes ServiceAccounts → RustFS STS | [rustfs iam.yaml](environments/kind/rustfs/manifests/iam.yaml) `sa:` grants + opt-in ([web-identity.yaml](environments/kind/rustfs/manifests/prereq/web-identity.yaml)) | A projected SA token (aud `rustfs-sts`, injected by a MutatingAdmissionPolicy) is exchanged for 1h S3 credentials (`AssumeRoleWithWebIdentity`), the kind analog of IRSA / Pod Identity. No keys; RustFS authorizes the token `sub`. Only exception with a static user: Polaris (needs `AssumeRole` to vend credentials). See [platforms/rustfs](../platforms/rustfs/README.md). |

**Why `platform-admin` and not one user per product?** Keycloak keeps **one
SSO session per realm** in your browser. After you sign in to any app, every
other app gets a token for the *same* user without a prompt, so per-product
users would mean logging out (or a private window) every time you switch. The
realm's model is one person = one user, with **groups** deciding what each
product allows (§3). To test a narrower view, use `limited-user` or a
user of your own in a private window.

---

## 2. What a rebootstrap recreates — and what it doesn't

| Identity content | Source of truth | On a fresh cluster | On an existing realm |
| --- | --- | --- | --- |
| Realm, `argocd` client, realm roles, groups, `microprofile-jwt` scope mappings | `environments/<env>/keycloak/manifests/realm-import.yaml` | realm import (automatic) | `scripts/bootstrap/sync-keycloak-realm.sh <env>` (additive) |
| kind test users (`platform-admin`, `limited-user`) | same file, `users:` | realm import | sync script (kind only, password set on create only) |
| Product clients | each product's `keycloak-client.yaml` | Keycloak operator, once Argo CD syncs the product | same |
| Service-account realm roles, device grant | client annotation / `loginFlows: [DEVICE]` | **sync script, once after the products sync** | sync script |
| Polaris realm + root principal | polaris bootstrap Job (`products/polaris/bootstrap-job`) | tracked Job: `kind-polaris-bootstrap` is Progressing until it completes, Degraded if it fails | re-runs when its spec changes; delete the Job to re-run |
| Polaris principals + principal roles | `environments/<env>/polaris/manifests/config/files/polaris.json` | polaris config Job (tracked: `kind-polaris-config` health = its result) | same (additive) |
| Kafka ACLs per product client | `KafkaUser` in the kafka tier ([kafka-user.yaml](environments/kind/kafka/manifests/cluster/kafka-user.yaml)) | Argo CD (`kind-kafka-cluster`) + Strimzi | same |
| Substrate access policies (`user:<sub>`) | **live state only** | **manual** (§7.3) | unchanged |
| Your personal users, personal M2M clients, their Polaris principals and KafkaUsers | **untracked** `scripts/local/identities.sh` | **re-run the script** | re-run (idempotent) |

> **`sub` changes when a user is recreated.** A token's `sub` is the Keycloak
> user id, which is a new UUID every time the user is created. Anything keyed
> by `sub` does not follow the user across a rebootstrap: Substrate access
> policies, and kagent sessions and history (the controller identifies users
> by `sub`). Username-keyed state (Polaris principals, group memberships) is
> recreated by name.

---

## 3. Human SSO: which group grants what

Yes: create a user, add them to a product's group, and they have SSO access to
that product. The **authorization code flow** is the same everywhere. Each
product only checks a different group or role in the token.

| Product (kind URL) | Add the user to group | Without the group | Extra step |
| --- | --- | --- | --- |
| Argo CD (`https://cd.argo.kind.archistrate.dev`, "LOG IN VIA KEYCLOAK") | `argocd-admins` (admin) or `argocd-viewers` (read-only) | signs in but sees **nothing** (`policy.default: ""`) | — |
| Argo Workflows (`https://workflows.argo.kind.archistrate.dev`) | `argo-workflows-admins` (admin) or `argo-workflows-viewers` (read-only) | **no access**: no SSO ServiceAccount matches, every request is denied | — |
| An approval gate in Argo Workflows (kind: `ex-08-approval-gate`, while the example is deployed) | `ex-08-approval-gate-approvers` | can't see or decide its requests | use a separate user: an `argo-workflows-admins` member loses the admin view while in this group. The UI's list doesn't show the requests; open the link in the notification |
| kagent (`https://kagent.kind.archistrate.dev`) | `kagent-users` | denied by oauth2-proxy | — |
| agentgateway UI (`https://agentgateway.kind.archistrate.dev`) | `agentgateway-ui-users` | denied by oauth2-proxy | — |
| OpenSearch Dashboards (`https://opensearch.kind.archistrate.dev`) | `opensearch-admins` (all access) or `opensearch-users` (read-only) | no OpenSearch role, so no data | — |
| Knowledge base (`rag-*`) through a user-token-passthrough agent or `/mcp/opensearch*` | `opensearch-rag-readers` (search), or `opensearch-admins` | agentgateway 403; the agent gets no tools | plus `kagent-users` to use kagent |
| Spark History Server (`https://spark.kind.archistrate.dev`) | `spark-users` or `lakehouse-admins` | denied by oauth2-proxy | — |
| Grafana (`https://grafana.kind.archistrate.dev`) | `grafana-admins` (server admin), `grafana-editors` (edit dashboards/alerts) or `grafana-viewers` (read-only) | login **refused** (`role_attribute_strict`) | — |
| ClickHouse, in Grafana (`https://grafana.kind.archistrate.dev`, organization `ClickHouse`) | `clickhouse-users` (query, own dashboards) or `clickhouse-admins` (also manage the organization). Both are read-only in ClickHouse | the organization isn't in the list, and a query is refused | switch organizations at the top left when you are also in a `grafana-*` group. Desktop SQL clients use a personal SQL user instead ([platforms/clickhouse §14](../platforms/clickhouse/README.md#14-desktop-sql-clients)) |
| Jaeger (`https://jaeger.kind.archistrate.dev`) | `jaeger-users` (read **all** traces — Jaeger has no per-trace RBAC) | denied by oauth2-proxy | — |
| Agent Registry (`https://agentregistry.kind.archistrate.dev`, `arctl`) | `agentregistry-users` (browse, read API, registry MCP) or `agentregistry-admins` (also publish, edit, delete) | denied by oauth2-proxy / agentgateway 403 | `arctl` token via `scripts/agentregistry/agentregistry-token.sh` (device flow) |
| RustFS console (`https://rustfs.kind.archistrate.dev`, kind only) | `rustfs-admins` (all buckets, IAM, config) · `rustfs-viewers` (list only, no object reads) | signs in, every request denied | — |
| Spark Connect (`spark-connect.kind.archistrate.dev`, gRPC) | `spark-users` or `lakehouse-admins` | `PERMISSION_DENIED` | token via `scripts/spark/spark-connect-token.sh` (device flow) |
| Polaris (`https://polaris.kind.archistrate.dev/api/...`) | `lakehouse-admins` (admin) or `spark-users` (reader) | 403 | **plus** a Polaris principal named after the username (`polaris.json` or `polaris_principal`) |
| Agent Substrate (`kubectl ate`) | — (no group mapping) | no access | access policy for `user:<sub>` (§7.3); token via `scripts/substrate/substrate-token.sh` |
| Kafka | — | — | no human access: Kafka principals are **clients** (§6) |
| Keycloak admin console | — | — | `platform` users can't administer Keycloak; use master `admin` |

**One group per product, not one "admin" group.** `argocd-admins` grants
admin in Argo CD only, and `argo-workflows-admins` grants admin in Argo
Workflows only. None of them gives access to Keycloak itself, which only the
master-realm `admin` administers. Separate groups let you grant one product
without the others (a Workflows operator who must not change Argo CD), and
each product's policy names its own group or role. `platform-admin` is
"admin everywhere" because it is a member of every admin group, not because a
global group exists. A convenience group such as `platform-admins` is possible
(give it the realm roles of every admin group, and add `g, platform-admins,
role:admin` to Argo CD's `policy.csv`, which matches group names), but it
becomes one more place that must be updated for every new product.

**Rules of thumb:**

- **Assign people to groups, never to roles directly.** Groups carry the realm
  roles (`realm-import.yaml` `groups[].realmRoles`). Argo CD reads group
  *names* through its client's group mapper; every other product reads realm
  *roles* from the `microprofile-jwt` `groups` claim.
- **Changes apply at the next login.** Tokens and oauth2-proxy cookies keep the
  old claims until they expire. Sign out of the app, or end the Keycloak
  session in the admin console (Users → Sessions).
- **Self-service.** Users change their password and enroll OTP at
  `https://iam.kind.archistrate.dev/realms/platform/account`. To force MFA for one user, add
  `-s 'requiredActions=["CONFIGURE_TOTP"]'` when creating them.
- **New product?** Add its admin group to the kind `platform-admin` user in
  `realm-import.yaml` and a row to the table above
  ([ADDING-A-PRODUCT.md](ADDING-A-PRODUCT.md)).

---

## 4. The manual `kcadm` snippet, explained

[platforms/keycloak/README.md](../platforms/keycloak/README.md) has a manual
fallback that creates a role, group and scope mapping, and older copies also
created a user. Line by line:

| Command | What it does |
| --- | --- |
| `USER=…` / `PASS=…` from Secret `keycloak-bootstrap-admin` | reads the **master-realm break-glass admin** credentials |
| `KC="kubectl -n keycloak exec keycloak-0 -- /opt/keycloak/bin/kcadm.sh"` | runs Keycloak's admin CLI **inside** the pod, so it reaches `http://localhost:8080` without TLS or an ingress |
| `$KC config credentials … --realm master` | logs `kcadm` in as that admin (token cached in a config file in the pod) |
| `create roles -s name=agentgateway-ui-viewer` | creates a **realm role**, which is what the app checks |
| `create groups -s name=agentgateway-ui-users` | creates the **group** people are put in |
| `add-roles --gname … --rolename …` | grants the role to every group member |
| `SID=$(… microprofile-jwt …)` + `create client-scopes/$SID/scope-mappings/realm` | puts the role into the `microprofile-jwt` scope. Operator-created clients have `fullScopeAllowed=false`, so without this mapping the role **never reaches the token's `groups` claim** and the app denies access |
| `create users …` + `set-password …` | creates the user and sets a non-temporary password |
| `UID_=…`, `GID=…`, `update users/$UID_/groups/$GID … -n` | looks up the ids and **joins the user to the group** (`-n`: no merge, a bare PUT) |

**Is it necessary?** No, not for roles and groups. They are already in
`realm-import.yaml`: a fresh realm gets them from the import, and an existing
realm gets them from `sync-keycloak-realm.sh`, which runs this same logic from
the file. The snippet only exists as a fallback. Users are the one thing you
still need to create, and only for identities that aren't seeded test users.

**Is it sufficient?** For a single user, mostly yes. As a reusable script, no:

- **Not idempotent.** A second run fails on `create` (`409 Conflict`), so it
  can't be the "re-run after every rebootstrap" script.
- **Fuzzy lookups.** `-q username=steve` is a *prefix/substring* search (it
  also matches `steve2`), and `groups -q search=…` likewise. Use
  `-q exact=true` and filter by exact name.
- **Hard-coded pod** `keycloak-0` and a `python3` dependency on the host.
- **It creates realm content** (roles, groups) that belongs in Git, so it can
  drift from `realm-import.yaml`.

The local script below fixes all of these and creates **only** users, M2M
clients and Polaris principals.

---

## 5. The local identities script

[scripts/local/identities.example.sh](../scripts/local/identities.example.sh)
is a tracked template. Your copy, `scripts/local/identities.sh`, is gitignored
(`scripts/local/*` except `*.example.sh`):

```bash
cp scripts/local/identities.example.sh scripts/local/identities.sh
$EDITOR scripts/local/identities.sh          # edit the DECLARATIONS block
scripts/local/identities.sh                  # kind; `dev` / `prod` with KUBECONFIG set
```

Declarations (each is idempotent and **additive**; nothing is ever deleted):

```bash
# human: user <username> <email> <first> <last> <password> <group>...
user jdoe jdoe@example.com Jane Doe "${JDOE_PASSWORD:?export JDOE_PASSWORD}" \
  argocd-admins argo-workflows-admins agentgateway-ui-users kagent-users \
  opensearch-admins lakehouse-admins

# machine: m2m_client <clientId> <secret> <realm-role>...
m2m_client rag-ingest "${RAG_INGEST_SECRET:?export RAG_INGEST_SECRET}" opensearch-rag-writer

# Polaris: polaris_principal <name> <principal-role>...
polaris_principal jdoe lakehouse-admin
polaris_principal service-account-rag-ingest lakehouse-reader

# Substrate: substrate_grant <username> <owner|viewer> [<atespace>]
substrate_grant jdoe owner

# Kafka: kafka_user <clientId> <topic|group>:<name>[*]:<Op>[,<Op>...]...
kafka_user rag-ingest topic:rag-documents:Write,Describe group:rag-ingest*:Read,Describe
```

| Behaviour | Detail |
| --- | --- |
| Users | created if missing (password set on create only; `RESET_PASSWORDS=1` resets existing users); email and name kept in sync; groups joined; prints the user's `sub` |
| M2M clients | confidential, **client credentials only** (no browser or password flow), `fullScopeAllowed=false` like operator clients, explicit secret (stable across rebootstraps, rotated by changing it), realm roles on `service-account-<clientId>`. Tagged `platform.archistrate.dev/managed-by=local-identities`; it **refuses** to modify a client it didn't create (product clients) |
| Polaris principals | created through the management API with the root credentials (`polaris-root-credentials`, or `POLARIS_ROOT_CLIENT_ID`/`_SECRET`). If `polaris.kind.archistrate.dev` doesn't resolve on your machine (remote kind host), run `kubectl -n polaris port-forward svc/polaris 18181:8181` and set `POLARIS_URL=http://127.0.0.1:18181` |
| Kafka users | ACL-only `KafkaUser` named after the client id (Kafka principal = token `azp`), labelled `app.kubernetes.io/managed-by=local-identities`, applied with `kubectl` and waited on until Ready. It has no Argo CD tracking, so `kind-kafka-cluster` neither shows nor prunes it. It **refuses** to modify a Git-managed KafkaUser. Topics stay central (a `KafkaTopic` in Git). External clients connect to `kafka-oauth.kind.archistrate.dev:443` (TLS passthrough; the `internal` listener only admits listed pods) |
| Substrate grants | `substrate_grant` resolves the user's `sub` and calls `scripts/substrate/grant-access.sh` (global or one atespace; idempotent) |
| Validation | fails fast if a group or role doesn't exist: run `sync-keycloak-realm.sh` first |
| Secrets | prefer a password manager or env vars (`"$(pass show …)"`, `"${VAR:?}"`) over inlining. Passwords are passed as `kcadm` arguments, so they are briefly visible in the Keycloak pod's process list |

Verified on the kind cluster (users, M2M clients, KafkaUsers) and against
Polaris 1.8.0: a second run reports no changes. User and client-credentials
tokens carry the expected `sub` and `groups`. A rotated secret invalidates the
old one. A client plus `kafka_user` produced and consumed through
`kafka-oauth.kind.archistrate.dev` with no other setup. The script refuses to touch the
`argocd` client and Git-managed KafkaUsers.

### After a rebootstrap, in order

1. `scripts/bootstrap/deploy-argo-cd.sh kind`, then wait until the keycloak
   tier and the products are synced (the realm import creates the realm,
   roles, groups and test users).
2. `scripts/bootstrap/sync-keycloak-realm.sh kind`: grants the product
   service-account roles and device grants (needed once the products' clients
   exist).
3. Check that `kind-polaris-bootstrap` and `kind-polaris-config` are
   **Healthy**, not Progressing or Degraded (`kubectl -n argocd get
   applications | grep polaris`), before you rely on `polaris_principal`.
4. `scripts/local/identities.sh`: your users, M2M clients, Polaris principals
   and KafkaUsers.
5. Substrate: your `substrate_grant` declarations re-grant your new `sub`
   (§7.3; needs `kubectl-ate`).

### Troubleshooting Polaris

| Symptom | Cause | Fix |
| --- | --- | --- |
| Every Polaris call (token endpoint included) returns HTTP 500 `relation "entities" does not exist` | the realm was never bootstrapped: `polaris_schema` exists (CNPG post-init SQL) but has no tables | `kubectl -n polaris delete job polaris-bootstrap`; self-heal re-creates and runs it (idempotent). Before the tracked-Job change, the bootstrap was a Sync hook in an app with no other resources, so auto-sync never ran it and the apps still showed Healthy |
| `kind-polaris-config` Degraded | `polaris-config` Job failed (Polaris unreachable or a bad payload) | `kubectl -n polaris logs job/polaris-config`, fix, then delete the Job to re-run |
| Polaris rejects a user or client | no principal with that `preferred_username`, or the `polaris-lakehouse-*` realm role is missing from the token | add it to `polaris.json` or use `polaris_principal`; check the group membership |

---

## 6. Machine-to-machine (client credentials) identities

An M2M identity is a **client**, not a user. It exchanges `client_id` and
`client_secret` for a token. Its principal in tokens is `azp=<clientId>` and
`preferred_username=service-account-<clientId>`, and its roles come from its
**service-account user**.

### 6.1 Git or local?

| Use | Where to declare the client | Why |
| --- | --- | --- |
| An in-cluster workload (anything Argo CD deploys) | **Git**: `KeycloakOIDCClient` in the product's `manifests/keycloak-client.yaml`, `loginFlows: [SERVICE_ACCOUNT]`, annotation `platform.archistrate.dev/service-account-realm-roles`, secret shared with the workload via ESO | It must exist on every rebootstrap without you. The workload and Keycloak read one secret. Follow [ADDING-A-PRODUCT.md](ADDING-A-PRODUCT.md) and [AUTH.md §9](AUTH.md#9-adding-a-product--auth-checklist). Example: `spark` ([keycloak-client.yaml](environments/kind/spark/manifests/keycloak-client.yaml)) |
| A laptop tool, notebook, CI job or external agent | **local script** `m2m_client` | Personal, not shared, recreated by re-running the script |

Avoid `DIRECT_GRANT` (username/password to token) for new clients. People on a
CLI should use a **public client with the device flow** (as
`scripts/spark/spark-connect-token.sh` and `scripts/substrate/substrate-token.sh`
do).

### 6.2 Getting a token

```bash
curl -sk https://iam.kind.archistrate.dev/realms/platform/protocol/openid-connect/token \
  -d grant_type=client_credentials -d client_id=rag-ingest \
  -d client_secret="$RAG_INGEST_SECRET" -d scope=microprofile-jwt | jq -r .access_token
```

Request `scope=microprofile-jwt` or the `groups` claim (the roles) is absent.

### 6.3 What each resource server needs besides the token

| Target | Needs | Where |
| --- | --- | --- |
| agentgateway East/West (`agentgateway:8080`) | any valid realm token; per-route CEL may require a role (e.g. `/mcp/opensearch*` needs `opensearch-rag-reader`/`-writer`/`opensearch-admin`) | realm role on the client |
| OpenSearch REST | `opensearch-rag-reader` / `opensearch-rag-writer` / `opensearch-agent-memory` / `opensearch-admin` | realm role (already mapped in `roles_mapping.yml`) |
| Polaris | principal `service-account-<clientId>` **and** a `polaris-lakehouse-*` realm role | `polaris.json` (Git) or `polaris_principal` + realm role |
| Kafka (`kafka-oauth.kind.archistrate.dev:443`, SASL/OAUTHBEARER) | a `KafkaUser` **named after the clientId** with its ACLs; the topic must exist | Git ([kafka-user.yaml](environments/kind/kafka/manifests/cluster/kafka-user.yaml)) for workload clients; `kafka_user` for personal clients. Product KafkaUsers are created at bootstrap by `kind-kafka-cluster` |
| kagent controller API | `kagent-user` | realm role |
| Agent Registry API (`agentgateway…:8080/agentregistry/v0`, `arctl`) | `agentregistry-user` for reads, `agentregistry-publisher` for any other method | realm role |

---

## 7. Agents: kagent and Agent Substrate

### 7.1 How an agent call is authenticated and authorized, end to end

There are **three identities** in a kagent conversation. Each hop
**authenticates** with one of them. The user's token additionally rides along
to the agent runtime (see below).

| Hop | Caller identity presented | Verified by | Authorization decided by |
| --- | --- | --- | --- |
| Browser → kagent UI / API | **the user**: Keycloak token (`sub`, `groups`) via oauth2-proxy | oauth2-proxy (login) and agentgateway (JWT, Strict) | `kagent-user` realm role (oauth2-proxy `allowed-group`, agentgateway CEL). All or nothing: kagent 1.0.0's controller permits every action to every authenticated user (`NoopAuthorizer`), apart from session ownership |
| kagent controller → Substrate API / router → agent runtime | **the kagent controller**: SPIFFE pod certificate (mTLS). The A2A request it sends also carries the **user's** bearer token and `X-User-Id` as metadata | ate-api-server, atenet-router (the controller's certificate only; Substrate does not inspect the user's token) | Substrate access policy: the controller is a **bootstrap owner**. It creates the atespaces and runs the actors for *all* users |
| Agent (actor) → model, MCP tools, kagent runtime API | **the agent itself**: Actor JWT `sub=actor/<atespace>/<actor>`, minted per actor and injected by Substrate's egress gateway | agentgateway (substrate issuer + audience), OpenSearch, and the kagent controller's runtime API (actor verifier against `actorJwtIssuer`) | the relying party (§7.4), keyed on the atespace today |

```mermaid
sequenceDiagram
  autonumber
  actor U as User (browser)
  participant P as kagent oauth2-proxy
  participant G as agentgateway
  participant C as kagent controller
  participant S as Substrate (API, egress gateway)
  participant A as Agent actor (sandbox)
  participant M as MCP server / OpenSearch
  U->>P: chat message (session cookie)
  P->>G: /api + user's Keycloak JWT
  G->>G: verify JWT, require kagent-user
  G->>C: forward (identity = user's sub)
  C->>C: session owned by the user's sub
  C->>S: mTLS as kagent-controller (SPIFFE): A2A message + user's Bearer token, X-User-Id
  S->>A: deliver to the session's actor (token passed through, not checked)
  A->>S: tool call (actorJwt server: placeholder credential)
  S->>S: egress allow-list, mint Actor JWT for THIS actor
  S->>M: Bearer Actor JWT (no user identity)
  M->>M: authorize actor/kagent/<actor>
  Note over A,M: tokenPassthrough server instead: the runtime sends the USER's token (user token passthrough, §7.6)
```

**What this means:**

- **The user's token reaches the agent runtime, but not the tools by default.**
  The controller records the user's `sub` as the session owner. On every
  user-initiated request it forwards the user's bearer token and `X-User-Id`
  to the runtime (the trusted-proxy authenticator's `UpstreamAuth` calls
  `ForwardCredential`). They travel as A2A metadata through Substrate's
  router, which authenticates the **controller** and does not use them.
  Tools on `actorJwt` servers (all of the platform's today) see only the
  Actor JWT. A `tokenPassthrough` server receives the user's token instead
  (user token passthrough, §7.6). agentgateway strips any `X-User-Id` / `X-Agent-Name` a browser
  sends, so the controller sets them itself.
- **Substrate does not decide what tools or data an agent may use.** It
  enforces the sandbox and the network: an actor can only reach the origins
  kagent compiled from its Agent spec (model, `RemoteMCPServer`s, the
  controller) plus explicit `EgressPolicy` grants, and Substrate injects the
  credentials for those origins. Tool and data decisions belong to the
  relying parties (agentgateway, OpenSearch, …), §7.4.
- **An agent has the same access no matter which user calls it.** Two facts
  combine here. The platform gates the whole kagent API on one realm role
  (`kagent-user`; [controller-gateway.yaml](environments/kind/kagent/manifests/controller-gateway.yaml)).
  kagent 1.0.0's open-source controller also authorizes users with its
  `NoopAuthorizer`, which permits every action, because `cmd/controller`
  passes no `Authorizer`. The only per-user rule is session ownership: a user
  sees only their own sessions, unless someone shares one. So every
  `kagent-user` can invoke every Agent, and the agent's tool calls carry the
  agent's identity, not the user's. Treat an agent's downstream access as
  available to **every** kagent user (the confused-deputy risk). For an
  agent that needs more access than every kagent user should have, use user
  token passthrough or a custom authorizer (§7.6).
  - A separate namespace (= atespace) only lets relying parties authorize
    that agent **differently from other agents** (§7.4). It does **not**
    restrict which users can invoke it.
- **Who called is traceable.** Every tool call carries a per-actor `sub`.
  kagent's `AgentIdentityService/ResolveAgentIdentity` maps an Actor JWT to
  its Agent and Session, and kagent stores each Session with its owner's user
  id. That is audit, not authorization.
- **Acting as the user (user token passthrough)** is supported by kagent
  1.0.0 (`RemoteMCPServer.spec.tokenPassthrough`) and verified on kind with
  the example agent `kagent/opensearch-obo-agent`. The tool receives the
  user's Keycloak token, so agentgateway and the data store authorize the
  **user** instead of the agent. This is identity propagation, not OAuth OBO
  (token exchange); see §7.6.

### 7.2 kagent agents (Substrate actors): nothing to bootstrap

**Don't create an M2M client for a kagent Agent.** kagent agents have **no
Keycloak identity** and need none. Every agent runs as a Substrate **actor**,
and Substrate mints that actor its own short-lived **Actor JWT**
(`iss=https://idp.ate-system.svc`, `sub=actor/<atespace>/<actor>`, audience
per consumer) and injects it at its egress gateway. The runtime never holds
that token, only a placeholder. (It does receive the calling user's token,
§7.1.) A Keycloak client secret given to an agent would be a long-lived
credential inside the sandbox, shared by every session of that agent, and
Substrate's egress gateway would not inject it. That is the pattern this
platform retired (`service-account-kagent`, see
[platforms/keycloak/README.md](../platforms/keycloak/README.md)). Also note
that clients don't join **groups**: the script grants a client's service
account **realm roles** directly.

The signing keys are generated in-cluster by the `substrate-bootstrap` Job on
every (re)bootstrap, and everything else is in Git:

- **Give an agent a tool:** reference a `RemoteMCPServer` with
  `spec.actorJwt {audiences, expirationSeconds}` in the Agent's `tools`. kagent
  compiles it into an egress grant for that server's origin, and Substrate
  injects the token.
- **A new downstream service** must trust Substrate's issuer (JWKS, see
  [AUTH.md §4.5](AUTH.md#45-kagent--mcp-tools--per-agent-actor-jwt--token-passthrough)),
  not Keycloak's.
- **People using kagent** need group `kagent-users` (§3). By default agents
  act as themselves (`actorJwt`). An agent acts as the user only for
  `tokenPassthrough` servers (§7.6, Pattern A).
- **An agent outside kagent** (laptop agent, CI job, external A2A peer) is a
  normal **M2M client** (§6). Create it with `m2m_client` and give it realm
  roles. §7.4 applies to it unchanged.

### 7.3 People on Agent Substrate (`kubectl ate`)

Substrate authenticates people with a Keycloak ID token (public client
`substrate`, device flow), but **authorizes in its own access policies by
individual `sub`**. There is no group mapping, so a Keycloak group grants
nothing. Access policies are live state, and a recreated user has a new
`sub`, so re-grant after every rebuild.

1. Install the CLI once: `scripts/prereqs/install-kubectl-ate.sh`
   (the version pinned in `images/substrate/images.yaml`).
2. Grant with the identities script (looks up the user's `sub`):
   `substrate_grant <username> owner|viewer [<atespace>]`, or directly:

   ```bash
   scripts/substrate/grant-access.sh <sub> owner            # global; -a <atespace>; --revoke
   ```

   It mints a 10-minute `substrate-admin` token into a private temp directory
   (removed on exit, nothing lands in the working tree), creates the policy if
   none exists, and otherwise adds the member (`metadata.uid`/`version` are
   kept as update preconditions).
3. Use it: `scripts/substrate/substrate-token.sh | kubectl ate --token-file=- get atespaces`.

Verified on kind: with `owner` the user lists atespaces. After `--revoke`,
Substrate answers `PermissionDenied … lacks "can_list_atespaces" on
"global:root"`, and re-running the identities script restores access.

`substrate-admin` is Substrate's break-glass owner. Use it only for grants like
this one. Details: [platforms/substrate/README.md §4](../platforms/substrate/README.md#4-authentication-and-authorization).

### 7.4 Authorizing agents and clients at the MCP, tool and data level

Keycloak and Substrate only establish **who** is calling. Authorization is
layered. Each layer narrows the previous one, and only the gateway and the
data layer are enforcement points:

| # | Layer | Controls | Keyed on | Where |
| --- | --- | --- | --- | --- |
| 1 | Agent definition (kagent) | which MCP servers and **which of their tools the model is offered** | the Agent | `Agent.spec.template.inline.tools[].mcp.tools` ([kagent-rag.yaml](environments/kind/opensearch/manifests/kagent-rag.yaml)) |
| 2 | Egress (Substrate) | which **origins** the sandbox can reach at all (default: none) | the Agent | origins compiled from the Agent's `RemoteMCPServer`s and `ModelConfig`, plus explicit `EgressPolicy` (`spec.egressPolicyRefs`) |
| 3 | Gateway route (agentgateway) | **which MCP server** a token may reach | token (`jwt.sub`, `jwt.groups`) | `AgentgatewayPolicy` `traffic.authorization` on the `HTTPRoute` ([agentgateway-mcp.yaml](environments/kind/opensearch/manifests/agentgateway-mcp.yaml)) |
| 4 | Gateway MCP (agentgateway) | **which tools** a token may list and call | token + `mcp.tool.name` | `AgentgatewayPolicy` `backend.mcp.authorization` on the `AgentgatewayBackend` |
| 5 | Data (resource server) | **which data** the tool can read or write | the same token, passed through | OpenSearch `roles_mapping.yml` + index, document- and field-level security; Polaris grants; Kafka ACLs |

**Layer 1 is not a security boundary.** An egress grant (layer 2) covers a
whole origin (all paths), and every MCP server here sits behind the same
agentgateway origin. A misbehaving runtime could call tools that its Agent
definition does not list. Use layer 1 to keep the model's tool list small, and
enforce with layers 3 to 5.

#### Tool-level rules (layer 4)

agentgateway evaluates `backend.mcp.authorization` per MCP item: `list_tools`
returns only the tools the rule allows, and `call_tool` for any other tool is
rejected. Tool names come from the MCP server (`tools/list`). A sketch for the
OpenSearch servers, allowing read-only tools for agents and RAG readers, and
everything for OpenSearch admins:

```yaml
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayPolicy
metadata:
  name: opensearch-mcp-tools
  namespace: opensearch
spec:
  targetRefs:
    - group: agentgateway.dev
      kind: AgentgatewayBackend
      name: opensearch-mcp
  backend:
    mcp:
      authorization:
        action: Allow
        policy:
          # Any matching expression allows the tool (OR).
          matchExpressions:
            - "'opensearch-admin' in jwt.groups"
            - "jwt.sub.startsWith('actor/kagent/') && mcp.tool.name in ['ListIndexTool', 'IndexMappingTool', 'CountTool', 'SearchIndexTool']"
            - "'opensearch-rag-reader' in jwt.groups && mcp.tool.name in ['ListIndexTool', 'IndexMappingTool', 'CountTool', 'SearchIndexTool']"
```

- **The backend is shared by both routes** (Keycloak `/mcp/opensearch` and
  actors `/mcp/actors/opensearch`), so one rule must cover both token types:
  Keycloak tokens carry roles in `jwt.groups`, actor tokens only a `sub`. Use
  `has(jwt.groups) && …` or put each audience on its own backend if the
  expressions grow.
- **Granularity for agents is the atespace today.** An actor's `sub` names
  the actor, not the Agent, and kagent places every Agent of a namespace in
  the atespace of the same name. To give two agents different tools now, put
  them in **different namespaces** and match
  `jwt.sub.startsWith('actor/<namespace>/')`. Per-Agent rules are a follow-up
  ([platforms/substrate/TODO.md](../platforms/substrate/TODO.md)).
- **For Keycloak principals** (people, M2M clients), add a realm role per
  capability (for example `opensearch-mcp-admin-tools`) to `realm-import.yaml`,
  scope-map it into `microprofile-jwt`, and match it in the CEL. Grant it to
  people through a group and to clients with `m2m_client`.
- `Allow` is the safe default: once one `Allow` rule exists, everything else is
  denied. Avoid `Deny` rules, because an evaluation error fails open.
- **Verified on kind** with a client holding only `opensearch-rag-reader` on
  `/mcp/opensearch`. Without the policy, `tools/list` returned all 15 tools,
  and `GetShardsTool` reached OpenSearch, which refused it (403, layer 5).
  With the policy, `tools/list` returned exactly `ListIndexTool`,
  `IndexMappingTool`, `SearchIndexTool` and `CountTool`. `GetShardsTool` was
  rejected by agentgateway (JSON-RPC `-32602 unknown resource`, HTTP 400), and
  `CountTool` still worked.
- **With actor tokens**, archistrate-workloads `examples/02-mcp-actor-jwt` checks
  layers 2 to 4 on every run. It calls the gateway from raw Substrate actors that
  ignore the Agent's tool list, because the model can't prove enforcement: it
  never calls a tool it isn't offered. kagent's runtime also gives every model a
  `bash` tool, so going around layer 1 takes one `curl`.

#### Data-level rules (layer 5): the strongest

Gateway rules see only the tool name and arguments, not what the tool will
touch. Wherever the data store can authorize the caller's own token, enforce
there:

- **OpenSearch** (in place today): the MCP servers forward the caller's token
  (`passthrough`), so OpenSearch authorizes every call as that caller. Limit an
  identity to indices with a role's `index_permissions` (e.g. `rag-*` only).
  Restrict documents with document-level security (`dls`, e.g. a `term` on a
  `tenant` field) and hide fields with field-level security (`fls`). Map the
  role to a realm role (Keycloak principals) or to `actor/<namespace>/*` users
  (agents) in `roles_mapping.yml`.
- **Postgres** (no MCP server on the platform yet): Postgres can't validate a
  JWT, so a Postgres MCP server connects with **its own** database login, and
  the database sees one user for every caller. Give that login least
  privilege (a read-only role on specific schemas or views, or row-level
  security with a fixed tenant), restrict its tools at layer 4, and run
  **one MCP server instance per trust level** (each with its own login)
  rather than one all-powerful server.
- **Polaris, Kafka**: the token's principal is authorized by Polaris grants
  and Kafka ACLs (§6.3).

#### Running scripts inside the agent

Code an agent runs (scripts packaged as Agent Skills in `skills`/`plugins`,
or a coding harness's shell) runs **inside the agent's own Substrate sandbox
(gVisor)**. Keycloak plays no part here. The sandbox decides what that code can
do:

- **Network:** only the origins granted at layer 2. Add an `EgressPolicy` (in
  Git, referenced from `spec.egressPolicyRefs`) for anything else, one exact
  origin at a time.
- **Credentials:** `EgressPolicy` `authentication` replaces a placeholder
  header at the gateway, so the script never sees the secret value. But a grant
  covers every path of the site: if one of them echoes request headers, the
  script can read the credential there. Give credentials only to sites without
  such a path. archistrate-workloads `examples/06-egress-and-secrets` tests this
  layer on every run: the credential arrives, the sandbox doesn't hold it, and no
  other site or IP address answers.
- **Data:** a script that calls an MCP server or API goes through layers 3 to 5
  with the actor's token, like any tool call.

### 7.5 Recipe: expose an MCP server with tool-level access

The OpenSearch tier is the reference implementation:
[agentgateway-mcp.yaml](environments/kind/opensearch/manifests/agentgateway-mcp.yaml)
(gateway objects) and
[kagent-rag.yaml](environments/kind/opensearch/manifests/kagent-rag.yaml)
(kagent objects). The agentregistry tier is a second, read-only example
(no token forwarded, tool allow-list pinned to the read tools):
[agentgateway.yaml](environments/kind/agentregistry/manifests/agentgateway.yaml)
and [kagent.yaml](environments/kind/agentregistry/manifests/kagent.yaml). Ship all of these from the **product's** tier, in every
environment (`environments/<env>/<product>/manifests/`):

| # | Object | Where | Purpose |
| --- | --- | --- | --- |
| 1 | `NetworkPolicy` | product namespace | the MCP server accepts traffic **only from the `agentgateway` namespace**, so nothing can bypass steps 3 to 5 |
| 2 | `AgentgatewayBackend` (`spec.mcp.targets[]`, `policies.auth.passthrough: {}`) | product namespace | the MCP server as an agentgateway backend. `passthrough` forwards the caller's token so the data store can authorize the caller (layer 5) |
| 3 | `HTTPRoute`(s) on Gateway `agentgateway/agentgateway` | product namespace | `/mcp/<name>` for Keycloak principals, `/mcp/actors/<name>` for kagent agents. Two routes, because each route's JWT policy trusts a different issuer, and MCP OAuth discovery (`jwtAuthentication.mcp`) allows exactly one provider |
| 4a | `AgentgatewayPolicy` `traffic.authorization` → Keycloak route | product namespace | who may reach the server: a realm role in `jwt.groups`. Authentication comes from the Gateway-wide `keycloak-jwt` policy |
| 4b | `AgentgatewayPolicy` `traffic.jwtAuthentication` + `traffic.authorization` → actor route | product namespace | replaces Keycloak with Substrate's issuer (`https://idp.ate-system.svc`, JWKS through an `AgentgatewayBackend` to `idp.ate-system.svc` trusting `substrate-ca-bundle`), audience = the server's name, CEL `jwt.sub.startsWith('actor/<namespace>/')` |
| 5 | `AgentgatewayPolicy` `backend.mcp.authorization` → the `AgentgatewayBackend` | product namespace | **which tools** each identity may list and call (§7.4) |
| 6 | Realm role(s) + `microprofile-jwt` scope mapping (+ group) | every env's `realm-import.yaml` | the roles steps 4a and 5 check. Apply to live realms with `sync-keycloak-realm.sh` |
| 7 | `RemoteMCPServer` (`url: …/mcp/actors/<name>`, `actorJwt.audiences: [<name>]`) | `kagent` namespace (or the agent's namespace) | the agent-facing server. The audience must equal step 4b's |
| 8 | `Agent` `spec.template.inline.tools[].mcp` (`server` + `tools` list) | same namespace | which tools the model is offered (layer 1). Keep it a subset of step 5 |
| 9 | Data-store mapping (e.g. OpenSearch `roles_mapping.yml`) | product tier | maps the realm role and/or `actor/<namespace>/*` to least-privilege data roles |

People and M2M clients get the role from step 6 through a group or
`m2m_client`. Agents need nothing in Keycloak.

**Verify** each identity sees only its tools. Port-forward the gateway
(`kubectl -n agentgateway port-forward svc/agentgateway 18080:8080`), get a
token (§6.2), and list the tools:

```bash
U=http://127.0.0.1:18080/mcp/<name>
H=(-H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream')
SID=$(curl -s -D - -o /dev/null "${H[@]}" $U -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}' \
  | awk -F': ' 'tolower($1)=="mcp-session-id"{print $2}' | tr -d '\r')
curl -s "${H[@]}" -H "Mcp-Session-Id: $SID" $U -d '{"jsonrpc":"2.0","method":"notifications/initialized"}' >/dev/null
curl -s "${H[@]}" -H "Mcp-Session-Id: $SID" $U -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | sed -n 's/^data: //p' | jq '[.result.tools[].name]'
```

A tool outside the allow-list is missing from `tools/list`, and calling it
returns JSON-RPC `-32602 unknown resource`. A token without the route's role
gets HTTP 403 before MCP is involved, and a Keycloak token on an actor route
gets HTTP 401 (wrong issuer). Both verified on kind with `limited-user`.

### 7.6 Per-user access to agents and tools, in practice

Four different questions, each with its own mechanism (kagent 1.0.0, verified
in its source):

| Question | Mechanism | Status here |
| --- | --- | --- |
| Who may use kagent at all? | group `kagent-users` (oauth2-proxy + agentgateway CEL) | in place |
| Which tools and data may an **agent** use, whoever calls it? | Actor JWT + agentgateway route and tool policies per atespace, data-store roles (§7.4, §7.5) | in place (per namespace) |
| Which tools and data may a **user** reach through an agent? | **User token passthrough**: `RemoteMCPServer.spec.tokenPassthrough`, so the tool receives the user's token, plus agentgateway policies on `jwt.groups` and data-store roles | verified on kind: example `kagent/opensearch-obo-agent` (Pattern A) |
| Which **agents** may a user see and start? | kagent's pluggable `Authorizer` (design EP-1270): `list`/`get Agent` and `create Session` are checked with the Agent's namespace and name | the stock controller uses `NoopAuthorizer`, so this needs a custom build (Pattern B) or one kagent install per audience |
| Which agent may a **machine** start? | A platform-owned agentgateway route to that Agent's A2A path, which admits one Keycloak client (`jwt.azp`) and limits its rate. The client has no `kagent-user` | in place on kind ([kagent README](../platforms/kagent/README.md#machine-callers-one-agent-one-client)) |

**Not possible at the gateway for people.** Per-agent rules can't go on the kagent API
route. The UI uses gRPC/Connect, `SessionService/CreateSession` carries the
Agent in the request body, and follow-up messages name only the Session. So
an agentgateway CEL rule can't tell which Agent a request is for. Machine callers
use the A2A endpoint instead, whose path names the Agent.

#### Pattern A: one agent, each user's own permissions (user token passthrough)

The agent forwards the **caller's** Keycloak token to the MCP server. Tool and
data authorization then follow the user's groups, and the same agent gives a
`limited-user` fewer tools and less data than a `platform-admin`.

1. **RemoteMCPServer** on the Keycloak route, with passthrough. Disable
   controller discovery, because the controller has no caller token
   (`kubectl apply --dry-run=server` accepts this on kind):

   ```yaml
   apiVersion: api.kagent.dev/v1alpha3
   kind: RemoteMCPServer
   metadata:
     name: opensearch-obo
     namespace: kagent
     labels:
       kagent.dev/discovery: disabled
   spec:
     description: OpenSearch MCP as the calling user (token passthrough)
     url: http://agentgateway.agentgateway.svc.cluster.local:8080/mcp/opensearch
     protocol: STREAMABLE_HTTP
     tokenPassthrough: true
   ```

2. **Agent** using the `kagent` Harness (the Go runtime; the Claude and Codex
   harnesses reject passthrough). List the tools in `tools[].mcp.tools` as
   usual.
3. **agentgateway**: the existing route policy (`opensearch-mcp-access`)
   requires an OpenSearch realm role. Add a `backend.mcp.authorization`
   policy whose rules key on `jwt.groups` (§7.4), one realm role per
   capability.
4. **Keycloak**: the capability roles and their groups in `realm-import.yaml`
   (§7.5 step 6). Users get access through groups, as for any product. List each
   role under `scopeMappings` (`microprofile-jwt`) too: operator-created clients,
   `kagent` among them, have `fullScopeAllowed=false`, so an unmapped role never
   reaches `jwt.groups` and everyone gets a 403.
5. **Data store**: OpenSearch already maps realm roles in `roles_mapping.yml`.
   Add index-, document- or field-level security per role as needed.

Caveats (from kagent's credential-injection design and source):

- **The user's token is inside the sandbox.** The runtime receives it with
  every request in any case (§7.1). With passthrough the runtime also
  *uses* it, so a prompt-injected agent could call anything that accepts that
  token until it expires (Keycloak default: 5 minutes). Keep token lifetimes
  short, and set `audiences` on agentgateway's Keycloak JWT policy (a known
  gap, [AUTH.md §7](AUTH.md#7-known-gaps--hardening-backlog)). kagent can keep the token out
  of runtimes ("gateway token passthrough"), but only in an embedding program
  that registers `EgressPolicyCompilers`, not in the stock controller.
- **No caller token, no tools.** Requests without one fail rather than
  connecting anonymously. Tools are discovered on first use, so they don't
  appear in the UI's tool picker.
- **Token freshness.** The forwarded token is the one on the user's request
  (oauth2-proxy refreshes it every 4 minutes). A single turn that outlives the
  token gets 401s.
- **One origin, one credential mode.** kagent rejects an agent whose
  passthrough server shares an origin with a server that didn't opt in. All
  of the platform's MCP servers sit on `agentgateway:8080`, so a passthrough agent
  can't also use the `actorJwt` servers (`/mcp/actors/*`) unless those are
  published on a different origin.
- **One MCP session per server** in the runtime. Its SSE stream and teardown
  carry the token of the caller that opened it. Every `call_tool` is still
  authorized with the current request's token.

**Verified on kind** with the example agent `kagent/opensearch-obo-agent`
(servers `opensearch-obo` and `opensearch-ml-obo`,
[kagent-rag.yaml](environments/kind/opensearch/manifests/kagent-rag.yaml)).
The same question went to the same agent as three users:

| User (groups) | agentgateway (`/mcp/opensearch`, `/mcp/opensearch-ml`) | Agent's answer |
| --- | --- | --- |
| `platform-admin` (`opensearch-admins`, `kagent-users`) | 200, `jwt.sub` = the user | cited answer from `RagSemanticSearch` |
| reader (`kagent-users`, `opensearch-rag-readers`) | 200 | cited answer |
| no access (`kagent-users` only) | **403** on both routes | "can't access the knowledge base from your account" |

**A copyable example of the whole pattern**: archistrate-workloads
`examples/03-per-user-tools`. It has its own MCP server in its own agent namespace,
one realm role per capability, a route policy and tool rules on `jwt.groups`, and
two throwaway users. Its server gets the verified user in two headers and never
the token. `verify.sh` repeats the checks without the model, with each user's own
token.

**From outside the cluster**, archistrate-workloads `examples/05-edge-exposure`
publishes one Agent and one MCP server on the edge gateway. Its users need only the
example's realm role, not `kagent-user`, and their tokens an audience of their own
([kagent README](../platforms/kagent/README.md#agents-that-people-reach-from-outside)).

#### User token passthrough is not OAuth OBO

In the OAuth sense, **on-behalf-of (OBO)** means a middle tier **exchanges**
the incoming user token at the identity provider for a **new** token for the
downstream service (RFC 8693 token exchange; Microsoft's "OBO flow"). Pattern A
does something simpler: it **forwards the same token**.

| | User token passthrough (Pattern A, today) | OAuth OBO / token exchange |
| --- | --- | --- |
| Mechanism | the runtime forwards the incoming token unchanged (`tokenPassthrough`) | the middle tier trades it at Keycloak for a new token |
| Audience | unchanged: `aud=kagent` (issued for the kagent UI) | the downstream service, e.g. `aud=opensearch` |
| Scope | everything the user's token carries (all `groups`) | narrowed to what the downstream service needs |
| Who is calling | the downstream sees only the user | the user as `sub`, the calling service as actor (`act` claim) |
| Downstream check | must accept a token issued for **another** audience | can require `aud` = itself |
| Leaked token | usable wherever it's accepted, until it expires | usable only at that one downstream service |

**Why passthrough works here, and the risk.** It works only because neither
hop checks the audience: agentgateway's Keycloak JWT policy has `audiences`
unset ([AUTH.md §7](AUTH.md#7-known-gaps--hardening-backlog)), and OpenSearch's
`openid_keycloak_auth_domain` checks issuer and signature, not audience. A token
the browser obtained for kagent is therefore accepted by agentgateway and
OpenSearch, and so is a stolen copy.

**Hardening path to true OBO (not implemented):**

1. **Keycloak**: enable standard token exchange on a confidential client that
   performs the exchange, and define the downstream audience (for example a
   client `opensearch`). The exchange is a token request with
   `grant_type=urn:ietf:params:oauth:grant-type:token-exchange`,
   `subject_token=<user token>` and `audience=opensearch`. Check the Keycloak
   26.7 token-exchange documentation for the client and audience rules.
2. **Something in the chain must exchange.** kagent 1.0.0's runtime only
   passes tokens through. Candidates: agentgateway backend auth on the MCP
   route (only if the deployed agentgateway version supports token exchange),
   the MCP server, or kagent's "gateway token passthrough" hook in a custom
   embedding program, which could exchange at Substrate's egress gateway so
   the sandbox never sees the user's token.
3. **Then require the audience downstream**: `audiences: [opensearch]` on the
   agentgateway route policy and a required audience in OpenSearch's Keycloak
   auth domain. Forwarded `aud=kagent` tokens are then rejected; only exchanged
   tokens work.

The user-visible result (per-user tools and data) is the same either way.
Token exchange adds audience isolation, narrower scope and an auditable
delegation chain. The example's resource names (`opensearch-obo-agent`,
`opensearch-obo`, `opensearch-ml-obo`) predate this distinction; they use
passthrough.

#### Set up per-user access for people

1. **Grant the data role through a group.** For the knowledge base that's
   `opensearch-rag-readers` (realm role `opensearch-rag-reader`), plus
   `kagent-users` to use kagent at all. Declare it in the local identities
   script:
   `user alice alice@example.com Alice A "$PW" kagent-users opensearch-rag-readers`.
   Writers get `opensearch-rag-writer`, admins `opensearch-admins`.
2. **Reuse or copy the example agent** (`opensearch-obo-agent`). For another
   MCP server, repeat the five steps above: a passthrough `RemoteMCPServer`
   on that server's Keycloak route, the route policy, an optional tool
   policy on `jwt.groups`, realm roles + groups, data-store mapping.
3. **Test as each kind of user** before relying on it:

   ```bash
   AGENT_USER_PASSWORD=... scripts/kagent/invoke-agent-as.sh kagent/opensearch-obo-agent alice "What do we know about X?"
   ```

   The script signs the user in through the `kagent` client (the same token
   the browser path forwards), port-forwards `kagent-controller`, sends one
   A2A `SendMessage`, and prints the reply. Check agentgateway's log for the
   user's `jwt.sub` and status on the MCP route:
   `kubectl -n agentgateway logs deploy/agentgateway | grep 'http.path=/mcp/opensearch'`.

#### Pattern B: different agents for different users

Give each audience its own agents in its own namespace (= atespace), and
authorize each namespace's actors at agentgateway (§7.4, e.g. a read-only
toolset for `actor/kb-readers/*`, write tools for `actor/kb-writers/*`). This
separates what the agents can do. Restricting **who can start** each agent then
needs one of:

- **A custom kagent `Authorizer`** (the supported extension point). The
  user's JWT claims, including `groups`, arrive in `auth.Principal.Claims`.
  The controller checks `Agent` (list, get, create, update, delete with
  namespace and name) and, when creating a Session, `create Session` with the
  target Agent's namespace plus `get Agent`. Revoking access blocks new
  conversations, not existing ones. A sketch that grants Agents by namespace
  from realm roles named `kagent-ns-<namespace>` (not compiled; a real
  authorizer must also decide AgentTemplate, ModelConfig, Harness, … instead
  of allowing them):

  ```go
  type nsAuthorizer struct{}

  func allowedNS(p auth.Principal) []string {
      var ns []string
      groups, _ := p.Claims["groups"].([]any)
      for _, g := range groups {
          if s, ok := g.(string); ok && strings.HasPrefix(s, "kagent-ns-") {
              ns = append(ns, strings.TrimPrefix(s, "kagent-ns-"))
          }
      }
      return ns
  }

  func (nsAuthorizer) Check(_ context.Context, p auth.Principal, _ auth.Verb, r auth.Resource) error {
      switch r.Type {
      case "Agent":
          if slices.Contains(allowedNS(p), r.Namespace) {
              return nil
          }
          return fmt.Errorf("agent %s/%s not permitted", r.Namespace, r.Name)
      case "Session": // create carries the target Agent's namespace; others an ID
          if r.Namespace == "" || slices.Contains(allowedNS(p), r.Namespace) {
              return nil
          }
          return fmt.Errorf("sessions in %s not permitted", r.Namespace)
      }
      return nil
  }

  func (nsAuthorizer) Scope(_ context.Context, p auth.Principal, _ auth.Verb, t string) (authorization.AuthorizationScope, error) {
      if t != "Agent" {
          return authorization.AuthorizationScope{Kind: authorization.ScopeAll}, nil
      }
      ns := allowedNS(p)
      if len(ns) == 0 {
          return authorization.AuthorizationScope{Kind: authorization.ScopeNone}, nil
      }
      return authorization.AuthorizationScope{Kind: authorization.ScopeAnyOf, AnyOf: []authorization.ScopeClause{{
          All: []authorization.ScopePredicate{{Attribute: authorization.AttributeNamespace, Operator: authorization.ScopeIn, Values: ns}},
      }}}, nil
  }
  ```

  Wiring it means building your own controller image. `cmd/controller` calls
  `app.Run(ctx, cfg, app.Options{Authenticator: …})`, and its authenticator
  lives in an `internal` package, so either patch that `main.go` to also pass
  `Authorizer: nsAuthorizer{}` (fork), or write an embedding program with its
  own trusted-proxy authenticator against the public `go/core/pkg/auth` API.
  Then mirror the image and override `controller.image` in the kagent values.
- **One kagent installation per audience.** Each has its own oauth2-proxy
  `allowed-group`, Keycloak client, namespaces and database. It is strong
  isolation with no code, but it is a whole second product instance.

#### What to do now

1. Keep every **actor-identity** agent limited to what all `kagent-users`
   may do (shared knowledge bases, read-only tools), as today.
2. For user-specific or sensitive data, build **user-token-passthrough
   agents** (Pattern A), so access follows each user's own groups. Plan the
   token-exchange hardening before using them for anything sensitive.
3. If users must not even **see** some agents, choose between a custom
   `Authorizer` and a separate kagent installation (Pattern B).

### 7.7 MCP server identities

An MCP server sits between two identities: the **caller** (agent, user or M2M
client, authorized at agentgateway, §7.4) and the **backend** it calls. Give
it an identity of its own only when the backend can't authorize the caller.

| Backend | MCP server identity | How | Example |
| --- | --- | --- | --- |
| Validates the caller's JWT (OpenSearch; Polaris; any Keycloak-protected API) | **none**: forward the caller's token | agentgateway backend auth `passthrough: {}`; the server forwards the `Authorization` header. Pin the backend endpoint, so a caller can't redirect its token elsewhere | `opensearch-mcp-server` (`OPENSEARCH_HEADER_AUTH`, `OPENSEARCH_DYNAMIC_CONNECTION=false`, [mcp-server.yaml](environments/kind/opensearch/manifests/mcp-server.yaml)); ML Commons MCP inside OpenSearch |
| Can't validate a JWT (Postgres, SaaS API with a key) | **own credential**, least privilege, one server instance per trust level | Postgres: a CNPG/ESO login with a read-only role or row-level security. SaaS: the key from ESO. Tool access is then decided **only** at agentgateway (layer 4) | none on the platform yet (§7.4, Postgres) |
| Accepts workload identities (OpenSearch REST) | **Kubernetes ServiceAccount JWT** or **mTLS client certificate**, instead of a password | projected SA token with audience `opensearch`, or a cert-manager certificate from `platform-internal-ca`, mapped in `roles_mapping.yml` | [AUTH.md §4.4](AUTH.md#44-opensearch-rest--one-resource-server-five-identities) |
| Keycloak-protected API called **as the server itself** | **M2M client in Git** (`KeycloakOIDCClient`, `SERVICE_ACCOUNT`, secret via ESO) | §6.1. Never the local script: the workload must survive a rebootstrap without you | `spark` client |

Registering a server for kagent agents (`RemoteMCPServer`), choose exactly one
caller credential:

| Field | Tool sees | Use for |
| --- | --- | --- |
| `actorJwt` | the **agent** (Actor JWT, injected by Substrate) | platform MCP servers behind `/mcp/actors/*` (default) |
| `tokenPassthrough: true` | the **calling user** (their Keycloak token) | per-user access, §7.6 Pattern A |
| `headersFrom` with a Secret | a **static credential**, injected by Substrate's egress gateway (the runtime gets a placeholder) | third-party MCP servers that only take an API key |

In every case, give the server a NetworkPolicy that admits only the
`agentgateway` namespace, so the gateway's route and tool policies can't be
bypassed (§7.5, step 1).

---

## 8. dev / prod

- **No seeded users.** The dev/prod realm imports contain no `users:`. Federate
  the corporate IdP (identity brokering or LDAP federation, see
  [AUTH.md §0.1](AUTH.md#where-a-domain-controller-or-corporate-idp-would-plug-in))
  and map its groups to the same realm groups. The products don't change.
- **Break-glass** passwords come from AWS Secrets Manager (`archistrate-<env>/<product>`)
  through ESO, never from Git.
- **The local script works** (`scripts/local/identities.sh dev` with
  `KUBECONFIG`), but treat it as an emergency or bootstrap tool there. Workload
  M2M clients belong in Git with their secrets in AWS SM.

---

## 9. Further reading

| Topic | Where |
| --- | --- |
| How every component authenticates and authorizes; known gaps | [AUTH.md](AUTH.md) (summary §1; kagent §3.3–§3.4; agent → MCP §4.5; OpenSearch identities §4.4; gaps §7) |
| kagent SSO, actor JWTs, users vs agents vs tools (Patterns A and B) | [platforms/kagent/README.md](../platforms/kagent/README.md#users-agents-and-tools-who-may-do-what) |
| Substrate auth, actor JWTs, access policies, egress least privilege | [platforms/substrate/README.md §4](../platforms/substrate/README.md#4-authentication-and-authorization), [TODO.md](../platforms/substrate/TODO.md) |
| OpenSearch roles, MCP servers, end-user identity roadmap | [platforms/opensearch/README.md](../platforms/opensearch/README.md) |
| Keycloak realm, product clients, realm sync | [platforms/keycloak/README.md](../platforms/keycloak/README.md) |
| Polaris principals and catalog roles | [platforms/polaris/README.md](../platforms/polaris/README.md) |
| Argo Workflows SSO | [platforms/argo-workflows/README.md](../platforms/argo-workflows/README.md) |
| Adding a product (clients, roles, MCP routes) | [ADDING-A-PRODUCT.md](ADDING-A-PRODUCT.md) |
