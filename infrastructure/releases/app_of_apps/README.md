# ArgoCD releases

One ArgoCD `Application` manifest per **environment × component**. Most apps are
multi-source Applications: they render a vendored chart from
[`../charts`](../charts) with an environment-specific values file from
[`../environments`](../environments) (pulled via the `$values` ref). The
`postgres-migrations` app is a single **kustomize** source that builds the
bootstrap-SQL ConfigMap from [`../products/postgres/migrations`](../products/postgres/migrations).

## Naming convention

```
<env>.yaml                       # ROOT app-of-apps      e.g. kind.yaml
<env>-<product>.yaml             # product app-of-apps   e.g. kind-postgres.yaml
<env>-<product>-<component>.yaml # component Application  e.g. kind-postgres-operator.yaml
```

`env` ∈ `kind`, `dev`, `prod`. The root has no hyphen; a product parent has one
hyphen; a component has two. Each component app pins its values to
`infrastructure/environments/<env>/<product>/<component>-values.yaml` (or, for
migrations, the kustomize dir `infrastructure/products/postgres/migrations`).

## App-of-apps tree (enforced ordering)

Three tiers, each a directory source that renders the tier below:

```
<env>.yaml                 root   ─ include: <env>-*.yaml, exclude: <env>-*-*.yaml  → product parents
  └ <env>-postgres.yaml    parent ─ include: <env>-postgres-*.yaml                  → component apps
      ├ <env>-postgres-operator.yaml    (wave 0)
      ├ <env>-postgres-migrations.yaml  (wave 0)
      └ <env>-postgres-cluster.yaml     (wave 1)
```

Because each tier's children are resources *of* the tier above, ArgoCD honours
their `sync-wave` annotations across Applications — so wave 0 (operator +
migrations ConfigMap) becomes Healthy before wave 1 (cluster) syncs. The globs
match only the tier directly below (never the file itself), avoiding recursion.
New product parents are picked up **automatically** by the `dev`/`prod` roots
(glob-based). The `kind` root uses an **explicit** `directory.include` list, so a
new kind product parent must be added there by hand (see
[ADDING-A-PRODUCT.md](../ADDING-A-PRODUCT.md), step 7).

Bootstrap an entire environment by applying **only the root**:

```bash
kubectl apply -f infrastructure/releases/kind.yaml
# or: scripts/argocd/argocd-sync.sh kind   (auto-detects root → parent → children)
```

## AppProjects

Every Application is scoped to a per-environment `AppProject` (not `default`):
[`../projects/kind.yaml`](../projects/kind.yaml), `dev.yaml`, `prod.yaml`. A
project restricts the source repo, the allowed destination namespaces
(`argocd`, `cnpg-system`, `postgres`, `external-secrets`, `strimzi-system`, `kafka`, `kagent-system`, `kagent`, `argo-workflows-system`), and resource kinds.
The project must exist **before** its root app (which sets `project: <env>`):

- `scripts/bootstrap/deploy-argo-cd.sh` applies the kind project + root at bootstrap.
- `scripts/argocd/argocd-sync.sh <env>` applies the `<env>` project before the entrypoint.

## Current apps

