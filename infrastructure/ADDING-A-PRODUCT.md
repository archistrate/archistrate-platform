# Adding a new product — agent playbook

Mechanical, copy-paste guide for adding a new **product** (platform) to this
infrastructure monorepo and wiring it into **Argo CD**. Written so a small/cheap
model can execute it end-to-end. Follow the steps in order; each step lists the
exact file, a template, and the gotchas.

**Concrete examples already in the repo** (copy their shape):
- `external-secrets` — simplest: one chart, one component.
- `postgres` — the shared CloudNativePG **operator only** (cluster-wide); app-owned clusters live in each app's own namespace.
- `argo-cd` — single chart, self-managed, namespace-scoped RBAC, gateway route.
- `keycloak` — **operator with NO Helm chart** (vendored raw manifest), a
  dedicated CNPG database, a **scoped tenant AppProject**, and Argo CD OIDC SSO.
  See [platforms/keycloak/README.md](../platforms/keycloak/README.md).
- `agentgateway` — **two OCI charts** (a CRDs chart + a controller chart, like
  kagent) whose controller **provisions a data-plane proxy** whose image must be
  pinned in the values file. Reuses the shared Gateway API CRDs installed
  out-of-band by the kgateway bootstrap, and validates Keycloak JWTs at the
  East/West gateway. See "Controller-provisioned data-plane images" and
  "Reusing shared Gateway API CRDs" below.
- `argo-workflows` — a product with **UI SSO** through a product-owned Keycloak
  client (ESO-fed secret shared with the in-cluster server, realm-role based
  authorization) and, in dev/prod, an **S3 artifact repository via EKS Pod
  Identity**. See [platforms/argo-workflows/README.md](../platforms/argo-workflows/README.md).
- `cert-manager` — a **platform service** product (cert-manager + trust-manager)
  other products consume: one `ClusterIssuer` (`platform-internal-ca`) and one
  CA bundle (`platform-ca-bundle`). See "Certificates and trust" below and
  [platforms/cert-manager/README.md](../platforms/cert-manager/README.md).
- `opensearch` — the **hybrid** data-plane model (shared cluster-wide operator +
  a platform-shared cluster; apps may own their own cluster with the same
  chart), **platform-built images**, cert-manager-issued TLS, four authn modes
  (Keycloak SSO/JWT, Kubernetes SA JWT, mTLS), and **REST config-as-code** via
  an idempotent Sync-hook Job. See
  [platforms/opensearch/README.md](../platforms/opensearch/README.md).
- `spark` — a **job-running operator** (Apache Spark K8s Operator) whose
  workloads are mostly **ephemeral** and submitted by **another product** (Argo
  Workflows), not by GitOps: the tier ships a reusable `spark-submit`
  WorkflowTemplate + platform defaults **into** `argo-workflows-system`, a
  platform-BUILT runtime image (lakehouse jars baked in), an oauth2-proxy-fronted
  History Server, a long-running SparkApplication (Spark Connect) behind a
  kgateway-enforced Keycloak JWT, and optional last-wave integrations (Kafka,
  monitoring). See [platforms/spark/README.md](../platforms/spark/README.md) and
  "Patterns from the Spark / Polaris onboarding" below.
- `polaris` — a **service with no operator** (Iceberg REST catalog): app-owned
  CNPG database, an admin-tool **bootstrap Sync-hook Job** before the server, an
  idempotent management-API **config Job** after it (catalogs, principals,
  grants — CENTRAL like Kafka users), mixed auth (root + Keycloak JWT). See
  [platforms/polaris/README.md](../platforms/polaris/README.md).

- `substrate` — **Agent Substrate**, a shared runtime other products consume
  (kagent 1.0 runs every Agent on it): four charts of one release delivered in
  the upstream **version-skew order**, per-cluster key material created by an
  in-cluster **bootstrap Sync-hook Job** running the upstream CLI, an app-owned
  CNPG database with **owner/read-write role identities**, a product that
  installs a **default-deny** policy in its own namespace, actor images pulled
  by a **non-kubelet** node agent, a Kubernetes **version floor**, and a
  kind-only S3 stand-in (RustFS). See "Patterns from the Agent Substrate
  onboarding" below and [platforms/substrate/README.md](../platforms/substrate/README.md).

- `monitoring` — **one chart, two releases** (kube-prometheus-stack rendered
  as `prometheus-operator` in `monitoring-system` and `kube-prometheus-stack`
  in `monitoring`), an operator admission webhook whose TLS comes from
  cert-manager instead of the chart's certgen hook Jobs, **native OIDC UI SSO**
  with strict realm-role mapping (Grafana `auth.generic_oauth`), an app-owned
  CNPG database reached over TLS `verify-full`, and a tier that **replaces a
  managed cloud service** on EKS (Terraform switches for AMP/AMG). Other tiers
  consume its CRDs and `release: kube-prometheus-stack` selector. See
  [platforms/monitoring/README.md](../platforms/monitoring/README.md).
  **Monitoring is optional**: a product's ServiceMonitor/PodMonitor must render
  only when `.Capabilities.APIVersions.Has "monitoring.coreos.com/v1/<Kind>"`
  (most upstream charts already guard this; for raw monitors use a small chart
  like `products/spark/monitoring/podmonitors`), never as raw manifests that
  fail to sync without the monitoring tier.

- `clickhouse` — a **hybrid** product on an **alpha operator**: explicit watch list, overrides of its generated
  configuration with a check script that proves them after every upgrade, access control as SQL in Git, native
  **backups with a restore drill**, a Grafana **organization** for SSO, and grants for application namespaces
  (ADR 0010). See [platforms/clickhouse/README.md](../platforms/clickhouse/README.md).
- `jaeger` — **distributed tracing**, a service with no operator (single
  `jaeger` namespace) whose **one chart is rendered twice** (collector +
  query; a chart patch makes the ConfigMap names release-scoped), storing in the
  **platform-shared OpenSearch** with two least-privilege **mTLS identities**,
  an oauth2-proxy-fronted UI with a single opt-in realm role, and **product-owned
  integrations shipped into other tiers' namespaces** (AgentgatewayPolicy in
  `agentgateway`, an edge `ListenerPolicy` in the out-of-band `kgateway-system`
  behind a resource-scoped Argo CD Role, a NetworkPolicy in `monitoring`). See
  "Patterns from the Jaeger onboarding" below and
  [platforms/jaeger/README.md](../platforms/jaeger/README.md).

- `agentregistry` — **Agent Registry**, a service with **no authentication
  at all** (UI + REST API + read-only MCP server): Keycloak is enforced in
  front of it by oauth2-proxy (UI) and agentgateway (per-HTTP-method realm
  roles on the API, Keycloak or Substrate actor JWTs on MCP), NetworkPolicies
  make those the only way in, an app-owned CNPG database replaces the chart's
  bundled Postgres, and an upstream integration aimed at an API kagent 1.0 no
  longer serves is switched off (no RBAC, no SA token) instead of granted. See
  "Patterns from the Agent Registry onboarding" below and
  [platforms/agentregistry/README.md](../platforms/agentregistry/README.md).

Related docs: [AUTH.md](AUTH.md) (authentication/authorization across all
products — update it when you add one), [bootstrap/README.md](bootstrap/README.md) (the ApplicationSet
bootstrap chart — PRIMARY path), [UPGRADING.md](UPGRADING.md)
(canonical chart/image upgrade DevOps process), [platforms/postgres/docs/README.md](../platforms/postgres/docs/README.md)
(GitOps upgrade flow), [releases/README.md](releases/README.md) (legacy app-of-apps),
[platforms/argo-cd/README.md](../platforms/argo-cd/README.md) (RBAC model).

---

## GitOps delivery: ApplicationSets (PRIMARY) vs app-of-apps (legacy)

There are two delivery paths. **Onboard new products via the ApplicationSet
path** (below); the app-of-apps steps later in this doc are the preserved legacy
alternative.

| Path | Where | How you onboard a product |
| --- | --- | --- |
| **ApplicationSets** (primary) | explicit static files under [`environments/<env>/applicationsets/`](environments/kind/applicationsets) | Add a `<env>-<product>.yaml` ApplicationSet + a `manifests/prereq/` bundle + the namespace(s) to the AppProject. |
| **app-of-apps** (legacy) | [`deprecated/infrastructure/releases/app_of_apps`](../deprecated/infrastructure/releases/app_of_apps) | Add `<env>-<product>*.yaml` Application manifests + register the parent in a grouped root. |

### Onboard a product on the ApplicationSet path

1. **Prereq bundle** — create `environments/<env>/<product>/manifests/prereq/`
  with `namespaces.yaml` (the product's system and workload namespace(s),
  `sync-wave: "-3"`) and
   `argocd-rbac.yaml` (per-namespace Argo CD controller Role/RoleBinding,
   `sync-wave: "-2"`). Copy [postgres's](environments/kind/postgres/manifests/prereq).
   This is the source of truth (the imperative `scripts/manual/deploy-<product>.sh`
   also applies this dir). It replaces the old script-created namespace + RBAC.

2. **ApplicationSet file** — create a **static** ApplicationSet at
   `environments/<env>/applicationsets/<env>-<product>.yaml`. Copy the closest
   existing one ([`kind-kafka.yaml`](environments/kind/applicationsets/kind-kafka.yaml)
   is the simplest; [`kind-keycloak.yaml`](environments/kind/applicationsets/kind-keycloak.yaml)
   shows an operator + a dedicated app-owned database in the app's namespace). It is plain, reviewable YAML:

   - a `list` generator with **one explicit element per component** — each is one
     archetype: **helm** `{ chart, releaseName, valuesFile? }` (multi-source: chart
     + `$values`) or **path** `{ path, directoryInclude? }` (directory/kustomize);
   - a `RollingSync` strategy with a step per sync-wave present (`w-2 → w0 → w1`);
   - the shared static `template` + `templatePatch` (copy verbatim — the
     templatePatch builds each Application's `sources` and is the only place
     goTemplate `if/else` is legal).

  Waves: `-2` prereq, `0` operator/CRDs + `*-secrets` (ExternalSecret), `1`
  dependent workloads. Put the operator in its system namespace and the
  workload CRs in their workload namespace. Put the workload at wave `1` and
  its `ExternalSecret` at wave `0` so RollingSync gates the workload until ESO
  materialises the secret.

  **ApplicationSet waves.** RollingSync orders elements only within one
  ApplicationSet. Across tiers, each ApplicationSet carries
  `argocd.argoproj.io/sync-wave` on itself, and the `<env>-applicationsets` app
  creates a wave only after every lower wave's rollout finished (Argo CD's
  built-in ApplicationSet health is Progressing until then):

  | Wave | ApplicationSets | Why |
  |---|---|---|
  | -2 | cert-manager | issues every certificate, incl. ESO's webhook |
  | -1 | shared-infra (ESO), postgres (CNPG) | secrets + database operators |
  | 0 | rustfs (kind) | storage; every CNPG database backs up to / restores from it |
  | 1 | keycloak | identity for every product |
  | 2 | monitoring, kafka, agentgateway | Prometheus CRDs before any tier that ships monitors (Argo CD renders them only if the CRDs exist and never re-renders); agentgateway CRDs for later tiers |
  | 3 | argo-workflows, substrate, polaris | |
  | 4 | kagent, spark, clickhouse | kagent needs substrate; spark needs kafka, polaris, argo-workflows; clickhouse needs keycloak, monitoring, kafka and polaris |
  | 5 | opensearch | data-prepper needs kafka; RAG resources need kagent |
  | 6 | jaeger, agentregistry | jaeger stores in opensearch; agentregistry needs kagent |
  | 7 | integrations (kind) | cross-tier links that point to a LATER tier than their owner |

  Put a new tier in the lowest wave above everything it needs. If one element
  needs a later tier than its own (RustFS's console client needs Keycloak, but
  Keycloak needs RustFS; agentgateway's LLM egress credentials read the kagent
  and opensearch vaults), move that element to `<env>-integrations.yaml`
  instead of raising the whole tier; never let a tier depend on a later wave,
  or the gate deadlocks. This includes a `SecretStore` whose
  `remoteNamespace` (or source vault) belongs to a later tier, and any object
  a Helm chart renders into a later tier's namespace (substrate's credential
  provider Role in `kagent`): render the chart with its values to check, and
  if the chart can't skip it, add a value with a chart patch and ship the
  object from the tier that owns that namespace (substrate's Role ships with
  kagent, whose agents need it) or from `<env>-integrations.yaml`. If two tiers
  render into one application namespace, the earlier one creates it (ADR 0010;
  moving it to another tier later can delete it). Keep every app
  free of permanent drift too: an app that stays OutOfSync or Progressing never
  finishes its rollout and blocks every later wave.
   For shared operators that manage per-app workloads (e.g. CloudNativePG), ship
   the operator cluster-wide and let each consuming app own its cluster in its
   own namespace (see `kind-keycloak.yaml` / `kind-argo-workflows.yaml`).

