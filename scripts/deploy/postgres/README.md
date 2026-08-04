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

## Files

| File | Purpose |
| --- | --- |
| [`variables.yaml`](variables.yaml) | Shared CNPG chart + image versions and registry (single source of truth, all environments). |
| `<env>/values/values.yaml` | Per-environment CNPG operator **overrides only** (`kind`, `dev`, `prod`). |
| [`../../../../.github/workflows/mirror-postgres.yml`](../../../../.github/workflows/mirror-postgres.yml) | CI: mirror charts + images → GHCR (main, `mirror/**`, `release/**`, or manual). |
| [`external-secrets.yaml`](external-secrets.yaml) | Postgres-specific ESO `SecretStore` + `ExternalSecret` (vault placeholders). |
| [`postgres-cluster.yaml`](postgres-cluster.yaml) | CNPG `Cluster` using the mirrored image + synced secrets. |
| [`postgres-storage.yaml`](postgres-storage.yaml) | KIND-only dedicated StorageClass + PVs (Retain). |
| [`postgres-databases.yaml`](postgres-databases.yaml) | Extra databases via the CNPG `Database` CRD. |
| [`deploy-postgres.sh`](deploy-postgres.sh) | Install/upgrade the stack for an environment from the mirror. |
| [`validate-helm.sh`](validate-helm.sh) | Snapshot current-release vs. new-chart operator values before an upgrade. |
| [`helm-diff.sh`](helm-diff.sh) | Render the operator manifest delta an upgrade would apply (plugin + fallback). |
| [`RUNBOOK.md`](RUNBOOK.md) | Step-by-step publish / compare / deploy / rollback / promote procedures. |
| [`argocd-application.yaml`](argocd-application.yaml) | CD placeholder for ArgoCD (commented). |

## End-to-end release flow

Two decoupled pipelines: **artifacts** (versioned, mirrored to GHCR, immutable)
and **config** (which version + values each environment runs, tracked in git).
Promotion re-points config at an already-published artifact — it never rebuilds.
`kind`/`dev`/`prod` are **environments (directories)**, not git branches.

```mermaid
flowchart LR
    A[Bump version in variables.yaml] --> B[Push mirror/** branch]
    B --> C[CI mirrors chart + images to GHCR]
    C --> D[validate-helm.sh + helm-diff.sh: review]
    D --> E[deploy-postgres.sh kind]
    E --> F[Verify cluster Ready in kind]
    F --> G[PR to main records validated version]
    G --> H[deploy dev: same artifact]
    H --> I[deploy prod: same artifact/digest]
```

1. **Bump** the shared version in [`variables.yaml`](variables.yaml).
2. **Publish** the artifact to GHCR by pushing a `mirror/**` (or `release/**`)
   branch, or via manual dispatch — no merge to `main` required to test.
3. **Compare** before applying: `./validate-helm.sh kind` then `./helm-diff.sh kind`.
4. **Deploy** to kind: `./deploy-postgres.sh kind`, then verify.
5. **Record** by merging the PR to `main`.
6. **Promote** the same artifact to `dev`, then `prod`, changing only the target
   environment (see [`RUNBOOK.md`](RUNBOOK.md)).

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

For local KIND development, the default manifest in [`external-secrets.yaml`](external-secrets.yaml)
uses a Kubernetes-backed `SecretStore` that reads from a normal Kubernetes
`Secret` in the `postgres` namespace. That gives you a simple local "vault"
while keeping the PostgreSQL deployment unchanged.

Edit the values in the `postgres-local-vault` Secret in [`external-secrets.yaml`](external-secrets.yaml)
and replace the example credentials with your own local values:

- `stringData.superuser-username` / `superuser-password`
- `stringData.app-username` / `app-password`

When you are ready to move to Azure Key Vault (or another provider), keep the
`ExternalSecret` resources as-is and swap only the `SecretStore.spec.provider`
block in [`external-secrets.yaml`](external-secrets.yaml).

ESO then materializes two Kubernetes secrets consumed by the cluster:

| Secret | Type | Used by |
| --- | --- | --- |
| `postgres-superuser` | `kubernetes.io/basic-auth` | CNPG `superuserSecret` |
| `postgres-app` | `kubernetes.io/basic-auth` | CNPG `bootstrap.initdb.secret` |

Adjust database/owner names in [`postgres-cluster.yaml`](postgres-cluster.yaml)
(`bootstrap.initdb.database` / `owner`), instance count, and storage size to fit
your needs.

## 4. Deployment flow (end-to-end)

The deployment is a small pipeline of three distinct stages:

1. Artifact publication: CI mirrors the CNPG Helm chart plus the operator and
   PostgreSQL container images into GHCR.
2. Platform bootstrap: the local deploy script uses Helm to install the CNPG
   operator from GHCR, and the operator pod pulls its container image from the
   same registry using the GHCR image-pull secret.
3. Secret-driven database startup: ESO watches the postgres-specific
   `SecretStore`/`ExternalSecret` resources, reads the backing secret (or vault
   entry), and materializes the Kubernetes Secrets that CNPG consumes for the
   superuser and application bootstrap credentials.

The sequence looks like this:

