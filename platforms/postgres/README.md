# PostgreSQL platform (CloudNativePG)

Highly-available PostgreSQL on Kubernetes via [CloudNativePG](https://cloudnative-pg.io/)
(CNPG), delivered with **two Helm charts** — the **operator** and the
**cluster** — plus a thin layer of raw manifests for wiring the chart can't
express. Credentials come from an external vault through the
[External Secrets Operator](https://external-secrets.io/) (ESO).

This platform lives in the infrastructure monorepo. Nothing here is
environment-specific except the values files under
[`infrastructure/environments`](../../infrastructure/environments).

## Why two charts

Previously the operator was installed from a chart while the database was a
hand-written `Cluster` manifest. That split meant the cluster config drifted
from the upstream chart's schema and features. We now use **both** official
CNPG charts:

| Concern | Chart | Vendored at |
| --- | --- | --- |
| Operator (controller, CRDs, webhooks) | `cnpg/cloudnative-pg` | [`infrastructure/charts/cloudnative-pg-operator`](../../infrastructure/charts/cloudnative-pg-operator) |
| Cluster (`Cluster`, managed roles, `Database`s) | `cnpg/cluster` | [`infrastructure/charts/cloudnative-pg-cluster`](../../infrastructure/charts/cloudnative-pg-cluster) |

The `Cluster` CR, managed roles (`appdbadmin`, `mydbuser`), and the `mydb`
database are now **chart-managed** through values — not raw YAML.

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
│   │           ├── storage.yaml    networking.yaml   # kind only
└── releases/
    ├── <env>-postgres-operator.yaml            # ArgoCD Application (operator)
    └── <env>-postgres-cluster.yaml             # ArgoCD Application (cluster)

scripts/                                         # automation only, no manifests
├── staging/  mirror-charts.sh  mirror-images.sh  validate-helm.sh
├── argocd/   argocd-sync.sh
└── manual/   deploy-postgres.sh

platforms/postgres/                              # this doc + operational docs
├── README.md   docs/RUNBOOK.md

infrastructure/products/postgres/migrations/     # schema migration guide + SQL
└── MIGRATIONS.md
```

## Design decisions

- **Vendor, don't reference.** Both charts are unpacked into
  `infrastructure/charts/` and committed. ArgoCD renders them straight from the
  repo — no external chart repo or OCI dependency at sync time.
- **Images are mirrored to GHCR.** Container images are copied into your GHCR
  namespace and pinned by tag/digest in `infrastructure/images/**/images.yaml`.
- **Environments are directories, not branches.** `kind` (local),
  `dev`/`prod` (placeholders for AKS/EKS). Promotion changes only the values +
  release file for the target environment.
- **Chart-native where possible; raw only where necessary.** Roles/databases/
  bootstrap live in the cluster values. StorageClass/PVs (kind), ESO wiring,
  and kgateway networking stay as raw manifests.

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

```
postgres-rw.postgres.svc.cluster.local:5432   # read-write (primary)
postgres-ro.postgres.svc.cluster.local:5432   # read-only (replicas)
```

```bash
kubectl -n postgres port-forward svc/postgres-rw 5432:5432
PGPASSWORD=$(kubectl -n postgres get secret postgres-app -o jsonpath='{.data.password}' | base64 -d) \
  psql -h localhost -U appuser -d appdb
```

## Adding a database or role

1. Add a backing entry + `ExternalSecret` in
   [`infrastructure/environments/kind/postgres/manifests/external-secrets.yaml`](../../infrastructure/environments/kind/postgres/manifests/external-secrets.yaml).
2. Add the login role under `cluster.roles` and the database under `databases:`
   in each `infrastructure/environments/<env>/postgres/cluster-values.yaml`.
3. Schema changes (tables/indexes/grants) belong in application migrations —
   see [`infrastructure/products/postgres/migrations/MIGRATIONS.md`](../../infrastructure/products/postgres/migrations/MIGRATIONS.md).

## Related docs

- [`docs/RUNBOOK.md`](docs/RUNBOOK.md) — mirror / validate / deploy / rollback / promote.
- [`infrastructure/products/postgres/migrations/MIGRATIONS.md`](../../infrastructure/products/postgres/migrations/MIGRATIONS.md) — schema migration strategy.
- [`infrastructure/environments/kind/postgres/manifests/README.md`](../../infrastructure/environments/kind/postgres/manifests/README.md) — raw manifests.
- [`infrastructure/releases/README.md`](../../infrastructure/releases/README.md) — ArgoCD apps.
