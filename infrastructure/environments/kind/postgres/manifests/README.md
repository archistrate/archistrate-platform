# Postgres raw manifests — kind

Resources that the `cloudnative-pg-cluster` Helm chart cannot express, applied
alongside the chart-managed `Cluster` for the **kind** environment. The Helm
charts own the operator and the `Cluster`/`Database`/managed-role objects;
everything here is the surrounding platform wiring.

| File | Purpose | Scope |
| --- | --- | --- |
| `namespace.yaml` | `postgres` namespace (labelled for NetworkPolicy selection). | All envs |
| `external-secrets.yaml` | ESO `SecretStore` + `ExternalSecret`s + local mock vault `Secret`. Materialises `postgres-app`, `postgres-app-admin`, `postgres-mydb`. | kind (local mock vault) |
| `storage.yaml` | Dedicated `StorageClass` (Retain) + 3 static local PVs pinned to the KIND worker. | **kind only** |
| `networking.yaml` | `NetworkPolicy` (default-deny), `ReferenceGrant`, kgateway `TCPRoute`. | kind / envs with kgateway |

## Apply order

1. `namespace.yaml`
2. `external-secrets.yaml` (requires the External Secrets Operator already installed)
3. `storage.yaml` (kind only — dev/prod use a cloud `StorageClass`)
4. Operator chart → Cluster chart (via ArgoCD or `scripts/manual/deploy-postgres.sh`)
5. `networking.yaml` (requires the CNPG `Cluster` Services + kgateway present)

> **dev/prod:** these environments keep their own manifests under
> `infrastructure/environments/<env>/postgres/manifests/`. They skip
> `storage.yaml` (set `cluster.storage.storageClass` in `../cluster-values.yaml`
> instead) and swap the ESO `SecretStore` for a real vault provider.

## Managed roles & databases

Managed roles (`appdbadmin`, `mydbuser`) and the `mydb` database are **not** raw
manifests — they are declared natively in the cluster chart values
(`cluster.roles` and `databases:` in [`../cluster-values.yaml`](../cluster-values.yaml)).
Add new roles/databases there, and add the matching backing-secret entry +
`ExternalSecret` in `external-secrets.yaml`.