```mermaid
sequenceDiagram
    participant CI as GitHub Actions
    participant GHCR as GHCR
    participant Helm as Helm / deploy-postgres.sh
    participant K8s as KIND Cluster
    participant ESO as External Secrets Operator
    participant Vault as Backing Secret / Vault
    participant CNPG as CloudNativePG Operator
    participant Pods as Postgres Pods

    CI->>GHCR: Mirror CNPG chart + operator image + postgres image
    Helm->>GHCR: Pull CNPG chart and operator image
    Helm->>K8s: Install CNPG operator
    K8s->>GHCR: Pull operator image using GHCR pull secret
    CNPG->>K8s: Create postgres namespace, service account, Cluster CR
    ESO->>Vault: Read backing secret values
    Vault-->>ESO: Return username/password data
    ESO->>K8s: Materialize postgres-superuser and postgres-app Secrets
    CNPG->>Pods: Start bootstrap/initdb pods
    K8s->>GHCR: Pull postgres container image
    Pods->>K8s: Use ESO-managed Secrets for initdb and superuser access
```

That is the path from the mirrored chart/image artifacts, through Helm and the
operator, into the actual database bootstrap and secret injection workflow.

## 5. Deploy to a local KIND cluster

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

## 6. Access PostgreSQL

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

## 7. Update / redeploy

```bash
# Change a version in variables.yaml, commit (CI mirrors the new artifact), then:
./deploy-postgres.sh   # helm upgrade --install is idempotent
```

## 8. ArgoCD (CD) — later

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


## Production hardening

The items below are implemented in the current manifests unless noted.

### No superuser
`enableSuperuserAccess: false` is set in [`postgres-cluster.yaml`](postgres-cluster.yaml).
Connect as `appuser` (owner of `appdb`) or `appdbadmin` (admin role) — not as
the built-in `postgres` superuser. DBeaver connection: `host=localhost port=5432
dbname=appdb user=appuser` with the password from `postgres-app`.

### Dedicated app-admin role
`appdbadmin` is defined as a CNPG managed role in `postgres-cluster.yaml`. CNPG
creates the PostgreSQL role on cluster init and keeps its password in sync with
the `postgres-app-admin` Kubernetes Secret (materialised by ESO). Bootstrap SQL
grants `appdbadmin` full schema privileges on `appdb` via `postInitSQL`.

| Role | Privileges | Used for |
| --- | --- | --- |
| `appuser` | owner of `appdb` | application connections |
| `appdbadmin` | DDL on `appdb` schema | migrations, admin tasks |

### TLS enforcement
`pg_hba` is configured to require SSL for all TCP connections (`hostssl`). Local
Unix-socket connections (used internally by CNPG) use peer auth. DBeaver should
be set to `sslmode=require` (or `verify-full` with the CNPG CA cert in
production).

### Secret rotation
ExternalSecrets refresh every `15m`. To rotate a credential, update the value
in the backing vault (`postgres-local-vault` locally, or the cloud key vault
entry in production) and ESO will propagate the change to the Kubernetes Secret
within 15 minutes. CNPG picks up managed-role password changes automatically.

### RBAC
- The ESO service account (`external-secrets-postgres`) has a scoped Role that
  limits reads to the backing vault Secret only.
- A separate `postgres-app-secret-reader` Role is defined in
  [`external-secrets.yaml`](external-secrets.yaml) — bind this to your
  application's service account so it can read only `postgres-app`, not all
  Secrets in the namespace.
- Review the bound roles for any application that connects to postgres and grant
  only what is needed.

### NetworkPolicy
A `NetworkPolicy` in [`postgres-cluster.yaml`](postgres-cluster.yaml) restricts
ingress to postgres pods to:
- Internal CNPG replication traffic (pod-to-pod within the cluster)
- The CNPG operator (`cnpg-system` namespace)
- The kgateway proxy (`kgateway-system` namespace)

All other ingress to port 5432 is denied by default.

### Persistent storage
- Local KIND: `storageClass: standard` (alias for `rancher.io/local-path`).
  Example StorageClass definition: [`/home/steve/repos/devenv/kind/sc-local-path.yaml`](../../../../kind/sc-local-path.yaml).
- Production (AKS): swap `storageClass` to `managed-premium` or your preferred
  cloud StorageClass. No other changes required.

### Backup and recovery
Not yet implemented. CNPG natively supports scheduled backups to S3-compatible
storage and Azure Blob (ADLS). When ready, add a `ScheduledBackup` resource
pointing to an `ObjectStore` configured via ESO-managed credentials. Recovery
from backup is a first-class CNPG operation.

### Integration with a cloud key vault
Swap the `SecretStore.spec.provider` block in
[`external-secrets.yaml`](external-secrets.yaml) from `kubernetes` (local mock
vault) to `azurekv`, `aws`, or `vault`. The `ExternalSecret` resources and the
`Cluster` manifest are unchanged — only the provider configuration changes.

### Future items
- Review what secrets Kagent and other platform applications expose, and ensure
  those workloads use scoped service accounts rather than the default SA.
- Review other production deployments for superuser usage and migrate them to
  scoped roles.


### Production Hardening Requirements
* Review what gets shipped with Kagent and other applications
* Review other production deployments - are they using superuser?
* RBAC
* No Superuser
* Persistent storage:
  * Local KIND testing:
    * Storage class - rancher.io/local-path - "standard"
    * Example: /home/steve/repos/devenv/kind/sc-local-path.yaml
* If you still need admin access later, create a separate non-superuser admin role with only the permissions required, instead of using the built-in superuser.
* a dedicated app-admin role
* stronger RBAC
* TLS enforcement
* and a stricter secret rotation strategy.
* Integration between Pods and Cloud Key Vault

* Backup and recovery to s3 or ADLS
