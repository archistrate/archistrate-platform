# Postgres raw manifests — prod

The `postgres` product ships the **CloudNativePG operator only**. The operator is
cluster-wide; application-owned Postgres clusters are deployed by the application
that needs them, into that application's own namespace, reusing the vendored
`cloudnative-pg-cluster` chart. There is no shared `postgres` namespace or shared
cluster.

| File | Purpose | Status for prod |
| --- | --- | --- |
| `prereq/namespaces.yaml` | `cnpg-system` namespace (sync-wave `-3`). | Ready. |
| `prereq/argocd-rbac.yaml` | Argo CD application-controller namespaced admin in `cnpg-system` (sync-wave `-2`). | Ready. |

> Per-application clusters carry their own namespace, `ExternalSecret` (sourced
> from the shared `aws-secrets-manager` ClusterSecretStore), `gp3` storage class,
> and networking.
