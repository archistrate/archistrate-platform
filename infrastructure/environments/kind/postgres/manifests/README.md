# Postgres raw manifests — kind

The `postgres` product ships the **CloudNativePG operator only**. The operator is
cluster-wide, so application-owned Postgres clusters are deployed by the
application that needs them, into that application's own namespace (see
`environments/kind/keycloak/db-cluster-values.yaml` and
`environments/kind/argo-workflows/postgres-cluster-values.yaml`). There is no
shared `postgres` namespace or shared cluster.

| Path | Purpose | Scope |
| --- | --- | --- |
| `prereq/namespaces.yaml` | `cnpg-system` operator namespace (sync-wave -3). | All envs |
| `prereq/argocd-rbac.yaml` | Argo CD application-controller namespaced admin in `cnpg-system` (sync-wave -2). | All envs |

## Apply order

1. `prereq/namespaces.yaml` (creates `cnpg-system`)
2. `prereq/argocd-rbac.yaml`
3. Operator chart (via ArgoCD or `scripts/manual/deploy-postgres.sh`)

> **Application clusters.** Each consumer owns its own CNPG `Cluster` (and the
> surrounding `SecretStore`/`ExternalSecret`, storage, and networking) inside its
> own namespace, reusing the vendored `cloudnative-pg-cluster` chart.
