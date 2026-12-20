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

## Backups and restore (kind)

Open-source CNPG backup is the **Barman Cloud plugin** (CNPG-I; the in-tree
`barmanObjectStore` is deprecated). It runs next to the operator in
`cnpg-system` (`kind-postgres-barman-cloud`) and injects a sidecar into the
instance pods of every cluster that enables it. Every app-owned cluster
(`keycloak-db`, `kagent-db`, `grafana-db`, `polaris-db`, `substrate-db`,
`agentregistry-db`)
archives WAL **continuously**, and takes a base backup when it is created
(`ScheduledBackup immediate`) and daily at 03:00 UTC, kept for 7 days. Backups
go to its own bucket `cnpg-<cluster>` in the kind S3 stand-in
([RustFS](../rustfs/README.md)) over HTTPS, with **no keys**. The rustfs tier's
built-in MutatingAdmissionPolicy injects a ServiceAccount token (audience
`rustfs-sts`) and the AWS SDK settings into the Barman sidecar, as the EKS Pod
Identity webhook would. Its AWS SDK exchanges them for 1h credentials at
RustFS STS (`s3.inheritFromIAMRole: true`). The cluster chart is unmodified. RustFS allows the token of
`system:serviceaccount:<ns>:<cluster>` on that bucket only, the same model as
IRSA / Pod Identity in dev/prod.
Settings: `backups:` / `recovery:` in each `<tier>/db-cluster-values.yaml`.
Each also sets `cluster.annotations` `argocd.argoproj.io/hook-delete-policy:
HookFailed`. The chart's ObjectStore is a Helm hook, and with Argo CD's default
policy a second RollingSync sync of the same app (argoproj/argo-cd#21502)
deletes it without re-creating it, which leaves the Cluster unable to bootstrap.

**Generations.** A cluster may never archive into another cluster's WAL
folder, so each cluster *lifetime* gets its own archive folder (plugin
`serverName`) `<cluster>-<UTC timestamp>`.
[cnpg-backups.sh](../../scripts/bootstrap/cnpg-backups.sh) sets it, and
`mode: recovery` when restoring, as helm `valuesObject` on the database's Argo
CD Application. The ApplicationSets ignore that field
(`ignoreApplicationDifferences`).

**Restore on bootstrap** (automatic). `kind/scripts/deploy-kind-argocd.sh`
still wipes the database PVs. Before Argo CD creates any database,
`scripts/argocd/deploy-applicationsets.sh` runs `cnpg-backups.sh bootstrap`.
Each cluster with a **completed** base backup in host storage
(`local_mount/rustfs-data`) is created in recovery mode from its newest
generation, replaying WAL to the end of the archive. It then archives to a new
generation. `CNPG_RESTORE=0` starts every database empty (the lakehouse in
RustFS is kept either way). Restored
data only works with the credentials it was written with, so the local vaults
are persisted too ([local-vaults.sh](../../scripts/bootstrap/local-vaults.sh),
`local_mount/local-vaults`). This is the kind analog of AWS Secrets Manager
outliving the cluster. CNPG resets the owner's password from its app Secret,
and the kagent/substrate setup Jobs re-apply their role passwords.

**On command.**

```bash
scripts/bootstrap/cnpg-backups.sh status                  # generation, mode, archiving, last backup
scripts/bootstrap/cnpg-backups.sh backup all              # base backup; waits until its end WAL is archived
scripts/bootstrap/cnpg-backups.sh restore polaris-db      # newest point of its own archive
scripts/bootstrap/cnpg-backups.sh restore kagent-db --target-time 2026-11-28T21:00:00Z   # PITR
scripts/bootstrap/cnpg-backups.sh restore keycloak-db --from keycloak-db-20261120T030000Z
```

`restore` is destructive. It sets the recovery values, deletes the Cluster with
a foreground cascade (pods and PVCs first), empties its local PVs and makes
them Available. Argo CD then re-creates the cluster in recovery mode. Restore
consumers that share state with a database together: Polaris with its
lakehouse files, Substrate with its `ate-snapshots`. Keycloak: the master admin
and the operator's service account come back with the database. Their
credentials are the committed kind mock values, so they still match.

dev/prod: not wired yet. Use the same plugin with an S3 bucket per cluster and a
Pod Identity role (`s3.inheritFromIAMRole`). A restore there is a reviewed
change to the cluster values, not this script.

## Related docs

- [`docs/RUNBOOK.md`](docs/RUNBOOK.md) — mirror / validate / deploy / rollback / promote.
- [`docs/MIGRATIONS.md`](docs/MIGRATIONS.md) — schema migration strategy.
- [`infrastructure/environments/kind/postgres/manifests/README.md`](../../infrastructure/environments/kind/postgres/manifests/README.md) — operator prereq.
- [`infrastructure/releases/README.md`](../../infrastructure/releases/README.md) — ArgoCD apps.
