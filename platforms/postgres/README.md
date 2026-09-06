# PostgreSQL platform (CloudNativePG)

Highly-available PostgreSQL on Kubernetes via [CloudNativePG](https://cloudnative-pg.io/)
(CNPG). The shared `postgres` product ships the **operator only** (cluster-wide,
in `cnpg-system`). Databases are **owned by the application that needs them**:
each consuming app deploys its own CNPG `Cluster` into its own namespace, reusing
the vendored **cluster** chart, and sources credentials from a vault through the
[External Secrets Operator](https://external-secrets.io/) (ESO). There is no
shared `postgres` namespace or shared cluster.

This platform lives in the infrastructure monorepo. Nothing here is
environment-specific except the values files under
[`infrastructure/environments`](../../infrastructure/environments).

## Two charts, two owners

| Concern | Chart | Vendored at | Owned by |
| --- | --- | --- | --- |
| Operator (controller, CRDs, webhooks) | `cnpg/cloudnative-pg` | [`infrastructure/charts/cloudnative-pg-operator`](../../infrastructure/charts/cloudnative-pg-operator) | the shared `postgres` product |
| Cluster (`Cluster`, managed roles, `Database`s) | `cnpg/cluster` | [`infrastructure/charts/cloudnative-pg-cluster`](../../infrastructure/charts/cloudnative-pg-cluster) | each consuming app (e.g. keycloak, argo-workflows) |

The operator is installed once and watches all namespaces. Each application's
`Cluster` CR, managed roles, and databases are chart-managed through that app's
own values (see `environments/<env>/keycloak/db-cluster-values.yaml` and
`environments/<env>/argo-workflows/postgres-cluster-values.yaml`).

## Repository layout

```
infrastructure/
├── charts/
│   ├── cloudnative-pg-operator/     # vendored operator chart (unpacked source)
│   └── cloudnative-pg-cluster/      # vendored cluster chart (unpacked source)
├── images/
│   ├── cloudnative-pg-operator/images.yaml   # operator image tag + digest
│   └── cloudnative-pg-cluster/images.yaml     # postgres image tag + digest
├── environments/
│   ├── kind/  ├── dev/  └── prod/
│   │   └── postgres/
│   │       ├── operator-values.yaml            # operator chart overrides
│   │       ├── cluster-values.yaml             # cluster chart config
│   │       └── manifests/                      # raw manifests (see its README)
│   │           ├── namespace.yaml  external-secrets.yaml
```
infrastructure/
├── charts/
│   ├── cloudnative-pg-operator/     # vendored operator chart (unpacked source)
│   └── cloudnative-pg-cluster/      # vendored cluster chart (reused per app)
├── images/
│   ├── cloudnative-pg-operator/images.yaml   # operator image tag + digest
│   └── cloudnative-pg-cluster/images.yaml     # postgres image tag + digest
├── environments/
│   ├── kind/  ├── dev/  └── prod/
│   │   └── postgres/
│   │       ├── operator-values.yaml            # operator chart overrides
│   │       └── manifests/prereq/               # cnpg-system namespace + Argo CD RBAC
└── releases/
    └── <env>-postgres-operator.yaml            # ArgoCD Application (operator)

scripts/                                         # automation only, no manifests
├── staging/  mirror-charts.sh  mirror-images.sh  validate-helm.sh
├── argocd/   argocd-sync.sh
└── manual/   deploy-postgres.sh

platforms/postgres/                              # this doc + operational docs
├── README.md   docs/RUNBOOK.md   docs/MIGRATIONS.md
```

## Design decisions

- **Operator is shared, clusters are per-app.** The CNPG operator is installed
  once (cluster-wide) by the `postgres` product; each application owns its own
  `Cluster` in its own namespace using the reused cluster chart.
- **Vendor, don't reference.** Both charts are unpacked into
  `infrastructure/charts/` and committed. ArgoCD renders them straight from the
  repo — no external chart repo or OCI dependency at sync time.
- **Images are mirrored to GHCR.** Container images are copied into your GHCR
  namespace and pinned by tag/digest in `infrastructure/images/**/images.yaml`.
- **Environments are directories, not branches.** `kind` (local),
  `dev`/`prod` (placeholders for AKS/EKS). Promotion changes only the values +
  release file for the target environment.

## Quick start (kind)

```bash
# 1. Ensure a kind cluster is running and ESO is installed (shared infra).
# 2. Log in so the host can pull mirrored GHCR artifacts:
helm registry login ghcr.io -u <github-user>

# 3. Deploy both charts + raw manifests:
scripts/manual/deploy-postgres.sh kind
```

For the GitOps path (ArgoCD) and dev/prod promotion, see
[`docs/RUNBOOK.md`](docs/RUNBOOK.md).

## Mirror + validate

```bash
scripts/staging/mirror-charts.sh          # re-vendor charts pinned in registry.yaml
scripts/staging/mirror-images.sh          # mirror images to GHCR + record digests
scripts/staging/validate-helm.sh          # helm lint + template + values YAML checks
```

CI runs the same steps — see
[`.github/workflows`](../../.github/workflows): `mirror-charts.yml`,
`mirror-images.yml`, `helm-validate.yml`.

## Access PostgreSQL

Each app-owned cluster exposes its own in-cluster services in the app's
namespace, e.g. keycloak:

```
keycloak-db-rw.keycloak.svc.cluster.local:5432   # read-write (primary)
keycloak-db-ro.keycloak.svc.cluster.local:5432   # read-only (replicas)
```

```bash
kubectl -n keycloak port-forward svc/keycloak-db-rw 5432:5432
```

## Adding a database or role (app-owned cluster)

Databases live in the namespace of the application that owns them. Using
keycloak as the worked example:

1. Add a backing entry + `ExternalSecret` in the app's manifests, e.g.
   [`infrastructure/environments/kind/keycloak/manifests/db-secrets.yaml`](../../infrastructure/environments/kind/keycloak/manifests/db-secrets.yaml).
2. Add the login role under `cluster.roles` and the database under `databases:`
   in the app's `db-cluster-values.yaml`.
3. Schema changes (tables/indexes/grants) belong in application migrations —
   see [`docs/MIGRATIONS.md`](docs/MIGRATIONS.md).

## Related docs

- [`docs/RUNBOOK.md`](docs/RUNBOOK.md) — mirror / validate / deploy / rollback / promote.
- [`docs/MIGRATIONS.md`](docs/MIGRATIONS.md) — schema migration strategy.
- [`infrastructure/environments/kind/postgres/manifests/README.md`](../../infrastructure/environments/kind/postgres/manifests/README.md) — operator prereq.
- [`infrastructure/releases/README.md`](../../infrastructure/releases/README.md) — ArgoCD apps.