| File | Chart | Values | Namespace | Wave |
| --- | --- | --- | --- | --- |
| `kind-argo-cd-server.yaml` | argo-cd | kind/argo-cd/server-values.yaml | argocd | 0 |
| `kind-external-secrets-operator.yaml` | external-secrets | kind/external-secrets/operator-values.yaml | external-secrets | 0 |
| `kind-kafka-operator.yaml` | strimzi-kafka-operator | kind/kafka/values.yaml | strimzi-system | 0 |
| `kind-kafka-cluster.yaml` | kustomize | kind/kafka/manifests/cluster | kafka | 1 |
| `kind-postgres-operator.yaml` | cloudnative-pg-operator | kind/postgres/operator-values.yaml | cnpg-system | 0 |
| `kind-postgres-storage.yaml` | directory | kind/postgres/manifests (storage.yaml) | postgres | 0 |
| `kind-postgres-secrets.yaml` | directory | kind/postgres/manifests (external-secrets.yaml) | postgres | 0 |
| `kind-postgres-networking.yaml` | directory | kind/postgres/manifests (networking.yaml) | postgres | 1 |
| `kind-postgres-migrations.yaml` | kustomize | products/postgres/migrations | postgres | 0 |
| `kind-postgres-cluster.yaml` | cloudnative-pg-cluster | kind/postgres/cluster-values.yaml | postgres | 1 |
| `dev-postgres-operator.yaml` | cloudnative-pg-operator | dev/postgres/operator-values.yaml | cnpg-system | 0 |
| `dev-kafka-operator.yaml` | strimzi-kafka-operator | dev/kafka/values.yaml | strimzi-system | 0 |
| `dev-postgres-migrations.yaml` | kustomize | products/postgres/migrations | postgres | 0 |
| `dev-postgres-cluster.yaml` | cloudnative-pg-cluster | dev/postgres/cluster-values.yaml | postgres | 1 |
| `prod-postgres-operator.yaml` | cloudnative-pg-operator | prod/postgres/operator-values.yaml | cnpg-system | 0 |
| `prod-kafka-operator.yaml` | strimzi-kafka-operator | prod/kafka/values.yaml | strimzi-system | 0 |
| `prod-postgres-migrations.yaml` | kustomize | products/postgres/migrations | postgres | 0 |
| `prod-postgres-cluster.yaml` | cloudnative-pg-cluster | prod/postgres/cluster-values.yaml | postgres | 1 |

Product parents: `kind-postgres.yaml`, `kind-external-secrets.yaml`, `kind-argo-cd.yaml`, `kind-kafka.yaml` (kind only).

> **Hyphenated product names:** because `external-secrets` contains a hyphen, the
> root `kind.yaml` lists product parents **explicitly**
> (`include: "{kind-postgres.yaml,kind-external-secrets.yaml}"`) rather than using
> a `kind-*-*.yaml` exclude glob (which would misread the parent as a component).

> **Cross-app wave ordering is enforced by the app-of-apps parent**
> (`<env>-postgres.yaml`). Applied standalone (without the parent), each child
> Application syncs independently and waves are not coordinated — but ordering
> is not strictly required for correctness either: if the migrations ConfigMap
> is not yet present, CNPG's bootstrap job retries until it appears (automated
> selfHeal converges).

The `postgres-migrations` ConfigMap is only *consumed* when you uncomment
`postInitApplicationSQLRefs` in the env's `postgres/cluster-values.yaml`; it is
harmless if left unreferenced.

## Bootstrap vs GitOps prerequisites

The postgres raw manifests are GitOps-managed: `kind-postgres-storage.yaml`
(StorageClass/PVs, wave 0), `kind-postgres-secrets.yaml` (ESO
`SecretStore`/`ExternalSecret`s, wave 0), and `kind-postgres-networking.yaml`
(`NetworkPolicy`/`TCPRoute`, wave 1). Two things remain out-of-band because
Argo CD cannot do them:
- [`scripts/bootstrap/deploy-postgres.sh`](../../scripts/bootstrap/deploy-postgres.sh)
  creates the `postgres` + `cnpg-system` namespaces and the Argo CD controller
  RBAC (a namespace-scoped Argo CD can't grant itself access to a namespace
  before it exists), and the PV host dirs are bind-mounted into the kind worker
  by `kind/kind-config.yaml` (via `kind/scripts/deploy-kind.sh`).
- The **vault backing Secret** (`postgres-local-vault`) that the ExternalSecrets
  read is filled by hand (or by a real vault).

The imperative, Argo CD-independent alternative
([`scripts/manual/deploy-postgres.sh`](../../scripts/manual/deploy-postgres.sh))
applies all of the above directly. See
[`../environments/kind/postgres/manifests`](../environments/kind/postgres/manifests).

## Future components

Add `<env>-kafka.yaml`, `<env>-kagent.yaml`, `<env>-external-secrets.yaml` here
following the same pattern once those charts are vendored under `../charts`.

> Update `repoURL` in each Application if you fork this repo to a different
> GitHub org.
