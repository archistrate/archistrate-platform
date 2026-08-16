# Postgres raw manifests — prod

Environment-specific raw manifests the `cloudnative-pg-cluster` chart cannot
express. Seeded starters below — finish the TODOs before deploying to a managed
cluster (AKS/EKS).

| File | Purpose | Status for prod |
| --- | --- | --- |
| `namespace.yaml` | `postgres` namespace (labelled for NetworkPolicy). | Ready. |
| `external-secrets.yaml` | ESO `SecretStore` (cloud vault) + `ExternalSecret`s. | Starter — fill in vault URL/region + workload-identity/IRSA TODOs; restrict to the prod identity. |
| `storage.yaml` | — | **Not used.** prod uses dynamic provisioning via a cloud `StorageClass` set in `../cluster-values.yaml`. |
| `networking.yaml` | NetworkPolicy / TCPRoute. | Add only if the environment runs kgateway; otherwise replace with your ingress model. |

The `external-secrets.yaml` keeps the SecretStore name (`postgres-local`) and the
`ExternalSecret`s identical to kind for portability — only the provider block +
auth differ (Azure Key Vault active, AWS Secrets Manager commented). Store each
credential in the vault as a JSON secret `{ "username": ..., "password": ... }`.
See [`../../../kind/postgres/manifests`](../../../kind/postgres/manifests) for the
kind (mock-vault) reference.