3. **AppProject** — add the product's namespace(s) to
   `project.destinationNamespaces` in the per-env overlay
   [`environments/<env>/bootstrap/values.yaml`](environments/kind/bootstrap/values.yaml)
   (explicit list — the ApplicationSets are static, so it's no longer
   auto-derived; the base `bootstrap/values.yaml` keeps this empty).

4. **RBAC** — the controller cluster grant
   ([`bootstrap/templates/cluster-rbac.yaml`](bootstrap/templates/cluster-rbac.yaml))
   already allows namespaced `roles`/`rolebindings`, so your prereq bundle's RBAC
   applies itself. Add a novel cluster-scoped kind there only if your chart needs one.

5. **Deploy** — the ApplicationSet generators are **self-managed** by the
   `<env>-applicationsets` app-of-applicationsets (bootstrap chart value
   `applicationSets.selfManaged: true`). Once Argo CD is bootstrapped
   (`scripts/bootstrap/deploy-argo-cd.sh <env>`, one-time), a new or toggled
   product ships by **git push + sync** of that Application (or wait for
   auto-sync) — no imperative re-apply. To apply the generators imperatively
   (local/branch iteration) run `scripts/argocd/deploy-applicationsets.sh <env>`;
   point at a branch with the element's `targetRevision` or
   `ARGOCD_TARGET_REVISION=<branch> scripts/argocd/deploy-applicationsets.sh <env>`.
   The imperative element-revision override fights the self-managed app's
   self-heal, so pause it (or set `applicationSets.selfManaged: false`) while
   iterating on a branch. Toggle a product by adding/removing its file (or
   commenting elements).

> **Subset bootstrap (deploy only some products).** You don't have to delete
> files. The app-of-applicationsets root honours `applicationSets.include` /
> `applicationSets.exclude` (glob or brace-list) from the bootstrap values —
> only the matched ApplicationSet files are reconciled. Example (ESO + postgres
> + kagent, nothing else) in `environments/<env>/bootstrap/values.yaml`:
>
> ```yaml
> applicationSets:
>   include: "{kind-shared-infra.yaml,kind-postgres.yaml,kind-kagent.yaml}"
> ```
>
> Argo CD itself always comes from the bootstrap chart; `include` only scopes the
> product tiers. Empty/absent `include` = every file under `applicationsets/`.

---

## Mental model (the pipeline)

The **primary** path is the app-of-applicationsets. One self-managed root
Application (`<env>-applicationsets`) reconciles the static ApplicationSet files;
each ApplicationSet renders that product's component Applications:

```
registry.yaml (chart pin)  ──mirror-charts.sh──▶  infrastructure/charts/<chart>/   (vendored, in git)
images/<comp>/images.yaml  ──mirror-images.sh──▶  GHCR mirror + recorded digest
environments/<env>/<product>/<component>-values.yaml   (per-env chart overrides, references the mirrored image)
environments/<env>/<product>/manifests/prereq/*.yaml   (namespaces wave -3 + argocd-rbac wave -2)
environments/<env>/<product>/manifests/*.yaml          (raw manifests / CRs the chart can't express)
environments/<env>/applicationsets/<env>-<product>.yaml (ApplicationSet: list of components → renders the Applications)
environments/<env>/bootstrap/values.yaml  project.destinationNamespaces  (AppProject: allowed destination namespaces, per env)
bootstrap/templates/applicationsets-app.yaml           (the app-of-applicationsets root; recurses applicationsets/)
```

- **Charts are vendored** into git (not pulled at sync). **Images are mirrored** to
  GHCR and referenced by the values file.
- The `<env>-applicationsets` root (rendered by the bootstrap chart when
  `applicationSets.selfManaged: true`) reconciles every file under
  `environments/<env>/applicationsets/` — one file per product/tier. Each
  ApplicationSet's `list` generator + `templatePatch` render the component
  Applications, which sync the vendored chart + values from the tracked branch.
- **There is exactly one app-of-applicationsets per environment** (`kind-applicationsets`).
  Its `directory.include`/`exclude` (`applicationSets.include`/`exclude`, set in
  the per-env overlay `environments/<env>/bootstrap/values.yaml`) selects WHICH
  product files it reconciles — the subset switch.

> **Legacy app-of-apps pipeline** (preserved under `deprecated/infrastructure/releases/app_of_apps/`):
> `releases/<env>-<product>-<component>.yaml` (component Application) →
> `releases/<env>-<product>.yaml` (product parent) → grouped roots
> `kind-platform/data/agents.yaml`. AppProject was `deprecated/infrastructure/projects/<env>.yaml`. Not
> applied by `deploy-argo-cd.sh`; see the LEGACY step 7 below.


---

## Naming conventions & gotchas (READ FIRST)

- File names: `<env>-<product>.yaml` (parent, one hyphen after env),
  `<env>-<product>-<component>.yaml` (component, two hyphens after env).
  `env` ∈ `kind`, `dev`, `prod`.
- **Root wiring differs by environment.** The **kind** root
  (`releases/kind.yaml`) lists product **parents explicitly** in
  `directory.include` — you MUST add the new parent file to that list. The
  **dev/prod** roots use globs (`include: "<env>-*.yaml"`,
  `exclude: "<env>-*-*.yaml"`), so a **hyphen-free** product parent is picked up
  automatically. A **hyphenated product name** (e.g. `external-secrets`) breaks
  the dev/prod glob — its parent `<env>-<product>.yaml` matches the
  `<env>-*-*.yaml` exclude and is silently dropped — so prefer single-word
  product names, or switch that env's root to an explicit include list. The
  parent's own child glob `"<env>-<product>-*.yaml"` is always fine (it never
  matches the parent file, which has no trailing hyphen after the product).
- **Image ↔ values coupling:** bumping the `tag` in `images.yaml` only changes
  what gets mirrored. The workload uses the image string in the **values** file —
  update both, together.
- **Sync waves:** operator/CRDs/prereqs at `sync-wave: "0"`, dependent workloads
  at `"1"`. The parent app-of-apps enforces ordering across the child apps.
- **Multi-source `$values`:** component apps render the vendored chart (source 1)
  with a values file pulled via the `$values` ref (source 2). Keep both sources.
- `targetRevision: main` is baked into every Application (kind local-branch
  testing overrides it with `ARGOCD_TARGET_REVISION=<branch>`).
- **Values-file names are a convention, not a requirement:** use
  `<component>-values.yaml` for multi-component products; a single-component
  product may use `values.yaml` if the release Application and validation map
  use that same path.

### Namespace conventions

Use separate namespaces for a product's control plane and the workloads it
manages:

- Controller, operator, CRD support resources, and other platform control-plane
  resources go in `<product>-system`.
- Custom resources, agents, MCP servers, applications, and other product
  workloads go in the unsuffixed `<product>` namespace.
- An operator that manages a workload in another namespace must explicitly watch
  that workload namespace and have Argo CD RBAC in both namespaces.
- Add every namespace to the prereq `namespaces.yaml`, the product's
  `argocd-rbac.yaml`, and the AppProject destination list. Each ApplicationSet
  component must use the namespace where its rendered resources belong.
- `cnpg-system` is the existing CloudNativePG namespace and remains unchanged;
  do not rename it to `postgres-system`.

Current examples are `strimzi-system` + `kafka`, `kagent-system` + `kagent`,
and `argo-workflows-system`. These are namespace names only: keep chart names,
product directories, release names, and Application component names based on
the product (`strimzi-kafka-operator`, `kagent`, and `argo-workflows`).

## Operator product decision (required before editing files)

Before adding a chart, classify the product. An **operator chart** installs a
controller and often CRDs, but may not install the workload it controls.

| Question | Record the answer in the product README and release design |
| --- | --- |
| Does the chart bundle CRDs or cluster RBAC? | Which cluster-scoped kinds require the Argo CD bootstrap ClusterRole? |
| Does the chart create the actual workload? | If no, create a separate GitOps component for its custom resources at wave `1`. |
| What starts at wave `0`? | Operator/CRDs/prerequisites in the `-system` namespace. |
| What starts at wave `1`? | Workload CRs that require the operator/CRDs to be Healthy. |
| Which images run now vs later? | Operator/controller images now; workload images when a CR is introduced. |
| Which namespaces are required? | `<product>-system` for control-plane resources and `<product>` for managed workloads, unless an established exception applies. |

Example: Strimzi's operator chart installs the controller + Kafka CRDs in
`strimzi-system` at wave `0`; it does **not** create Kafka brokers. A later
`Kafka` custom resource in `kafka` is a separate wave-`1` component. No second
Helm chart is required.

## Data-plane ownership models (decide before designing namespaces)

Operators differ in WHO owns the data plane they manage. Pick the model
deliberately and record it in the product README:

