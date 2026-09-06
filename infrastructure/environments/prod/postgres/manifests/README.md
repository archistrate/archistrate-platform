# Postgres raw manifests — prod

The `postgres` product ships the **CloudNativePG operator only**. The operator is
cluster-wide; application-owned Postgres clusters are deployed by the application
that needs them, into that application's own namespace, reusing the vendored
`cloudnative-pg-cluster` chart. There is no shared `postgres` namespace or shared
cluster.

| File | Purpose | Status for prod |
| --- | --- | --- |
| `argocd-rbac.yaml` | Argo CD application-controller namespaced admin in `cnpg-system`. | Ready. |

> Per-application clusters carry their own namespace, `SecretStore`/
> `ExternalSecret`, storage class, and networking.
