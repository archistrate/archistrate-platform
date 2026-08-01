# PostgreSQL (CloudNativePG) on KIND — CI mirror + CD

This directory deploys a highly-available PostgreSQL cluster using
[CloudNativePG](https://cloudnative-pg.io/) (CNPG), with credentials sourced
from an external vault via the [External Secrets Operator](https://external-secrets.io/)
(ESO).

> **ESO is a prerequisite, not part of this stack.** The External Secrets
> Operator is shared, cluster-wide infrastructure and is deployed independently
> at [`../external-secrets`](../external-secrets). Install it once before
> deploying postgres. This stack only defines the postgres-specific
> `SecretStore`/`ExternalSecret` in [`external-secrets.yaml`](external-secrets.yaml).

## Design decision: mirror, don't vendor

Charts and images are **not** copied into [`helm/charts/`](../../../../helm/charts).
Instead, a GitHub Actions workflow mirrors them into **your** GitHub Container
Registry (GHCR), and both the local KIND scripts and (later) ArgoCD pull from
there. Benefits:

- Single source of truth: [`variables.yaml`](variables.yaml) + the pipeline.
- No large vendored charts/images bloating git history.
- ArgoCD can consume the OCI charts directly from GHCR.
- Version bumps = edit one file, commit.

> The existing `helm/charts/` vendoring for the legacy `kagent` flow is
> unchanged; this stack intentionally uses the mirror-based approach.

## Files

| File | Purpose |
| --- | --- |
| [`variables.yaml`](variables.yaml) | Versions + registry names (single source of truth). |
| [`../../../../.github/workflows/mirror-postgres.yml`](../../../../.github/workflows/mirror-postgres.yml) | CI: mirror charts + images → GHCR. |
| [`external-secrets.yaml`](external-secrets.yaml) | Postgres-specific ESO `SecretStore` + `ExternalSecret` (vault placeholders). |
| [`postgres-cluster.yaml`](postgres-cluster.yaml) | CNPG `Cluster` using the mirrored image + synced secrets. |
| [`deploy-postgres.sh`](deploy-postgres.sh) | Deploy the stack to KIND (requires ESO already installed). |
| [`argocd-application.yaml`](argocd-application.yaml) | CD placeholder for ArgoCD (commented). |

## 1. Configure the registry (required placeholder)

Edit [`variables.yaml`](variables.yaml) and replace the placeholder:

```yaml
registry:
  target: "ghcr.io/<REGISTRY_NAMESPACE>"   # e.g. ghcr.io/senglehardt
```

`<REGISTRY_NAMESPACE>` is your GitHub org/user. Charts are mirrored under
`<target>/charts/...` and images under `<target>/images/...`.

## 2. Mirror artifacts to GHCR (CI)

The [`mirror-postgres`](../../../../.github/workflows/mirror-postgres.yml)
workflow runs automatically when `variables.yaml` changes, or manually via
**Actions → mirror-postgres → Run workflow**.

- Uses the built-in `GITHUB_TOKEN` to push to `ghcr.io/<owner>/*`.
- If `registry.target` is a **different** org than this repo, create a PAT with
  `write:packages` and replace the login step's token with a repo secret
  (e.g. `secrets.GHCR_PAT`).
- Make the resulting GHCR packages accessible to the KIND host (public, or
  `docker/helm login` on your machine).

To bump versions, edit the relevant `version`/`tag` in `variables.yaml` and
commit — the pipeline republishes automatically.

> **Operator image is pulled from the mirror.** The `cloudnative-pg` chart
> normally pulls the operator image from upstream. [`deploy-postgres.sh`](deploy-postgres.sh)
> overrides `image.repository`/`image.tag` so the operator is pulled from your
> GHCR mirror instead, pinned to `images.cnpgOperator.tag` in `variables.yaml`.

> **When bumping the CNPG operator chart**, set `images.cnpgOperator.tag` to the
> operator version that the new chart release actually ships (its `appVersion`),
> not just "latest". The chart's default `image.tag` is its `appVersion`; if the
> mirrored tag doesn't match what the chart expects you may run a mismatched
> operator. Check the chart release notes / `appVersion` before bumping. The
> same applies to `images.postgres.tag` — align it with a PostgreSQL version the
> operator release supports (each release documents its default and supported
> PostgreSQL versions).

## 3. Configure PostgreSQL credentials (External Secrets)

Ensure the External Secrets Operator is installed first (shared infra):

```bash
../external-secrets/deploy-external-secrets.sh
```

Real credentials never live in git. Edit [`external-secrets.yaml`](external-secrets.yaml)
and fill in the `<...>` placeholders for your vault backend:

- `SecretStore.spec.provider` — point at your vault (example uses HashiCorp
  Vault with Kubernetes auth; swap for AWS/GCP/Azure/1Password as needed).
- `remoteRef.key` / `property` — the vault paths holding `username`/`password`.

ESO then materializes two Kubernetes secrets consumed by the cluster:

| Secret | Type | Used by |
| --- | --- | --- |
| `postgres-superuser` | `kubernetes.io/basic-auth` | CNPG `superuserSecret` |
| `postgres-app` | `kubernetes.io/basic-auth` | CNPG `bootstrap.initdb.secret` |

Adjust database/owner names in [`postgres-cluster.yaml`](postgres-cluster.yaml)
(`bootstrap.initdb.database` / `owner`), instance count, and storage size to fit
your needs.

## 4. Deploy to a local KIND cluster

```bash
# From this directory. Ensure a KIND cluster is running first:
#   ../deploy-kind.sh
# ...and the External Secrets Operator is installed (shared infra):
#   ../external-secrets/deploy-external-secrets.sh

# Log in so the KIND host can pull the mirrored GHCR artifacts:
helm registry login ghcr.io -u <github-user>

./deploy-postgres.sh
```

The script:

1. Verifies the External Secrets Operator is present (fails fast if not).
2. Installs the CloudNativePG operator (mirrored chart, mirrored image).
3. Creates the `postgres` namespace and applies the ESO manifests.
4. Renders `postgres-cluster.yaml` (substituting your registry + version) and applies it.
5. Waits for the cluster to become `Ready`.

## 5. Access PostgreSQL

In-cluster service endpoints:

```
postgres-rw.postgres.svc.cluster.local:5432   # read-write (primary)
postgres-ro.postgres.svc.cluster.local:5432   # read-only (replicas)
```

For local `psql` access, port-forward the read-write service:

```bash
kubectl -n postgres port-forward svc/postgres-rw 5432:5432
# then, in another shell:
PGPASSWORD=$(kubectl -n postgres get secret postgres-app -o jsonpath='{.data.password}' | base64 -d) \
  psql -h localhost -U appuser -d appdb
```

## 6. Update / redeploy

```bash
# Change a version in variables.yaml, commit (CI mirrors the new artifact), then:
./deploy-postgres.sh   # helm upgrade --install is idempotent
```

## 7. ArgoCD (CD) — later

CI ends at "artifacts in GHCR." ArgoCD takes over deployment. See
[`argocd-application.yaml`](argocd-application.yaml) for two starter patterns
(raw manifests vs. Helm-from-OCI) and wire it up after running
[`../deploy-argo-cd.sh`](../deploy-argo-cd.sh).

## Troubleshooting

```bash
kubectl -n postgres get cluster,pods,externalsecret,secret
kubectl -n postgres describe cluster postgres
kubectl -n external-secrets logs deploy/external-secrets   # ESO sync issues
```

- Cluster stuck not-ready → check that ESO synced `postgres-superuser`/`postgres-app`
  (vault config in `external-secrets.yaml`).
- Image pull errors → confirm the KIND host is logged in to GHCR and the mirror
  workflow succeeded.