| Model | Example | Operator | Data plane | Consumer onboarding |
| --- | --- | --- | --- | --- |
| **Central** | Kafka (Strimzi) | `strimzi-system` | ONE platform cluster in `kafka`; topics/users managed **centrally** in the kafka tier | PR to the kafka tier (`KafkaTopic`/`KafkaUser`) |
| **Shared operator, app-owned instances** | PostgreSQL (CloudNativePG) | `cnpg-system` (cluster-wide) | each app owns its `Cluster` in its **own** namespace (cluster chart + own values) | app ships the cluster chart from its own ApplicationSet |
| **Hybrid** | OpenSearch | `opensearch-system` (cluster-wide) | one **platform-shared** cluster (`opensearch`) for common use **plus** optional app-owned clusters via the same chart | shared: identity-driven access (Keycloak role / SA / cert mapped in the product's securityconfig); isolated: app-owned cluster chart |
| **Hybrid** | ClickHouse | `clickhouse-system` (watches **listed** namespaces only, so it can't read Secrets elsewhere) | one platform-shared cluster in `clickhouse`; an app can own one from the same chart (5 pods: each cluster needs its own Keeper) | shared: a platform PR with a database, an owner role and user, network access and a Kafka collection (ADR 0010); isolated: add the namespace to the watch list |
| **Hybrid (job runtime)** | Spark | `spark-system` (cluster-wide CRDs, watches listed namespaces) | ephemeral SparkApplications in the platform `spark` namespace (Argo-submitted) + long-running ones (Spark Connect); teams may get their own watched namespace | shared: submit through `spark-submit` (platform defaults, `spark` identity); isolated: add the namespace to `workloadResources.namespaces.data` + its own Keycloak client/Polaris principal |
| **Central (service)** | Polaris | none (no operator) | ONE catalog server + app-owned DB in `polaris`; catalogs/principals/grants managed **centrally** in the polaris tier | PR to `polaris/manifests/config/files/polaris.json` + a Keycloak realm role |

Hints: choose **central** when the resource is a shared bus/medium (topics);
**app-owned** when instances have app-specific lifecycle, sizing and blast radius
(databases); **hybrid** when there is a natural shared use (platform knowledge
base, Dashboards) but some apps need isolation. A commercial product that embeds
its own operator fork (e.g. Dremio's OpenSearch operator) must be excluded from
the platform operator's watch scope.

### Prefer identity over per-consumer CRs when the CRDs are deprecated

Several operators are narrowing scope (the OpenSearch operator deprecates all of
its user/role/ISM/template CRDs for v4). Don't build a "consumer ships CRs into
the provider namespace" pattern on deprecated CRDs. Instead keep the provider's
authorization catalog in its own Git-managed config (e.g. OpenSearch
`securityconfig`) and grant access by **identity** (Keycloak realm role, Kubernetes
ServiceAccount subject, client-certificate CN). Product-owned `KeycloakOIDCClient`s
remain the right pattern because that CRD is current.

## Patterns from the Spark / Polaris onboarding

Reusable decisions (and live-verified gotchas) from adding Spark + Polaris. See
[platforms/spark/README.md](../platforms/spark/README.md) for the full design.

**Workloads submitted by another product (Argo Workflows → Spark).**
- Ship the integration from the **workload's** tier into the host tier's
  namespace (`<env>-spark-argo-workflows` → `argo-workflows-system`), like a
  product-owned Keycloak client: a reusable `WorkflowTemplate` + an env-specific
  **platform defaults** ConfigMap (image, catalog, storage, credentials pod
  templates), and a `Role` in the workload namespace for the workflow SA.
- **Don't use a `resource` template `successCondition` on an operator status
  that is transient.** The Spark operator moves Succeeded/Failed →
  `ResourceReleased` within seconds; a stdlib Python step polls
  `stateTransitionHistory` instead (offline-tested, `products/spark/argo-workflows/tests`).
- Templates consumed through **`templateRef` do not carry their volumes** —
  pass scripts/config to the step via `configMapKeyRef` env vars.
- kustomize `images:` does not know CRD image fields — add a `configurations:`
  fieldSpec (`spec/templates/container/image` for WorkflowTemplates).

**Optional cross-tier integrations go LAST and alone.** Elements that depend on
an optional tier (Kafka CA copy, Prometheus Operator CRDs) are their own
ApplicationSet elements at the final wave, and pod mounts of their outputs are
`optional: true` — a missing tier degrades only that element instead of blocking
RollingSync for the whole product.

**Shared RWX storage on kind.** When pods on DIFFERENT nodes must share files
(Spark driver/executors, Polaris writing Iceberg metadata), bind-mount the SAME
host directory into every worker (`kind-config.yaml` extraMount on all workers,
`fill_mount` fills every occurrence) and declare one `local` PV with all workers
in its nodeAffinity and `accessModes: [ReadWriteMany]`. Two namespaces need two
PVs on the same path (a PV binds one claim). Pre-bind with `claimRef` **and**
`volumeName` — an explicit `volumeName` binds immediately (no
WaitForFirstConsumer delay), so the prereq step goes Healthy. Run every writer
with the **same UID** (verified: Polaris as its default UID 10000 left
directories Spark's UID 185 could not write into). Requires recreating kind.

**Service bootstrap before the server (no operator).** An idempotent
admin/bootstrap tool runs as an Argo CD **Sync hook** Job at the wave between
the database and the server; a REST config Job runs after the server (see
"REST-only configuration"). Create DB schemas the app expects to pre-exist with
the CNPG chart's `initdb.postInitApplicationSQL`.

**Secrets for engines that can't read env vars in config.** Spark does not
substitute `${env:…}` into catalog options. Build `-D` system properties from
Secret-backed env vars with Kubernetes `$(VAR)` expansion
(`SPARK_SUBMIT_OPTS=-Dspark.sql.catalog.lakehouse.credential=$(POLARIS_CREDENTIAL)`)
and extend the redaction regex — never put the secret in a CR.

**Gateway-enforced JWT for protocols without auth (gRPC).** kgateway
`GatewayExtension` (JWT provider) + `TrafficPolicy` `jwtAuth` + CEL `rbac` —
attached to an **HTTPRoute** (TrafficPolicies cannot target `GRPCRoute`;
verified) with an `h2c` backend, a `ReferenceGrant` for the cross-namespace JWKS
Service, and a NetworkPolicy making the gateway the only way in. See
[AUTH.md](AUTH.md) §3.7.

**Pin library versions to what the integrating project tests.** Polaris's Spark
client is built against Delta 4.2.0; Delta 4.4.1 compiled and loaded fine but
NPE'd on `CREATE TABLE` (found only by running the real job). Smoke-test the
built image end to end (local Polaris container) before publishing.

**Live-test gotchas.**
- Images whose `USER` is a **name** (Polaris admin tool) fail `runAsNonRoot`
  ("cannot verify user is non-root") — pin `runAsUser`/`runAsGroup`.
- Operators may add container ports themselves (Spark 4 adds `spark-connect`
  15002 to every driver) — a duplicate port name in your pod template is
  rejected.
- Argo CD never applies `helm.sh/hook: test` resources (hook with no phase) —
  upstream chart test pods (e.g. `bitnamisecure/kubectl`) need no mirroring.
- The Keycloak operator ignores `loginFlows: [DEVICE]` →
  `sync-keycloak-realm.sh` enables the device grant (as it does for
  service-account roles).
- Argo Workflows `archiveLogs` requires an artifact repository. kind archives
  to the shared RustFS (bucket `argo-workflows-artifacts`); dev/prod archive to
  S3.

**dev/prod: Spot for batch executors.** Ephemeral executors go to a dedicated
**SPOT** node group (`workload=spark`, taint `dedicated=spark`, scale from zero
via cluster-autoscaler + `eks:DescribeNodegroup`), drivers stay on on-demand
nodes, and `spark.decommission.enabled` migrates blocks on the Spot notice.
Every pod that touches S3 must run as the Pod-Identity-bound SA — for Spark that
includes executors (`spark.kubernetes.authenticate.executor.serviceAccountName`).


## Patterns from the Agent Substrate onboarding

Decisions and live-verified gotchas from adding the `substrate` tier and
upgrading kagent to 1.0 on top of it. Details:
[platforms/substrate/README.md](../platforms/substrate/README.md).

**Shared runtime vs. embedded subchart.** When a product (kagent) bundles or
requires another system (substrate), install it as its **own product** if any
of these hold: it owns cluster-scoped singletons (CRDs, a node DaemonSet, a
cluster-wide signer), it has its own upgrade/skew policy, or other consumers
could use it. Never install it twice. The consumer owns only its tenant
objects (WorkerPools, Harness) in its own namespace, and both tiers' headers
name each other as cross-tier prerequisites (`applicationSets.include` must
keep both). Record the integration contract (endpoints, identities, gates,
labels) as a two-column table in the provider's README.

**Choosing among upstream distributions.** If upstream ships only an
imperative installer (e.g. `ate-setup`, `ko://` manifests) but a downstream
distribution publishes Helm charts built from the same commits, prefer the
chart distribution the consumer is tested against. Verify it with the GitHub
compare API (ahead/behind upstream), pin one version for all its charts, and
document the decision and the switch-back path.

**Key material only the upstream CLI can create.** Don't re-implement a
proprietary secret format or seed CAs from a laptop. Build a small
platform image with the **released, checksum-pinned** CLI (`images/<product>/
Dockerfile`, `build:` block) and run it as an idempotent **create-if-absent**
Argo CD Sync-hook Job before the consumers. Use least-privilege RBAC (`create`
plus `get` on named Secrets only), and give the SA/Role/ConfigMaps an earlier
in-app `sync-wave` than the hook. Key material generated in-cluster never
reaches Git or a vault. **Kustomize gotcha:** a top-level `namespace:` rewrites
every namespaced resource, so a base that writes into two namespaces must name
them per resource (`configMapGenerator` supports `namespace:`).

**Role-separated database identities.** Apps that connect as an *owner*
(migrations) and a *read/write* login, each running `SET ROLE` (kagent 1.0,
substrate), get an app-owned CNPG cluster plus a Sync-hook Job running the
app's **vendored upstream** `setup.sql` with psql (`\getenv` needs psql ≥ 15,
so use the mirrored CNPG operand image), using the `<cluster>-superuser`
Secret. Set `enableSuperuserAccess: true` explicitly. The Job re-applies
passwords, so a vault rotation converges on the next sync. ESO templates the
connection strings (`sslmode=require`, hex passwords for URL safety, no role in
the URL). Re-vendor the SQL on every upgrade.

**A product that default-denies its own namespace.** If the chart installs a
`podSelector: {}` ingress deny (substrate in `ate-system`), every platform pod
you add there (CNPG instances, RustFS, hook Jobs) needs its own ingress policy:
app clients, CNPG peers, `cnpg-system` on 5432/8000, and the Job by label.

**Images pulled by something other than the kubelet.** Node agents that pull
workload images themselves (substrate's atelet pulls actor images) ignore the
kubelet's `config.json` and only use kubelet **credential-provider exec
plugins**. On EKS, point them at the node's `ecr-credential-provider`. The
plugin inherits the agent's environment, so grant ECR pull to the agent's
**Pod Identity** role, scoped to the repositories it pulls (not the whole
prefix). kind nodes have no plugin, so pulls are anonymous: pin the GHCR mirror
by digest and make **exactly those packages** public (GitHub UI, after the
first mirror run). Everything the kubelet pulls stays private.

**Kubernetes version floors.** If a product needs an API that is beta (and off
by default) on the current version, don't rely on feature gates: EKS can't
enable them. Raise the platform floor to the release where it is GA, in both
the kind node image and Terraform `kubernetes_version`. The floor is now
**1.37**.

**Namespace exceptions.** Keep upstream namespace names that consumers
hard-code (`ate-system`, `podcertificate-controller-system`) as a documented
exception, like `cnpg-system`, instead of renaming them. This applies
especially when identities are derived from the namespace (SPIFFE IDs, token
issuers and audiences), because renaming would change every relying party.
State the exception explicitly (convention name → used name → reason) in the
product README.

**Least privilege where upstream is broader.** Audit every ClusterRole a
chart installs. If one is broader than the product needs (substrate's
credential provider could `get` every Secret cluster-wide), fix it with a
reviewed chart patch (`chart-patches/<chart>/NNNN-*.patch`, header explaining
why and when to drop it). Patches are for genuine chart defects that hold in
every environment. Never use one to emulate an environment feature (kind
stand-ins for EKS webhooks, CA or credential injection): put that in the
platform instead, e.g. an admission policy, as the rustfs tier does that derives namespaced Roles from the same values
the product uses for its own check. Platform NetworkPolicies in a namespace
the product default-denies must select **only platform pods**, never the
product's components, so they can never open a path the product closes.

**A product's private CA that relying parties must trust.** If other tiers
verify a product's in-cluster TLS (substrate's IdP serves the actor-JWT key
set), publish **only the public roots** from the bootstrap Job into the
trust-manager namespace (`cert-manager`, Role pinned by `resourceNames`) and
add a product-owned `Bundle` that targets an **opt-in label** separate from
`platform-ca-bundle` (`platform.archistrate.dev/substrate-trust-bundle`). Consumers
label their namespace. **Startup-order trap:** a consumer that reads the CA
file only at startup (OpenSearch's security plugin) breaks if it starts before
the bundle exists, and Argo CD cannot order or re-trigger across
ApplicationSets. Don't fix that with restart hooks. Let a component that
reloads trust dynamically (agentgateway: backend TLS from the ConfigMap) do the
TLS, and have the startup-only consumer fetch the public document from it over
in-cluster HTTP. Then nothing depends on startup order.

**Workload identity from a runtime instead of a Keycloak client.** If a
platform runtime already gives each workload a signed identity (substrate actor
JWTs), use it for East/West calls instead of a shared Keycloak service account
behind a proxy. Relying parties pin the runtime's issuer and their own
audience, on a **dedicated route** when the human route needs a different
provider set.

**Assets fetched at runtime from the internet.** If a product downloads pinned
binaries at runtime (substrate's gVisor tarballs from `gs://gvisor`), mirror
them to the environment's own bucket on EKS. Make the URL prefix a value with a
chart patch so the upstream sha256 pins stay the single source of truth.
Generate the mirror list by rendering the chart (never a duplicated
inventory). Give the mirror script sha256 verification and idempotent skips,
and run it before syncing a chart bump. kind keeps the public source.

**Shared pinned images across products.** If product A's chart pins product
B's image by digest (substrate → agentgateway), check that the digest equals
B's mirrored tag and reference B's mirror instead of tracking the image twice.
Upgrade B to the version A pins.

**Telemetry defaults.** Charts with OTLP push enabled and an empty endpoint
fall back to `localhost:4317` and log export errors forever. Never leave a
signal on without an endpoint. The platform's OTLP endpoint for **traces** is
the jaeger tier (`jaeger-collector.jaeger.svc.cluster.local`, gRPC :4317 /
HTTP :4318); Jaeger stores traces only, so keep OTLP **metrics and logs off**
(Prometheus scrapes metrics) and add your namespace to the collector's
producer allow-list (see "Patterns from the Jaeger onboarding").

**kind object storage.** For a product that needs S3/GCS, use the
platform-shared **RustFS** tier (`kind-rustfs`, HTTPS S3 API, Apache-2.0; see
[platforms/rustfs/README.md](../platforms/rustfs/README.md) "Onboarding a
consumer"). Grant the workload's ServiceAccount its bucket
(`sa:<ns>:<sa> <bucket> ...`) and opt it in (`<ns>_<sa>` in ConfigMap
`rustfs-web-identity`). A built-in MutatingAdmissionPolicy then injects the
token and AWS SDK settings, as the EKS Pod Identity webhook does in dev/prod:
STS web identity, no keys, and no chart changes. Configure the product exactly as for external
S3; only the endpoint, path-style addressing, the platform CA and the STS
endpoint differ. A static `user:` key is a last resort for clients that cannot
use web identity. The store is NOT wiped on recreate. An app-owned
CNPG database gets continuous Barman Cloud backups to it and is restored on
bootstrap ([platforms/postgres](../platforms/postgres/README.md#backups-and-restore-kind)).

**Validate the real thing.** For a product with this many moving parts, run
the tier once on a throwaway `kind create cluster` (separate kubeconfig) with
upstream images. Offline checks missed the worker-selection labels and the OTLP
noise; the live run caught them.

## Patterns from the Jaeger onboarding

Details: [platforms/jaeger/README.md](../platforms/jaeger/README.md).

**Emitting traces from a product.** Point its OTLP exporter at
`http://jaeger-collector.jaeger.svc.cluster.local:4317` (gRPC) or `:4318`
(HTTP), traces only, and add the product's namespace to the `jaeger-collector`
NetworkPolicy allow-list in `environments/<env>/jaeger/manifests/networking.yaml`
(OTLP has no platform identity — the allow-list is the control). Keep SDK
sampling **parent-based**, so a trace started and sampled at the edge is never
cut; only trace roots (gateways) choose a ratio. Workloads that run as
Substrate actors get their egress grant from kagent automatically — prefer
OTLP/HTTP for them (they leave through substrate's HTTP egress proxy). Never put
secrets, prompts or payloads on spans; the collector deletes the GenAI content
keys as a backstop.

**One chart, two releases, one namespace.** If a chart hardcodes object names
(Jaeger's `user-config`/`ui-config` ConfigMaps), two releases in one namespace
silently overwrite each other. Fix the names with a `chart-patches/` patch
rather than splitting namespaces.

**Least-privilege roles in a shared data store — prove them.** For a new
OpenSearch consumer, give each process its own mTLS identity and role, and test
both directions against a throwaway OpenSearch with the security plugin
(allowed calls succeed with zero `no permissions` logs; writes with the read
identity, reads of other indices, and an unmapped cert are refused). That run
showed Jaeger uses the legacy `_template` API on OpenSearch 3.9, so the
composable `index_template` grants were dropped.

**Shipping into a namespace another installer owns.** The jaeger tier ships a
`ListenerPolicy` into `kgateway-system`, which is not GitOps-managed. Add the
namespace to the AppProject, but grant Argo CD write on **only that resource
type** there (a uniquely named Role in your prereq bundle), so the tier can
never modify the gateway itself. Cross-namespace `backendRef`s from such
policies need a `ReferenceGrant` in your namespace.

**Storage reachable at startup.** Jaeger exits if its storage is unreachable
when it starts (backend version detection), so a hard storage dependency is a
cross-tier prerequisite (`applicationSets.include`), not an optional element;
Argo CD's retry absorbs the ordering.

## Patterns from the Agent Registry onboarding

Details: [platforms/agentregistry/README.md](../platforms/agentregistry/README.md).

**An app with no authentication.** Put oauth2-proxy in front of the UI and send
the API prefix through agentgateway with the user's token
(`pass-authorization-header`, cookie refreshed before the 5-minute token
expiry), so a route policy can authorize **per HTTP method**
(`request.method in ['GET','HEAD','OPTIONS'] && '<reader>' in jwt.groups`,
otherwise `'<writer>' in jwt.groups`). oauth2-proxy can't rewrite paths, so
match its requests on agentgateway by **hostname** (it passes the edge `Host`
through) and give in-cluster clients a separate prefix route with
`ReplacePrefixMatch`. A `default-deny` NetworkPolicy plus per-port allow rules
is what makes the gateways mandatory; when `/metrics` shares the API port,
admit Prometheus **pods** (`app.kubernetes.io/name: prometheus`), not the whole
`monitoring` namespace.

**CLI tokens through oauth2-proxy.** Keycloak access tokens from a public
device-flow client carry the client in `azp` and no `aud`, so
`skip-jwt-bearer-tokens` alone rejects them ("audience claims [aud] do not
exist"). Set `oidc-audience-claim: aud,azp` and `oidc-extra-audience: <cli
client>`; `allowed-group` still applies to bearer tokens, and
`bearer-token-login-fallback: false` returns 403 instead of an HTML redirect
(verified with Keycloak 26.7.3 + oauth2-proxy v7.15.6).

**Pin an MCP tool allow-list even for a read-only server.** A backend
`mcp.authorization` listing today's tools (`has(mcp.tool) && mcp.tool.name in
[...]`, and `has(mcp.prompt) && ...` for prompts) means an upgrade that adds a
write tool exposes nothing until the list is reviewed.

**Actor-JWT settings are per Agent and origin.** kagent rejects an Agent whose
RemoteMCPServers on the same origin (all of agentgateway:8080) request
different `actorJwt` settings. Give each server its own audience and keep
servers with different audiences on different Agents, or give all of them the
same audience list (each route still checks its own audience).

**Switch off an upstream integration the platform can't serve.** If a chart's
RBAC exists for a feature that targets APIs the cluster doesn't serve
(agentregistry 0.4.0 deploys kagent `v1alpha2` CRDs; kagent 1.0 serves
`api.kagent.dev/v1alpha3`), disable the RBAC and the ServiceAccount token
rather than granting it cluster-wide, check the binary only builds a client
when the feature is configured, and record the follow-up.

## Patterns from the ClickHouse onboarding

Details: [platforms/clickhouse/README.md](../platforms/clickhouse/README.md), [ADR 0009](../docs/adr/0009-clickhouse-product-design.md).

**Before you start:**

* **Read what a new operator generates, not only its options.** `tls.required: true` still left three plaintext ports, a
  `default` user without a password, and NetworkPolicies that admit any pod with the right label. Check the open ports
  from inside a pod, the user list, and the policies.
* **Check who owns a generated Secret.** One that is deleted with the custom resource can make the retained volumes
  unreadable. Supply it from ESO.
* **Check that the client's SDK honours a custom STS address** before you plan web identity on kind. If it doesn't, use
  the static-key onboarding of RustFS.
* **Check the ports that the kind host maps** (`kind/kind-config.yaml`) before you choose one for clients. A
  TLS-passthrough listener can share 443 by SNI.

**While you build:**

* **Storage:** `rancher.io/local-path` with `Retain` is enough for a tier that restores from RustFS. It needs no
  `extraMounts`, so no kind rebuild.
* **Prove a backup by restoring it.** Ship the drill as a command, compare counts on every replica, and run it with a
  few GiB of data under load: only that showed that a backup with default settings took all of the server's memory.
* **What does a restored copy *do*?** A copy of a table that consumes from Kafka joins the original's consumer group.
* **Generate names of stored connections** per cluster, from a key in the vault, and keep them out of Git and logs.
* **Cloud identity of a shared server:** on EKS, every tenant's query runs with the server's Pod Identity. Find the
  setting that keeps it out of tenants' queries, and pin it. An environment variable with a static key simulates it on
  kind.
* **Also deploy it once from nothing,** not only as an update. Statements that went to two servers in turn failed on an
  empty cluster, because the second one didn't know the new user yet.
* **Lose a replica on purpose,** with everything optional switched on. The operator held a new replica out of service,
  because it couldn't copy the database of an optional integration.
* **Look for secrets in a clustered statement.** ClickHouse masks them in its logs, but `ON CLUSTER` stored the whole
  statement in Keeper, where an administrator could read it.
* **Healthy isn't working.** The custom resources and Argo CD stayed Healthy while every table refused inserts. Ship the
  alerts with the product, and make each important one fire once.

**Grafana, for a data source that only some people may use:** Grafana OSS separates data sources by **organization**
only. Create the organization with a Job through the API (file provisioning fails while it doesn't exist), and map realm
roles with `org_mapping`. List the existing roles there too, because a user with any match gets only the matches.
Plugins come from a platform-built image and an init container, never a runtime download.

## Platform-built images (`build:` in images.yaml)

Most images are **mirrored** (copied) from upstream. Build your own only when
upstream ships no image (e.g. a PyPI-only MCP server) or you must bake plugins
in (e.g. OpenSearch + `repository-s3`), so pods never download at runtime.

- Put the `Dockerfile` next to the inventory:
  `infrastructure/images/<component>/{Dockerfile,images.yaml}`.
- Add a `build:` block to the entry; `source` becomes the base image:

  ```yaml
  images:
    - name: opensearch
      role: node
      source: "docker.io/opensearchproject/opensearch"   # base image
      tag: "3.9.0"
      build:
        context: infrastructure/images/opensearch
        dockerfile: Dockerfile
        platforms: "linux/amd64,linux/arm64"
        args: { OPENSEARCH_VERSION: "3.9.0" }
      digest: ""
  ```
- `scripts/staging/build-images.sh [component]` (CI: `.github/workflows/build-images.yml`,
  every branch push touching a Dockerfile/images.yaml + weekly rebuild) builds,
  pushes `<registry.target>/images/<name>:<tag>` and records the digest.
  `mirror-images.sh` **skips** `build:` entries. Local check: `DRY_RUN=1
  scripts/staging/build-images.sh <component>` (loads into docker, no push).
- Pin every version inside the Dockerfile (base tag, plugin/package versions) so a
  rebuild of the same tag is reproducible — prod ECR tags are immutable.
- If a chart composes the image as `<image>:<version>` (the opensearch-cluster
  chart does), the built tag MUST equal that version.

## Certificates and trust (cert-manager product)

Products needing internal TLS **do not** generate their own CAs:

- Issue from `ClusterIssuer platform-internal-ca` with a `Certificate` in your
  namespace at wave `0` (RollingSync then waits for `Ready` via Argo CD's built-in
  cert-manager health). Java-based servers need `privateKey.encoding: PKCS8`.
- To trust platform certs, label your namespace `platform.archistrate.dev/trust-bundle:
  "true"` in your prereq `namespaces.yaml` and mount ConfigMap
  `platform-ca-bundle` (key `ca.crt`).
- Prefer cert-manager over an operator's own CA generation (one trust root,
  automatic rotation); for operator webhooks set the chart's cert-manager option.
- Keep `<env>-cert-manager.yaml` in `applicationSets.include` (cross-tier
  prerequisite) and say so in your ApplicationSet header.
- Usage examples: [platforms/cert-manager/README.md](../platforms/cert-manager/README.md).

## REST-only configuration (idempotent config Job)

Some product configuration only exists behind a REST API (OpenSearch cluster
settings, templates, ISM/snapshot policies, ML connectors, pipelines, MCP tools).
Ship it as **data** and apply it with an idempotent Job:

- Shared, env-agnostic Job + script as a kustomize **base** under
  `infrastructure/products/<product>/config-job/`; each environment overlay
  (`environments/<env>/<product>/manifests/config/`) adds its JSON payloads with
  `configMapGenerator` `behavior: merge` and pins the mirrored image via `images:`.
- Annotate the Job `argocd.argoproj.io/hook: Sync` +
  `hook-delete-policy: BeforeHookCreation`: it runs on every sync of that element
  (i.e. whenever a payload changes) and a failure fails the sync (retried).
- Authenticate with a cert-manager **client certificate** (no shared password).
- Objects with server-generated ids (e.g. ML Commons connectors/models) are
  looked up by name; later payloads reference them as `${ref:<kind>/<name>}`,
  and secrets are injected as `${secret:<key>}` from an optional mounted Secret
  — never inline credentials in the payload ConfigMap. Keep offline tests
  next to the script (OpenSearch: `config-job/tests`, a fake server proving
  re-runs are no-ops). Make the fake enforce the server's input rules too —
  e.g. ML Commons rejects connector/model names and descriptions containing
  anything beyond letters, digits, spaces and `.,!?():@-_'/"`.
- Make every operation idempotent (PUT, or read-compare-update with optimistic
  concurrency) and **declare server-side defaults** in the payload (e.g. ISM
  action `retry`), otherwise the "unchanged" comparison never converges.
- Put it at a wave AFTER the workload is Healthy — which requires a real health
  check for the workload CR (next section).

## Argo CD health checks for new CRDs

Argo CD treats a CR without a health check as Healthy as soon as it exists, so
RollingSync advances past a workload that is still bootstrapping. For every new
workload/readiness-bearing CRD, add a Lua check under
`argo-cd.configs.cm.resource.customizations.health.<group>_<Kind>` in
[bootstrap/values.yaml](bootstrap/values.yaml) (examples: `KeycloakOIDCClient`,
`OpenSearchCluster`, trust-manager `Bundle`, `SparkApplication` — whose
outcome is read from `stateTransitionHistory` because the operator moves a
finished app to `ResourceReleased`), re-run
`scripts/bootstrap/deploy-argo-cd.sh <env>`, and test offline:

```bash
helm template bs infrastructure/bootstrap -f infrastructure/environments/kind/bootstrap/values.yaml \
  | yq 'select(.kind=="ConfigMap" and .metadata.name=="argocd-cm")' > /tmp/argocd-cm.yaml
argocd admin settings resource-overrides health my-cr.yaml --argocd-cm-path /tmp/argocd-cm.yaml
```

## Host kernel prerequisites (kind)

kind nodes share the kernel of the machine that runs Docker; non-namespaced
sysctls (e.g. OpenSearch's `vm.max_map_count >= 262144`) must be set on that
kernel, not by a privileged init container. Add an `ensure_kind_sysctl` line to
`kind/scripts/deploy-kind-argocd.sh` (helper:
[kind/scripts/lib-host-prereqs.sh](../kind/scripts/lib-host-prereqs.sh)) and set
the product's own sysctl init container off. On Linux/WSL the helper sets the
host sysctl and persists it in `/etc/sysctl.d/`. On macOS it reads and sets the
Docker VM's kernel through a privileged container; Docker Desktop's defaults
already meet every current minimum (see
[ADR 0006](../docs/adr/0006-mac-container-vm.md)). On EKS set them in the node
group (launch template user data) for the product's node group.

## Operator WITHOUT a Helm chart (vendored raw manifest)

Some operators (e.g. **Keycloak**) ship **no Helm chart** — just a single raw
Kubernetes install manifest (CRDs + ServiceAccount + Cluster RBAC + Deployment).
Handle these differently from chart-based products:

- **Do NOT** add a `charts:` entry in `registry.yaml` and **do NOT** run
  `mirror-charts.sh` for it. Instead **vendor the manifest** into
  `infrastructure/products/<product>/operator/<product>-operator.yaml` (it is a
  shared, environment-agnostic artifact — the `products/` location). If upstream
  publishes a **kustomize** install (as Keycloak does), vendor it by **rendering
  that kustomization** with a small script (see
  [scripts/staging/vendor-keycloak-operator.sh](../scripts/staging/vendor-keycloak-operator.sh)),
  encoding repo conventions (namespace, watch target, image mirror) as kustomize
  transforms rather than hand-editing the generated file.
- Deliver it via a `type: path` ApplicationSet element pointing at that dir
  (sync-wave `0`, in the operator's `-system` namespace). Argo CD applies CRDs
  before other kinds within a wave, so the CRDs register before any custom
  resource at a later wave.
- If the operator must WATCH a namespace other than its own (control-plane /
  data-plane split), use the upstream **cluster-wide** kustomize base — the
  single-namespace base only grants RBAC in the operator's own namespace.
- **Images:** still track/mirror them in `images/<component>/images.yaml` as
  usual. Because there is no values file, the image reference is set via the
  kustomize `images:` transformer in the vendoring script (not a hand edit).
- **Upgrades:** re-run the vendoring script at the new version and review the
  CRD diff (see UPGRADING.md "operator with no Helm chart").
- The product may still use a **chart for its workload's dependencies** — e.g.
  Keycloak's database reuses the `cloudnative-pg-cluster` chart with a dedicated
  values file, while the operator itself is the vendored manifest.

## Controller-provisioned data-plane images (agentgateway)

Some controllers do **not** run the actual workload themselves — they
**provision** a separate data-plane Deployment per custom resource (agentgateway
spins up a proxy per `Gateway`; kgateway does the same). The proxy image is
**not** referenced by the chart's own Deployment template; the controller injects
it at provision time via env (`AGW_PROXY_IMAGE_REGISTRY/REPOSITORY/TAG`). This
has a mirror gotcha:

- Track **both** images in `images/<component>/images.yaml` — the controller
  image **and** the provisioned data-plane image (agentgateway ships
  `agentgateway-controller` + `agentgateway`).
- In the values file you must pin the data-plane image explicitly (agentgateway:
  `proxy.image.repository` + `proxy.image.tag`). If you leave the tag empty the
  controller falls back to its **built-in upstream default tag** and pulls the
  proxy straight from the vendor registry, **silently bypassing the GHCR
  mirror** (helm-templating the controller chart will not catch it — only a live
  proxy pod pulling the wrong image reveals it). Verify by grepping the rendered
  controller env, not just the Deployment `image:` field:

  ```bash
  helm template <release> infrastructure/charts/agentgateway \
    -f infrastructure/environments/kind/agentgateway/values.yaml -n agentgateway-system \
    | grep -A1 -E 'AGW_PROXY_IMAGE_(REGISTRY|REPOSITORY|TAG)'
  ```

## Reusing shared Gateway API CRDs (agentgateway ↔ kgateway)

agentgateway and kgateway both implement the **Kubernetes Gateway API** and play
complementary roles — kgateway owns **North/South** ingress (installed
out-of-band by [kind/scripts/deploy-kgateway.sh](../kind/scripts/deploy-kgateway.sh),
which also installs the shared Gateway API CRDs), while agentgateway owns the
**East/West** AI fabric (agents, MCP, LLM egress) and is delivered via GitOps.
When adding a Gateway-API product that layers on an already-installed gateway:

- **Do NOT re-install the Kubernetes Gateway API CRDs.** Ship only the product's
  **own** CRDs (agentgateway → the `agentgateway-crds` chart, the
  `agentgateway.dev` group). The shared `gateway.networking.k8s.io` CRDs are a
  cross-product prerequisite already satisfied by the kgateway bootstrap; record
  that dependency in the product README/ApplicationSet header so no one deletes
  it.
- The controller creates its **GatewayClass** at runtime (agentgateway →
  `agentgateway`), so it is **not** a GitOps-managed manifest. Do not template a
  GatewayClass into the chart or manifests.
- Keep the two data planes on **separate Gateways**: kgateway's edge Gateway
  (`archistrate-gateway`, hostPort/TLS) stays North/South; the agentgateway
  `Gateway` is a ClusterIP East/West entrypoint. Egress to external LLMs/MCPs is
  an `AgentgatewayBackend`, not a new listener on the edge gateway.

### Validating JWTs at an East/West gateway (Keycloak)

agentgateway is the **enforcement point** for the identity rules Keycloak
issues: attach an `AgentgatewayPolicy` with `spec.traffic.jwtAuthentication` to
the East/West `Gateway` so every agent/MCP/A2A call must carry a valid Keycloak
JWT (mode `Strict`). Two split-horizon-aware settings matter:

- **issuer** must equal the token `iss` — Keycloak stamps its **frontend** URL
  (`https://iam.kind.archistrate.dev/realms/platform`), not the in-cluster service.
- **jwks.remote.url** is where the gateway *fetches* keys — point it at the
  **in-cluster** Keycloak Service over plain HTTP
  (`http://keycloak-service.keycloak.svc.cluster.local:8080/realms/platform/protocol/openid-connect/certs`)
  so key fetches don't depend on the gateway certificate (local-CA fallback on
  a fresh kind rebuild) or the split-horizon DNS rewrite. In dev/prod use the real CA-signed public JWKS URL.

`jwtAuthentication` **removes the validated token** before forwarding. If the
backend needs it too (e.g. kagent's controller in `trusted-proxy` mode, an MCP
server forwarding it to OpenSearch), add backend auth `passthrough: {}` on that
route's policy or `AgentgatewayBackend` — it re-attaches the same token. Prefer
this over `preserveToken` on the Gateway-wide policy, which would forward
tokens to every backend. Symptom when missing: the backend answers
`Unauthenticated`/`invalid credentials` although agentgateway logs a `jwt.sub`.
See [kagent/manifests/controller-gateway.yaml](environments/kind/kagent/manifests/controller-gateway.yaml).

**Static-header clients** (e.g. OpenSearch ML connectors calling the LLM egress
route) can't send a short-lived JWT. agentgateway merges policies **per field**
and the most specific attachment wins (Gateway < Listener < Route < Route rule),
so a route-level `AgentgatewayPolicy` may set `traffic.jwtAuthentication`
(`mode: Optional`) to replace the Gateway's Strict setting for that route only
and add `traffic.apiKeyAuthentication` (per-client keys from a Secret) — see
[agentgateway/manifests/llm-egress.yaml](environments/kind/agentgateway/manifests/llm-egress.yaml).
Workloads that run as **Agent Substrate actors** (kagent agents) don't need a
Keycloak client at all for East/West calls. Substrate mints a per-actor JWT and
its egress gateway injects it (`RemoteMCPServer.spec.actorJwt`). Give the
service a **dedicated route** whose route-level `jwtAuthentication` trusts only
substrate's issuer (`https://idp.ate-system.svc`, JWKS via an
`AgentgatewayBackend` with `substrate-ca-bundle` TLS) and authorizes by atespace.
A dedicated route is needed because `jwtAuthentication.mcp` (OAuth discovery for
human MCP clients) allows exactly one provider. See
[opensearch/manifests/agentgateway-mcp.yaml](environments/kind/opensearch/manifests/agentgateway-mcp.yaml)
and [platforms/substrate §4.1](../platforms/substrate/README.md#41-per-agent-identity-actor-jwts-for-downstream-services).

The product still **owns its Keycloak client** (see below) — a
`SERVICE_ACCOUNT` client for M2M/A2A egress — even though inbound validation is
JWKS-based and does not consume the client secret in-cluster yet.

## Scoped tenant AppProject (blast-radius isolation)

By default every generated Application uses the single per-env AppProject
(`kind`), which is permissive (`clusterResourceWhitelist: "*"`). For a product
that must be **prevented** from creating cluster-scoped resources (a security /
blast-radius boundary — e.g. an identity data plane), give its **tenant**
elements a **separate, scoped AppProject**:

- Add the scoped project under `additionalProjects` in
  `environments/<env>/bootstrap/values.yaml` — set `clusterResourceWhitelist: []`
  (default-deny cluster kinds) and list only the workload namespace in
  `destinationNamespaces`. The bootstrap chart renders it
  ([templates/additional-projects.yaml](bootstrap/templates/additional-projects.yaml)).
- In the ApplicationSet, carry a per-element `project` field and render
  `spec.project: {{ .project }}` in the `templatePatch`. Put **control-plane**
  elements (operator/CRDs/ClusterRoles, prereq namespaces+RBAC, cluster-scoped
  storage) in the privileged `kind` project, and **data-plane** elements
  (workload CRs, NetworkPolicies, Secrets, namespaced RBAC) in the scoped
  project. This is the **two-Application / two-Project** pattern — see
  [platforms/keycloak/README.md](../platforms/keycloak/README.md).

---

## Application-owned identity clients (Keycloak)

A product that needs an OIDC/SAML client in Keycloak **owns its own client
registration** — it does **not** add the client to Keycloak's shared realm
import ([environments/kind/keycloak/manifests/realm-import.yaml](environments/kind/keycloak/manifests/realm-import.yaml)).
The realm import stays minimal (realm + the `argocd` SSO client only); embedding
every product's client there recreates the coupling this repo avoids — toggling
or removing a product would force an edit to the keycloak tier, and one team's
change to the realm file risks another's client.

Instead, ship a `KeycloakOIDCClient` (or `KeycloakSAMLClient`) CR **from the
product's own manifests**, delivered by the product's ApplicationSet into the
`keycloak` namespace:

> **Ownership is about lifecycle, not namespace — this is NOT a namespace-
> ownership violation.** The CR intentionally lands in the `keycloak` namespace:
> the Keycloak operator only reconciles a `KeycloakOIDCClient` against a
> `Keycloak` CR in its **own** namespace, and `auth.secretRef` is namespace-local
> — so there is nowhere else it can go. The product "owns" it by **defining** it
> in its own `manifests/keycloak-client.yaml` and shipping it via its **own**
> ApplicationSet element, so toggling/removing the product removes its client
> with **zero** edits to the keycloak tier. That is the whole point: the
> antipattern is embedding the client in Keycloak's shared `realm-import.yaml`
> (which couples the keycloak tier to every product), **not** placing the
> product-owned CR in the `keycloak` namespace. `kagent`, `kafka`, and
> `agentgateway` all follow this exact shape.

- Put the CR in `environments/<env>/<product>/manifests/keycloak-client.yaml`
  and add a `type: path` element (`directoryInclude: keycloak-client.yaml`,
  `namespace: keycloak`, wave `0`). `metadata.name` is the Keycloak `clientId`;
  set `keycloakCRName: keycloak` and `realm: platform`. Pick `loginFlows` for the
  grant the app uses (`STANDARD` for browser SSO, `SERVICE_ACCOUNT` for
  client-credentials, `DIRECT_GRANT` for password/CLI).
- This works because `keycloak` is already an AppProject `destinationNamespace`
  and the keycloak prereq grants the Argo CD controller namespaced access — no
  new RBAC is needed. The CR reconciles against the RUNNING Keycloak (cross-tier;
  Argo CD sync retry/backoff absorbs readiness).
- **Client secret sourcing (match the need, don't over-build):**
  - If the secret must be **shared with an in-cluster consumer** (e.g. an
    `oauth2-proxy` that completes the OIDC flow), source it via **ESO from one
    vault entry** so both the CR and the consumer stay in sync — the kagent
    pattern ([kagent/manifests/keycloak-client.yaml](environments/kind/kagent/manifests/keycloak-client.yaml)
    + [external-secrets.yaml](environments/kind/kagent/manifests/external-secrets.yaml)).
  - If there is **no second in-cluster consumer** (e.g. a Kafka broker validates
    tokens by JWKS and never sees the secret, and the token-requesting app is
    external/future), ESO buys nothing — use a **namespace-local dev Secret**
    referenced by `auth.secretRef` and adopt ESO later, when a real workload
    needs to share the secret. The kafka client
    ([kafka/manifests/keycloak-client.yaml](environments/kind/kafka/manifests/keycloak-client.yaml))
    is the minimal example.
  - In dev/prod, never inline the real secret in Git regardless — source it via
    ESO/vault or `KeycloakOIDCClient.auth.secretRef` from a materialised Secret.
- **Groups / roles for app RBAC.** `KeycloakOIDCClient` has **no protocol-mapper
  field**, so a product-owned client cannot add a group-membership mapper (the
  way the bootstrap `argocd` client in the realm import does). If the app
  authorizes on a `groups` claim, request Keycloak's built-in optional
  **`microprofile-jwt`** scope — its `groups` claim carries the user's effective
  **realm roles** — and add a realm role (granted via a group) to the realm
  import. Do **not** override the realm's default client scopes to add a
  `groups` scope (that drops `profile`/`email`). `KeycloakRealmImport` only
  creates realms, so for an existing realm run
  `scripts/bootstrap/sync-keycloak-realm.sh <env>`. It reconciles roles, groups,
  scope mappings and kind users from `realm-import.yaml`, idempotently, and runs
  automatically with `--if-ready` from `deploy-applicationsets.sh`. Example:
  Argo Workflows (`argo-workflows-admin` role, `argo-workflows-admins` group,
  `customGroupClaimName: groups`). On kind, add the product's admin group to
  the seeded `platform-admin` user's `groups`, and add the group to the access
  map in [IDENTITIES.md §3](IDENTITIES.md#3-human-sso-which-group-grants-what).
- **Service-account (M2M) clients.** `loginFlows: [SERVICE_ACCOUNT]` enables the
  client's service account, but Keycloak 26.7's client admin API v2 (used by the
  operator) treats `spec.client.serviceAccountRoles` as **read-only**, so its
  realm roles can't be set through the CR. List them in the annotation
  `platform.archistrate.dev/service-account-realm-roles: "role-a, role-b"` on the
  product-owned `KeycloakOIDCClient`, and run
  `scripts/bootstrap/sync-keycloak-realm.sh <env>` once the client exists, and again
  after every change to it, because an update removes the roles (also
  on fresh clusters): it grants the roles idempotently. Example: kagent → `opensearch-rag-reader`
  ([kagent/manifests/keycloak-client.yaml](environments/kind/kagent/manifests/keycloak-client.yaml)).
- **Keep [platforms/keycloak/README.md](../platforms/keycloak/README.md) current.**
  It is the identity tier's record of every product that depends on the realm.
  Whenever a product adds or changes a `KeycloakOIDCClient`, realm roles,
  groups, scope mappings or kind test users, update it in the same PR:
  - add or update the product's "`<Product>` SSO (product-owned client)"
    section: client name and flow, how the secret is sourced, roles and groups
    with what each grants, and kind seed users;
  - keep "Updating an existing realm" accurate (it is driven by
    `scripts/bootstrap/sync-keycloak-realm.sh` from `realm-import.yaml`);
  - mirror the change in [AUTH.md](AUTH.md) (summary table row + pattern section).
- **Two-namespace secret.** When the consumer reads the client secret from its
  **own** namespace (e.g. argo-server's `argo-server-sso`), ship one secret per
  namespace from the same source: ESO `ExternalSecret`s on the same AWS SM
  property in dev/prod ([dev argo-workflows](environments/dev/argo-workflows/manifests));
  on kind a matching local dev `Secret` pair is acceptable (as Argo CD's kind
  client does). Put both at wave `0` so RollingSync gates the app behind them.
- **UI under a sub-path.** If the app is routed under a path prefix (e.g.
  `/argo-workflows`) but serves `/oauth2/*` and its API at root, strip the prefix
  in the `HTTPRoute` (`URLRewrite` → `ReplacePrefixMatch: /`) and register the
  **external** (prefixed) callback URL in the client's `redirectUris`.

---

## Step-by-step

Assume placeholders: `<product>` (e.g. `kafka`), `<chart>` (chart dir name, often
same as product), `<component>` (e.g. `operator`), `<system-namespace>`,
`<workload-namespace>`, `<env>`.

### 1. Pin the chart — [registry.yaml](registry.yaml)

Add under `charts:`:

```yaml
  - name: <chart>
    upstreamRepo: "https://<upstream-helm-repo>"
    upstreamName: "<upstream-chart-name>"
    version: "<x.y.z>"
```

`upstreamRepo` supports either a traditional HTTP chart repository or an OCI
prefix:

```yaml
# Traditional Helm repository
upstreamRepo: "https://charts.example.com"
# OCI registry; mirror-charts.sh pulls oci://<registry>/<namespace>/<upstreamName>
upstreamRepo: "oci://quay.io/example-helm"
```

Do not invent a separate `*-crds` chart pin unless it actually exists and is
publicly pullable. First inspect the main chart: many operator charts bundle
their CRDs under `crds/`.

### 2. Vendor the chart

```bash
scripts/staging/mirror-charts.sh <chart>     # → infrastructure/charts/<chart>/ (commit it)
```

**Never hand-edit `infrastructure/charts/<chart>/`.** The next re-vendor
(local or the weekly `mirror-charts.yml` run) silently overwrites it. If a chart
needs a local fix, add a patch (paths relative to the chart root, header comment
explaining why and when to drop it) at
`infrastructure/chart-patches/<chart>/NNNN-<what>.patch`; `mirror-charts.sh`
re-applies it after every vendor and fails loudly if it stops applying. Example:
[kagent/0001-toolserver-release-namespace.patch](chart-patches/kagent/0001-toolserver-release-namespace.patch).

Inspect the vendored chart before proceeding:

```bash
find infrastructure/charts/<chart>/crds -type f 2>/dev/null || true
helm template <release> infrastructure/charts/<chart> --include-crds >/tmp/<chart>.yaml
```

### 2a. CRD lifecycle policy (required for operator charts)

Record whether the chart contains CRDs and how upgrades are performed. Do **not**
assume a normal Helm/Argo CD sync upgrades CRDs the same way it upgrades normal
templates. Before upgrading an operator chart, review the CRD diff and follow
the upstream operator's documented CRD-upgrade procedure; apply CRDs separately
when that procedure requires it. Keep CRDs at wave `0`; never allow dependent
custom resources to sync first.

### 3. Track the image(s) — `infrastructure/images/<component>/images.yaml`

```yaml
images:
  - name: <image-name>
    role: <component>
    source: "<upstream/registry/image>"     # e.g. ghcr.io/org/image
    tag: "<image-tag>"
    digest: ""                               # filled by mirror-images.sh
```

Mirrors to `<registry.target>/images/<image-name>:<tag>`
(`registry.target` is in [registry.yaml](registry.yaml)).

Create an image inventory before selecting entries:

| Image | Used by | Needed now? | Mirror decision |
| --- | --- | --- | --- |
| `<operator-image>` | chart-installed controller | yes | mirror + reference in values |
| `<workload-image>` | later custom resource/workload | no until that CR exists | add before adding the CR |
| dependency image | chart dependency | assess separately | mirror or explicitly allow upstream pull |

This prevents an operator-only deployment from accidentally claiming that its
future workload images are available.

Images the platform **builds** (no upstream image, or plugins baked in) use the
same file with a `build:` block — see "Platform-built images" above.

### 4. Mirror the image(s)

Runs in CI on any branch push touching `images/**`; or locally:

```bash
scripts/staging/mirror-images.sh <component>
```

Every source must publish **both `linux/amd64` and `linux/arm64`**. The remote
kind host is an arm64 Mac and EKS nodes are amd64. `mirror-images.sh` rejects a
source that lacks one (override with `REQUIRED_PLATFORMS`), and it copies the
whole multi-arch index. `DRY_RUN=1` runs the platform check without copying.
Platform-built images default to the same two platforms.

### 5. Per-env values — `infrastructure/environments/<env>/<product>/<component>-values.yaml`

Only overrides. Reference the **mirrored** image. NO `imagePullSecrets` are
needed — image pull auth is node-level (kind kubelet `config.json`; AKS/EKS node
identity). Example shape:

```yaml
image:
  repository: "<registry.target>/images/<image-name>"   # the GHCR mirror
  tag: "<image-tag>"                                     # keep in sync with images.yaml
```

Create one per environment you support (`kind`, and later `dev`/`prod`).
The chart's actual value schema may differ from the generic example (for
example, registry/repository/name/tag fields); inspect `helm show values` and
verify the rendered image in step 11.

### 6. Raw manifests and Kustomize bundles (choose location deliberately)

Before creating raw YAML, decide whether it is **environment-specific** or a
truly shared product artifact. Do not put a kind/dev/prod overlay in
`infrastructure/products/` merely because it is a custom resource.

| Resource characteristic | Correct location | Example |
| --- | --- | --- |
| Tied to one environment's topology, storage, hostname, replica count, or secret wiring | `infrastructure/environments/<env>/<product>/manifests/` | kind local PVs, an HTTPRoute, an `ExternalSecret`, a single-node Kafka CR |
| Multiple related raw resources for one environment | `.../manifests/<component>/kustomization.yaml` | `kind/.../manifests/cluster/` containing StorageClass, PV, and workload CRs |
| Shared, environment-agnostic artifact consumed by multiple environments | `infrastructure/products/<product>/` | application migration SQL or a reusable Kustomize base with no env values |

Environment manifests may be applied out-of-band by a bootstrap script (namespace,
RBAC, pull secret) or GitOps-managed by a dedicated Kustomize Application. For a
wave-`1` workload CR bundle, add a component Application whose `source.path`
points at the environment's `manifests/<component>` directory; do not try to put
the workload CR into the operator Helm values.

### 7. Releases (Argo CD app-of-apps) — LEGACY

> **LEGACY PATH.** For new work use the ApplicationSet path (see "GitOps
> delivery" above). These manifests now live under
> `deprecated/infrastructure/releases/app_of_apps/`, and the single `kind` root was split
> into grouped roots (`kind-platform.yaml`, `kind-data.yaml`,
> `kind-agents.yaml`) — there is no monolithic `kind` parent any more.

**Component app** — `deprecated/infrastructure/releases/app_of_apps/<env>-<product>-<component>.yaml`:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: <env>-<product>-<component>
  namespace: argocd
  annotations:
    argocd.argoproj.io/sync-wave: "0"        # "1" for workloads that need CRDs first
  finalizers:
    - resources-finalizer.argocd.argoproj.io
spec:
  project: <env>
  destination:
    server: https://kubernetes.default.svc
    namespace: <system-namespace>  # use <workload-namespace> for workload apps
  sources:
    - repoURL: https://github.com/archistrate/archistrate-platform.git
      targetRevision: main
      path: infrastructure/charts/<chart>
      helm:
        releaseName: <release-name>
        valueFiles:
          - $values/infrastructure/environments/<env>/<product>/<component>-values.yaml
    - repoURL: https://github.com/archistrate/archistrate-platform.git
      targetRevision: main
      ref: values
  syncPolicy:
    automated: { prune: true, selfHeal: true }
    syncOptions: [CreateNamespace=true, ServerSideApply=true]
```

**Parent app-of-apps** — `infrastructure/releases/<env>-<product>.yaml`:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: <env>-<product>
  namespace: argocd
  finalizers:
    - resources-finalizer.argocd.argoproj.io
spec:
  project: <env>
  destination:
    server: https://kubernetes.default.svc
    namespace: argocd
  source:
    repoURL: https://github.com/archistrate/archistrate-platform.git
    targetRevision: main
    path: infrastructure/releases
    directory:
      recurse: false
      include: "<env>-<product>-*.yaml"
  syncPolicy:
    automated: { prune: true, selfHeal: true }
    syncOptions: [ServerSideApply=true]
```

**Register the parent in the ROOT** — `infrastructure/releases/<env>.yaml`. Add the
parent filename to the explicit `directory.include` list (mind the multi-line
backslash string). For `kind.yaml`:

```yaml
      include: "{\
        kind-postgres.yaml,\
        kind-external-secrets.yaml,\
        kind-argo-cd.yaml,\
        kind-<product>.yaml\
        }"
```

> `dev.yaml`/`prod.yaml` roots use `include: "<env>-*.yaml"` + `exclude:
> "<env>-*-*.yaml"`; a hyphen-free product needs no change, a hyphenated one must
> be handled like kind's explicit list.

### 8. AppProject destinations — `deprecated/infrastructure/projects/<env>.yaml`

Add each namespace the product deploys into:

```yaml
    - server: https://kubernetes.default.svc
      namespace: <system-namespace>
    - server: https://kubernetes.default.svc
      namespace: <workload-namespace>
```

### 9. Argo CD RBAC (namespace-scoped install)

Argo CD here is **namespace-scoped** (`createClusterRoles: false`), so its
controller SA needs explicit grants — see
[platforms/argo-cd/README.md](../platforms/argo-cd/README.md).

- **Namespaced resources (owned by THIS product):** ship a `Role` + `RoleBinding`
  for each of `<system-namespace>` and `<workload-namespace>` in the product's **prereq bundle**
  `environments/<env>/<product>/manifests/prereq/argocd-rbac.yaml`
  (`sync-wave: "-2"`), binding `argocd-application-controller` (ns `argocd`). Copy
  [postgres's](environments/kind/postgres/manifests/prereq/argocd-rbac.yaml). On
  the ApplicationSet path Argo CD applies this itself as a wave `-2` prerequisite
  (the bootstrap ClusterRole grants namespaced `roles`/`rolebindings`); the
  imperative `scripts/manual/deploy-<product>.sh` applies the same `prereq/` dir.
- **CRDs / cluster-scoped resources:** covered by the single narrow `ClusterRole`
  in [bootstrap/templates/cluster-rbac.yaml](bootstrap/templates/cluster-rbac.yaml)
  (CRDs, cluster + namespaced RBAC, webhooks, StorageClass, namespaces, PVs,
  cert-manager `ClusterIssuer`s, trust-manager `Bundle`s, `PriorityClass`es). No
  change unless the chart needs a cluster kind not listed there — then add that
  kind to the `ClusterRole` rules and re-run `scripts/bootstrap/deploy-argo-cd.sh kind`.
  (The legacy app-of-apps path uses the equivalent
  [argo-cd/manifests/rbac.yaml](environments/kind/deprecated/argo-cd/manifests/rbac.yaml).)

For every environment you enable, create the product's `manifests/prereq/`
bundle (namespaces + `argocd-rbac.yaml`). On the ApplicationSet path it is
deployed by the product's tier at wave `-2` — no per-product bootstrap script is
needed for namespaces/RBAC (only for true secrets: pull secrets, vault keys,
`/etc/hosts`).

### 10. Validation map — [scripts/staging/validate-helm.sh](../scripts/staging/validate-helm.sh)

Add to `CHART_VALUES` (key = chart dir, value = env-relative values path):

```bash
  ["<chart>"]="<product>/<component>-values.yaml"
```

### 11. Validate

```bash
scripts/staging/validate-helm.sh kind dev prod     # helm lint + template all charts × envs
```

Also sanity-check new YAML: `yq -e '.' <file>` and `bash -n <script>`.

If the operator has a companion chart that renders its custom resources, add the
pair to `CR_CHARTS` in the same script. Its step 3 then checks every render
against the vendored CRDs and rejects unknown fields (example:
`clickhouse-cluster` → `clickhouse-operator`).

For each operator product, run these targeted checks too:

```bash
# Confirm the exact image reference that Kubernetes will pull.
helm template <release> infrastructure/charts/<chart> \
  -f infrastructure/environments/kind/<product>/<values-file> --include-crds \
  | grep 'image:.*<registry.target>/images/<image-name>:<tag>'

# Confirm the AppProject/root/product files parse and the product parent is included.
yq -e '.' infrastructure/releases/kind-<product>.yaml
yq -r '.spec.source.directory.include' infrastructure/releases/kind.yaml

# After bootstrap, confirm the controller may manage the target namespace.
kubectl auth can-i --as=system:serviceaccount:argocd:argocd-application-controller \
  '*' '*' -n <system-namespace>
kubectl auth can-i --as=system:serviceaccount:argocd:argocd-application-controller \
  '*' '*' -n <workload-namespace>
```

### 11a. Prevent API-defaulting drift

After the first Argo CD sync, confirm every managed resource is `Synced`. API
servers and controllers can write default values into live resources; if those
values are omitted from Git, Argo CD repeatedly reports `OutOfSync` despite a
healthy workload. Declare stable defaults explicitly in the source manifest
rather than broadly ignoring differences.

Exception — **CRD-defaulted fields written by an operator**: if the operator
writes empty structs back (e.g. `caSecret: {}`) and the CRD schema defaults a
field inside them (`name: ""`), Argo CD's predicted state never contains the
default, so declaring it doesn't help. Add a narrow
`resource.customizations.ignoreDifferences.<group>_<Kind>` with a `jq` path that
matches only the defaulted value, next to the health check in
[bootstrap/values.yaml](bootstrap/values.yaml) (example: OpenSearchCluster's
empty refs, `select((.name // "") == "")`). A stuck `OutOfSync` app blocks
RollingSync at its step even when Healthy.

Examples: Gateway API admission can default route `parentRefs.group`/`kind` and
`backendRefs.group`/`kind`/`weight`; External Secrets Operator can default
`remoteRef.conversionStrategy`, `remoteRef.decodingStrategy`,
`remoteRef.metadataPolicy`, and Secret template engine/merge settings. Do not
copy `status`, generated IDs, timestamps, or controller-owned dynamic fields
into Git.

### 12. Deploy

Script folders (by purpose):
- `scripts/bootstrap/` — `deploy-argo-cd.sh` installs the **bootstrap Helm chart**
  (Argo CD + AppProject + cluster RBAC + HTTPRoute + the self-managed
  `<env>-applicationsets` app-of-applicationsets), then hands over to
  `scripts/argocd/deploy-applicationsets.sh` (seed-only when self-managed).
  `deploy-{kafka,kagent,opensearch}.sh` are slim **secret-seeders** for TRUE out-of-band
  items only (`/etc/hosts`, the OPENAI vault key) — namespaces + RBAC are GitOps
  prereqs and registry auth is node-level, so there are no pull-secret seeders.
  `deploy-kind.sh` runs `deploy-argo-cd.sh` after the cluster.
  `sync-keycloak-realm.sh <env>` reconciles realm roles/groups/scope mappings (and
  kind test users) from `realm-import.yaml` into an EXISTING realm; it is auto-run
  with `--if-ready` by `deploy-applicationsets.sh`.
- `scripts/argocd/` — `deploy-applicationsets.sh` (re)applies the ApplicationSet
  generators + seeds local secrets, runnable standalone without re-bootstrapping;
  `argocd-app-of-apps-sync.sh` is the legacy app-of-apps launcher.
- `scripts/manual/` — **imperative, Argo CD-independent installers** (`helm
  install` the whole product) — the local alternative to GitOps.
- `kind/scripts/` — kind cluster lifecycle (`deploy-kind.sh`, `deploy-kgateway.sh`);
  `deploy-kind.sh` also injects the node-level GHCR kubelet `config.json`.

- **PRIMARY (ApplicationSets, self-managed):** add/uncomment the product in
  `environments/<env>/applicationsets/<env>-<product>.yaml`, **push**, then sync
  the `<env>-applicationsets` Application (or wait for auto-sync). Argo CD
  reconciles the new tier: prereq (wave `-2`) → operator (`0`) → workloads (`1`).
  To apply imperatively instead: `scripts/argocd/deploy-applicationsets.sh <env>`.
- **Branch test on kind:** push the branch, then
  `ARGOCD_TARGET_REVISION=<branch> scripts/argocd/deploy-applicationsets.sh kind`
  (repoints every generated Application at that branch; pause the self-managed
  `<env>-applicationsets` app first so its self-heal doesn't revert it).
- **True secrets:** if the product needs vault keys / `/etc/hosts` (image pull
  auth is node-level, so NOT pull secrets), add/keep
  `scripts/bootstrap/deploy-<product>.sh` (secret-seeder, modeled on
  `deploy-kagent.sh`) and run it once after the namespace exists. Wait with
  `wait_for_seed_namespace` from `scripts/bootstrap/seed-namespace.sh` before
  writing the vault: the bootstrap runs every seeder in parallel and the helper
  handles the long wave wait and restoring the namespace's saved kind local
  vaults. Seeders never edit `/etc/hosts`: add a new gateway hostname to
  `KIND_HOSTNAMES` in `kind/scripts/lib-hosts.sh` (the managed hosts block).
  Cluster-scoped kinds the product creates (e.g. PersistentVolumes) must be
  allowed in `bootstrap/templates/cluster-rbac.yaml`.
- **Imperative (optional):** `scripts/manual/deploy-<product>.sh` for a non-GitOps
  install path.
- **Legacy app-of-apps:** merge to `main`; apply the relevant grouped root under
  `deprecated/infrastructure/releases/app_of_apps/` or `deprecated/scripts/argocd/argocd-app-of-apps-sync.sh <env>`.

---

## Adding a product to `dev`/`prod` (EKS) — environment transforms

`dev` and `prod` are the **EKS/cloud** siblings of `kind`. They use the **same**
ApplicationSet pipeline, prereq bundle, sync-wave model, and AppProject wiring —
so everything above applies unchanged. Only the **environment-specific overlay**
differs. When you add a product, create its `environments/dev/<product>/` tree by
copying the kind shape and applying these transforms (see any existing dev
product — e.g. [`environments/dev/keycloak`](environments/dev/keycloak) — and the
[`environments/dev/README.md`](environments/dev/README.md) runbook):

| Concern | kind | dev / prod (EKS) |
| --- | --- | --- |
| **Image registry** | GHCR mirror `ghcr.io/archistrate/images/<img>` | ECR mirror `<acct>.dkr.ecr.<region>.amazonaws.com/<prefix>/<img>` (placeholder acct `111122223333`, region `us-east-1`, prefix `archistrate-dev`) |
| **Image pull auth** | node kubelet `config.json` (GHCR) | **node IAM role** `AmazonEC2ContainerRegistryReadOnly` — so **drop `imagePullSecrets`** entirely |
| **Storage** | static local PVs + `no-provisioner` StorageClass pinned to kind workers | **dynamic gp3** via the AWS EBS CSI addon — a dedicated `<product>-gp3-retain` StorageClass (`provisioner: ebs.csi.aws.com`, `reclaimPolicy: Retain`, `encrypted: "true"`), **no static PVs** |
| **Secrets (ESO)** | per-namespace `kubernetes`-provider `SecretStore` over an in-cluster mock vault, seeded by a `deploy-<product>.sh` script | the **shared `aws-secrets-manager` `ClusterSecretStore`** (AWS Secrets Manager via **EKS Pod Identity**). `ExternalSecret`s reference it **directly** — **no per-namespace `ServiceAccount` / reader `Role` / `SecretStore`**. Store one JSON secret `archistrate-dev/<product>` and address keys with `remoteRef.property` |
| **Hostnames** | `*.kind.archistrate.dev` (Cloudflare DNS only → LAN IP, or `/etc/hosts`) + Let's Encrypt kgateway cert (local-CA fallback); OIDC clients verify it | real `*.dev.example.com` (Route53) + CA-signed ACM/cert-manager TLS. Keep the **same kgateway** `HTTPRoute`/`TLSRoute` shape; only the `hostnames` change |
| **Replicas / resources** | single-node footprint | HA counts + real requests/limits (multi-node/multi-AZ anti-affinity) |
| **AWS API access** | n/a | if the product's controller calls an AWS API (Secrets Manager, S3, Route53…), add a **Pod Identity role** for its ServiceAccount in Terraform — see below |
| **Dedicated nodes** (optional) | kind workers | memory/IO-heavy stateful tiers get their own Terraform node group with `labels` + `taints` (`modules/eks` `node_groups`); the workload adds the matching `nodeSelector` + `tolerations` and a zone `topologySpreadConstraints` (e.g. OpenSearch: `workload=opensearch`, `dedicated=opensearch:NoSchedule`) |

**ESO simplification (important):** because dev uses one `ClusterSecretStore`,
the kind pattern of a `SecretStore` + `ServiceAccount` + reader `Role` **per
namespace** collapses to just the `ExternalSecret`s. A product that materialises
a secret in namespace `X` only needs an `ExternalSecret` in `X` whose
`secretStoreRef` is `{ name: aws-secrets-manager, kind: ClusterSecretStore }`.
Cross-namespace sourcing (e.g. a product-owned Keycloak client secret in the
`keycloak` namespace) is free — no RBAC plumbing. **Exception:** secrets whose
source is an in-cluster object owned by another operator (not a vault entry) —
e.g. Data Prepper copying the Strimzi cluster CA from `kafka` — keep their
`kubernetes`-provider `SecretStore` + reader RBAC on EKS too. When a dev/prod
`ExternalSecret` omits the `remoteRef` defaults (`conversionStrategy`,
`decodingStrategy`, `metadataPolicy`), either declare them explicitly (step 11a)
or give its ApplicationSet the ESO `ignoreDifferences` (see `dev-kagent.yaml`).

### If the product needs an AWS IAM identity (Terraform)

Provisioning (VPC/EKS/ECR/IAM) lives in [`infrastructure/terraform`](terraform/README.md),
**separate** from the GitOps tree. If your product's controller needs AWS
permissions, add a **Pod Identity association** so its in-cluster ServiceAccount
assumes a least-privilege IAM role — no static keys:

1. Add a `module "<product>_pod_identity"` block in
   [`terraform/modules/platform/main.tf`](terraform/modules/platform/main.tf)
   using the reusable [`pod-identity-role`](terraform/modules/pod-identity-role)
   module (namespace + ServiceAccount + scoped IAM policy JSON). Mirror the
   `external_secrets` role already there (it grants `secretsmanager:GetSecretValue`
   on `arn:aws:secretsmanager:*:*:secret:archistrate-<env>/*`).
2. Scope the policy to the product's resources only (e.g. its `archistrate-<env>/<product>`
   secret ARN, its S3 bucket).
3. `terraform fmt` + `terraform validate` under `environments/dev` (and `prod`);
   CI (`terraform-validate.yml`) re-checks on PR. No chart/manifest change is
   needed — Pod Identity maps the SA to the role out of band.

> **Worked example — Argo Workflows S3 artifacts.** `modules/platform` creates
> the `<prefix>-argo-workflows-artifacts` bucket plus two `pod-identity-role`s:
> the workflow SA `argo-workflows` (read/write/delete) and `argo-workflows-server`
> (read). The values set `useStaticCredentials: false` +
> `artifactRepository.s3.useSDKCreds: true` so the AWS default credential chain
> picks up Pod Identity. Pin the SA names in the chart values
> (`workflow.serviceAccount.name`) so they can't drift from the Terraform
> associations, and keep the bucket name in values in sync with Terraform.

> **Worked example — OpenSearch S3 snapshots.** `modules/platform` creates
> `<prefix>-opensearch-snapshots` + a `pod-identity-role` for `opensearch/opensearch`
> (the opensearch-cluster chart's `serviceAccount.name`, pinned in values); the
> operator registers the repository from `general.snapshotRepositories` and the
> config Job applies the snapshot-management policy. Verify an SDK's credential
> chain actually honours Pod Identity (`AWS_CONTAINER_CREDENTIALS_FULL_URI`)
> before relying on it — keep IRSA (`enable_irsa`) as the fallback.

> ESO itself already has its Pod Identity role (`external-secrets`) wired in the
> platform module, so **secret-only** products need **no** Terraform change —
> just the `ExternalSecret` + the `archistrate-<env>/<product>` AWS SM entry.

### dev/prod checklist delta

- [ ] image refs point at the **ECR** mirror; `imagePullSecrets` removed
- [ ] storage uses a **gp3** StorageClass (dynamic), not static local PVs
- [ ] secrets come from the shared **`aws-secrets-manager` ClusterSecretStore**
      (one `archistrate-<env>/<product>` AWS SM entry); no per-namespace ESO plumbing
- [ ] hostnames are real `*.dev.example.com`; insecure-skip-verify flags dropped
- [ ] `dev-<product>.yaml` ApplicationSet added (copy `kind-<product>.yaml`,
      `s/kind/dev/` on name, labels, element names, `project`, and paths)
- [ ] namespace(s) added to `environments/dev/bootstrap/values.yaml`
      `project.destinationNamespaces`
- [ ] Pod Identity role added in Terraform **only if** the product calls an AWS API
- [ ] dedicated node group (labels + taints) **only if** the tier needs isolation;
      pods carry the matching `nodeSelector` + `tolerations`
- [ ] the product's images added to `ecr_repositories` in both Terraform env roots
- [ ] a kind-only secrets seeder (`scripts/bootstrap/deploy-<product>.sh`) exits as
      a no-op for dev/prod (`deploy-applicationsets.sh` runs it for every active product)
- [ ] `scripts/staging/validate-helm.sh dev` passes

---

## Final checklist

ApplicationSet path (primary):

- [ ] `registry.yaml` chart pinned; chart vendored under `infrastructure/charts/<chart>/`
- [ ] `images/<component>/images.yaml` added; image mirrored (CI or script) — or
      built (`build:` block + Dockerfile, `build-images.yml`)
- [ ] data-plane ownership model chosen (central / app-owned / hybrid) and recorded
- [ ] TLS from `ClusterIssuer platform-internal-ca` (Certificates at wave 0);
      trust-bundle label on namespaces whose clients verify platform certs
- [ ] Lua health check added for any new workload CRD (bootstrap/values.yaml)
- [ ] REST-only configuration shipped as an idempotent Sync-hook config Job
- [ ] auth wired: product-owned `KeycloakOIDCClient` + realm roles/groups in every
      env's `realm-import.yaml`; [platforms/keycloak/README.md](../platforms/keycloak/README.md)
      product SSO section + [AUTH.md](AUTH.md) updated; existing realms synced
      (`scripts/bootstrap/sync-keycloak-realm.sh <env>`)
- [ ] host kernel prerequisites (sysctls) added to the kind/EKS node setup
- [ ] `<component>-values.yaml` per env; image string matches the mirror + tag
- [ ] `manifests/prereq/` bundle (namespaces `-3` + `argocd-rbac.yaml` `-2`) created
- [ ] static ApplicationSet `environments/<env>/applicationsets/<env>-<product>.yaml`
      created (list elements + RollingSync steps; workload wave `1` behind its
      ExternalSecret wave `0`; operator active, cluster stack commented)
- [ ] `<system-namespace>` and `<workload-namespace>` added to
  `project.destinationNamespaces` in `environments/<env>/bootstrap/values.yaml`
- [ ] novel cluster-scoped kind (if any) added to `bootstrap/templates/cluster-rbac.yaml`
- [ ] `yq -e .` the ApplicationSet file; `helm lint`/`helm template` the bootstrap chart clean
- [ ] true secrets seeder added if needed (`scripts/bootstrap/deploy-<product>.sh`)
- [ ] product pushed; `<env>-applicationsets` synced (or
      `scripts/argocd/deploy-applicationsets.sh <env>` run) → ApplicationSet
      generates the Applications
- [ ] `yq`/`bash -n` + `validate-helm.sh` sanity checks pass
- [ ] custom resources validated offline against the CRD schemas (unknown
      fields rejected), including CRs other tiers ship for this product
- [ ] cross-tier prerequisites named in both ApplicationSet headers and kept in
      `applicationSets.include`; Kubernetes floor checked (kind node image +
      Terraform `kubernetes_version`)
- [ ] least privilege audited: chart ClusterRoles reviewed (over-broad ones
      fixed by a `chart-patches/` patch); platform NetworkPolicies select only
      platform pods; cloud roles scoped to the buckets/repos actually used
- [ ] runtime-downloaded assets (if any) mirrored to the env's bucket on EKS,
      with a sha256-verifying mirror script run before chart bumps
- [ ] workload identities: prefer a runtime-issued per-workload identity over a
      shared service account; relying parties pin issuer + audience

Legacy app-of-apps path (only if you use it):

- [ ] component app(s) + parent under `deprecated/infrastructure/releases/app_of_apps/`; correct `sync-wave`
- [ ] parent registered in the relevant grouped root (`kind-platform/data/agents.yaml`)

## Common failure modes

| Symptom | Cause | Fix |
| --- | --- | --- |
| ApplicationSet generates no Applications | templatePatch/generator error (e.g. a literal `{{`/`}}` in a comment) | `kubectl -n argocd describe applicationset <env>-<tier>` and read the goTemplate error |
| Component not deployed | element missing/commented in the ApplicationSet file | Add/uncomment the element in `applicationsets/<env>-<product>.yaml`; push + sync `<env>-applicationsets` (or re-run `deploy-applicationsets.sh`) |
| `ComparisonError: app path does not exist` | Manifests not on the tracked branch | Push the branch, set `ARGOCD_TARGET_REVISION=<branch>` (or merge to `main`) |
| `no matches for kind ApplicationSet/AppProject` on install | Argo CRDs not present before the CRs | Ensure CRDs ship in `bootstrap/crds/` (installed first); `argo-cd.crds.install: false` |
| `helm template` fails for the product | Bad values overlay | Fix `<product>/<component>-values.yaml`; never edit the vendored chart |
| `ImagePullBackOff` | Image not mirrored / wrong tag / node registry auth missing | Run `mirror-images.sh`; align `images.yaml` tag with values; ensure `deploy-kind.sh` set the kubelet `config.json` (GHCR_USER/GHCR_TOKEN exported) |
| `mirror-images` run fails with `DENIED: requested access to the resource is denied` on a **new** image | GHCR is still creating the package while crane pushes to it in parallel | Re-run the failed job (`gh run rerun <id> --failed`); the copy is idempotent |
| `exec format error` or `no match for platform in manifest` (arm64 Mac kind) | Image has no arm64 variant | Pick a multi-arch tag (`mirror-images.sh` now rejects single-arch sources); for a built image, keep `build.platforms` at `linux/amd64,linux/arm64` |
| App `OutOfSync` / forbidden | Namespace-scoped RBAC gap | Prereq `argocd-rbac.yaml` at wave `-2`, or add a cluster kind to `cluster-rbac.yaml`; re-run `deploy-argo-cd.sh` (bootstrap chart) |
| Healthy resource remains `OutOfSync` after every sync | API/controller defaulted fields omitted from Git | Add only stable defaults to the manifest; do not commit `status` or generated fields |
| App rejected by project | Namespace not in the AppProject | It's the union of tier component namespaces — check the component's `namespace` |
| Wave 1 syncs before CRDs exist | Missing/incorrect `sync-wave` | Prereq `-2`, operator/CRDs `0`, workloads `1` |
| OCI chart cannot vendor | Used `--repo` syntax or bad OCI path | Use `oci://` in `upstreamRepo`; verify `helm show chart <OCI-ref>` |
| Operator is Healthy but no workload exists | Operator chart only installs controller/CRDs | Add the product's wave-`1` custom-resource component (toggle) |
| Operator upgrade breaks CRs | CRD upgrade assumed to be a normal Helm sync | Review/apply CRDs using the upstream documented procedure |
| Later wave starts while the workload is still bootstrapping | Workload CRD has no Argo CD health check (Healthy on creation) | Add a Lua health check (see "Argo CD health checks for new CRDs") |
| `x509: certificate signed by unknown authority` between platform components | Client does not trust the platform CA | Label the namespace `platform.archistrate.dev/trust-bundle: "true"` and mount ConfigMap `platform-ca-bundle` |
| Webhook "connection refused" on first sync of a CR | The operator's webhook cert/pod is not ready yet | Transient — Argo CD sync retry absorbs it; keep CRs at a later wave than their operator |
| Config Job reports "update" on every run | Server adds defaults the payload omits | Declare the defaults in the payload (e.g. ISM action `retry`) |
| Workflow node `Error` "artifact storage is not configured" (main step succeeded) | `archiveLogs: true` without a working artifact repository | Check `artifactRepository` (kind: RustFS web identity: ServiceAccount opted in to `rustfs-web-identity` + `sa:` grant, CA `platform-ca-bundle`) |
| `CreateContainerConfigError` "image has non-numeric user … cannot verify user is non-root" | Image `USER` is a name, pod sets `runAsNonRoot` | Pin `runAsUser`/`runAsGroup` to the image's numeric IDs |
| SparkApplication stuck `ScheduledToRestart` / `SchedulingFailure` 422 "Duplicate value" | Pod template declares a port the operator/Spark already adds (`spark-connect`) | Remove it from the template; read `status.previousAttemptSummary` for the message |
