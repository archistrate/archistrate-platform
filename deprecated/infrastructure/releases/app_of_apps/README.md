# ArgoCD releases

One ArgoCD `Application` manifest per **environment × component**. Most apps are
multi-source Applications: they render a vendored chart from
[`../charts`](../charts) with an environment-specific values file from
[`../environments`](../environments) (pulled via the `$values` ref). The
`postgres` product ships the CloudNativePG **operator only**; app-owned Postgres
clusters are delivered by each consuming app in its own namespace.

## Naming convention

```
<env>.yaml                       # ROOT app-of-apps      e.g. kind.yaml
<env>-<product>.yaml             # product app-of-apps   e.g. kind-postgres.yaml
<env>-<product>-<component>.yaml # component Application  e.g. kind-postgres-operator.yaml
```

`env` ∈ `kind`, `dev`, `prod`. The root has no hyphen; a product parent has one
hyphen; a component has two. Each component app pins its values to
`infrastructure/environments/<env>/<product>/<component>-values.yaml`.

## App-of-apps tree (enforced ordering)

Three tiers, each a directory source that renders the tier below:

```
<env>.yaml                 root   ─ include: <env>-*.yaml, exclude: <env>-*-*.yaml  → product parents
  └ <env>-postgres.yaml    parent ─ include: <env>-postgres-*.yaml                  → component apps
      └ <env>-postgres-operator.yaml    (wave 0)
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
(`argocd`, `cnpg-system`, `external-secrets`, `strimzi-system`, `kafka`, `kagent-system`, `kagent`, `argo-workflows-system`), and resource kinds.
The project must exist **before** its root app (which sets `project: <env>`):

- `scripts/bootstrap/deploy-argo-cd.sh` applies the kind project + root at bootstrap.
- `scripts/argocd/argocd-sync.sh <env>` applies the `<env>` project before the entrypoint.

## Current apps

| File | Chart | Values | Namespace | Wave |
| --- | --- | --- | --- | --- |
| `kind-argo-cd-server.yaml` | argo-cd | kind/deprecated/argo-cd/server-values.yaml | argocd | 0 |
| `kind-external-secrets-operator.yaml` | external-secrets | kind/external-secrets/operator-values.yaml | external-secrets | 0 |
| `kind-kafka-operator.yaml` | strimzi-kafka-operator | kind/kafka/values.yaml | strimzi-system | 0 |
| `kind-kafka-cluster.yaml` | kustomize | kind/kafka/manifests/cluster | kafka | 1 |
| `kind-postgres-operator.yaml` | cloudnative-pg-operator | kind/postgres/operator-values.yaml | cnpg-system | 0 |
| `dev-postgres-operator.yaml` | cloudnative-pg-operator | dev/postgres/operator-values.yaml | cnpg-system | 0 |
| `dev-kafka-operator.yaml` | strimzi-kafka-operator | dev/kafka/values.yaml | strimzi-system | 0 |
| `prod-postgres-operator.yaml` | cloudnative-pg-operator | prod/postgres/operator-values.yaml | cnpg-system | 0 |
| `prod-kafka-operator.yaml` | strimzi-kafka-operator | prod/kafka/values.yaml | strimzi-system | 0 |

Product parents: `kind-postgres.yaml`, `kind-external-secrets.yaml`, `kind-argo-cd.yaml`, `kind-kafka.yaml` (kind only).

> **Postgres is operator-only.** The CloudNativePG operator is cluster-wide;
> application-owned Postgres clusters are deployed by the application that needs
> them, into that application's own namespace (see keycloak / argo-workflows),
> reusing the vendored `cloudnative-pg-cluster` chart. There is no shared
> `postgres` namespace or shared cluster.

> **Hyphenated product names:** because `external-secrets` contains a hyphen, the
> root `kind.yaml` lists product parents **explicitly**
> (`include: "{kind-postgres.yaml,kind-external-secrets.yaml}"`) rather than using
> a `kind-*-*.yaml` exclude glob (which would misread the parent as a component).

## Bootstrap vs GitOps prerequisites

The postgres product ships only the CloudNativePG operator (cnpg-system). One
thing remains out-of-band because Argo CD cannot do it:
- [`scripts/bootstrap/deploy-postgres.sh`](../../scripts/bootstrap/deploy-postgres.sh)
  creates the `cnpg-system` namespace and the Argo CD controller RBAC (a
  namespace-scoped Argo CD can't grant itself access to a namespace before it
  exists).

The imperative, Argo CD-independent alternative
([`scripts/manual/deploy-postgres.sh`](../../scripts/manual/deploy-postgres.sh))
applies the prereq + operator directly. See
[`../environments/kind/postgres/manifests`](../environments/kind/postgres/manifests).

## Future components

Add `<env>-kafka.yaml`, `<env>-kagent.yaml`, `<env>-external-secrets.yaml` here
following the same pattern once those charts are vendored under `../charts`.

> Update `repoURL` in each Application if you fork this repo to a different
> GitHub org.
