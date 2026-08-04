# External Secrets Operator (ESO) on KIND — CI mirror + CD

This directory deploys the [External Secrets Operator](https://external-secrets.io/)
(ESO) as **shared, cluster-wide infrastructure**. ESO syncs secrets from an
external vault (HashiCorp Vault, AWS/GCP/Azure, 1Password, ...) into native
Kubernetes Secrets that **any** workload can consume — it is not tied to
PostgreSQL or any single application.

Consumers (e.g. the [postgres](../postgres) stack) define their own
`SecretStore`/`ExternalSecret` resources in their own namespaces; this
deployment only installs the operator itself.

## How ESO behaves like a key vault

External Secrets Operator does not replace a real secret manager; it acts as a
bridge between a real secret store and Kubernetes. In practice, it works like
this:

1. You configure a `SecretStore` that tells ESO how to authenticate to a backing
   secret source such as HashiCorp Vault, Azure Key Vault, AWS Secrets Manager,
or a simple local Kubernetes Secret.
2. You define an `ExternalSecret` that says, "take this value from the backing
   store and write it into this Kubernetes Secret."
3. ESO watches for changes and reconciles the Kubernetes Secret so your
   workloads always see the latest values.

In other words, ESO gives you a Kubernetes-native interface to a real vault-like
system. The vault remains the system of record; the Kubernetes Secret is a
synchronized projection that applications can consume.

## Why we inject secrets into Kubernetes

Workloads in Kubernetes usually consume secrets through Kubernetes-native
mechanisms such as:

- environment variables,
- mounted files,
- projected volumes, or
- built-in secret references in controllers such as CloudNativePG.

That is why we sync values into Kubernetes Secrets even when the real source of
truth is somewhere else. It keeps the deployment model familiar and compatible
with the Kubernetes ecosystem, while allowing the actual secret values to live
in a more secure or more centralized store.

## Security implications

This pattern improves operational security, but it is not magic. A Kubernetes
Secret is still a Kubernetes resource, and by default it is not automatically
encrypted at rest unless your cluster is configured to do so. In many clusters:

- secrets are stored in etcd,
- they are base64-encoded rather than encrypted on disk by default,
- RBAC controls who can read them,
- and an attacker with cluster-admin or etcd access may still recover them.

So the important security model is:

- the real secret stays in the external vault,
- Kubernetes gets a synced copy for runtime access,
- and the cluster should be hardened so that the synced copy is not exposed too
  broadly.

For production, you should combine ESO with the usual Kubernetes hardening
controls:

- enable etcd encryption at rest (or a KMS-backed solution),
- use least-privilege RBAC,
- restrict access to the `Secret` resources,
- use short-lived credentials where possible,
- and prefer audit logging and regular rotation.

If you want a different pattern later, an alternative is the
**Azure Key Vault Provider for Secrets Store CSI Driver**, which mounts secrets
from Azure Key Vault directly into pods as files rather than synchronizing them
into Kubernetes `Secret` objects first. That can be a good fit when you want a
more direct workload integration, but it changes the operational shape of the
solution compared with ESO's Kubernetes-native `SecretStore`/`ExternalSecret`
workflow.

In short, ESO helps keep secrets out of application code and out of ad-hoc
manual processes, but Kubernetes Secrets still need the same security discipline
as any other sensitive runtime asset.

## Design decision: mirror, don't vendor

The chart and image are **not** copied into [`helm/charts/`](../../../../helm/charts).
A GitHub Actions workflow mirrors them into **your** GitHub Container Registry
(GHCR); the local KIND script and (later) ArgoCD pull from there.

- Single source of truth: [`variables.yaml`](variables.yaml) + the pipeline.
- No large vendored charts/images bloating git history.
- Version bumps = edit one file, commit.

## Files

| File | Purpose |
| --- | --- |
| [`variables.yaml`](variables.yaml) | Shared ESO chart + image version and registry (single source of truth, all environments). |
| `<env>/values/values.yaml` | Per-environment value **overrides only** (`kind`, `dev`, `prod`). |
| [`../../../../.github/workflows/mirror-external-secrets.yml`](../../../../.github/workflows/mirror-external-secrets.yml) | CI: mirror chart + image → GHCR (main, `mirror/**`, `release/**`, or manual). |
| [`deploy-external-secrets.sh`](deploy-external-secrets.sh) | Install/upgrade ESO for an environment from the mirror. |
| [`validate-helm.sh`](validate-helm.sh) | Snapshot current-release vs. new-chart values before an upgrade. |
| [`helm-diff.sh`](helm-diff.sh) | Render the manifest delta an upgrade would apply (plugin + fallback). |
| [`RUNBOOK.md`](RUNBOOK.md) | Step-by-step publish / compare / deploy / rollback / promote procedures. |
| [`argocd-application.yaml`](argocd-application.yaml) | CD placeholder for ArgoCD (commented). |

## End-to-end release flow

Two decoupled pipelines: **artifacts** (versioned, mirrored to GHCR, immutable)
and **config** (which version + values each environment runs, tracked in git).
Promotion re-points config at an already-published artifact — it never rebuilds.

```mermaid
flowchart LR
    A[Bump version in variables.yaml] --> B[Push mirror/** branch]
    B --> C[CI mirrors chart + image to GHCR]
    C --> D[validate-helm.sh + helm-diff.sh: review]
    D --> E[deploy-external-secrets.sh kind]
    E --> F[Verify healthy in kind]
    F --> G[PR to main records validated version]
    G --> H[deploy dev: same artifact]
    H --> I[deploy prod: same artifact/digest]
```

1. **Bump** the shared version in [`variables.yaml`](variables.yaml).
2. **Publish** the artifact to GHCR by pushing a `mirror/**` (or `release/**`)
   branch, or via manual dispatch — no merge to `main` required to test.
3. **Compare** before applying: `./validate-helm.sh kind` then `./helm-diff.sh kind`.
4. **Deploy** to kind: `./deploy-external-secrets.sh kind`, then verify.
5. **Record** by merging the PR to `main`.
6. **Promote** the same artifact to `dev`, then `prod`, changing only the target
   environment (see [`RUNBOOK.md`](RUNBOOK.md)).

## 1. Configure the registry (required placeholder)

Edit [`variables.yaml`](variables.yaml) and replace the placeholder:

```yaml
registry:
  target: "ghcr.io/<REGISTRY_NAMESPACE>"   # e.g. ghcr.io/senglehardt
```

## 2. Mirror artifacts to GHCR (CI)

The [`mirror-external-secrets`](../../../../.github/workflows/mirror-external-secrets.yml)
workflow runs automatically when this `variables.yaml` changes, or manually via
**Actions → mirror-external-secrets → Run workflow**.

- Uses the built-in `GITHUB_TOKEN` to push to `ghcr.io/<owner>/*`.
- If `registry.target` is a **different** org than this repo, create a PAT with
  `write:packages` and replace the login step's token with a repo secret.
- Make the resulting GHCR packages accessible to the KIND host.

> **When bumping the ESO chart**, set `images.externalSecrets.tag` to the
> appVersion the new chart release actually ships (the chart's default
> `image.tag` is its `appVersion`). The deploy script pins all ESO pods to this
> tag from the mirror, so a mismatch would run an unexpected image version.

## 3. Deploy to a local KIND cluster

```bash
# Ensure a KIND cluster is running first: ../deploy-kind.sh

# Option A: manual login
helm registry login ghcr.io -u <github-user>

# Option B: let deploy-external-secrets.sh login for you
export GHCR_USER=<github-user>
export GHCR_TOKEN=<github-pat-with-read-packages>
# (GHCR_TOKEN or GITHUB_TOKEN works)
# Optional: override generated K8s pull secret name (default: ghcr-pull-secret)
# export GHCR_PULL_SECRET_NAME=ghcr-pull-secret

# Deploy a specific environment (defaults to kind):
./deploy-external-secrets.sh kind
```

The script installs the operator (controller, webhook, cert-controller) into the
`external-secrets` namespace, overriding the image to pull from your GHCR mirror.
When GHCR credentials are provided, it also creates/reuses a Docker registry
secret in that namespace and wires `imagePullSecrets` so private GHCR images
can be pulled by the cluster.

## 4. Use it from a workload

After ESO is running, a consumer creates a `SecretStore` (vault auth) and one or
more `ExternalSecret` resources in its own namespace. See the PostgreSQL example
at [`../postgres/external-secrets.yaml`](../postgres/external-secrets.yaml).

## 5. ArgoCD (CD) — later

CI ends at "artifacts in GHCR." ArgoCD takes over deployment. See
[`argocd-application.yaml`](argocd-application.yaml) and wire it up after running
[`../deploy-argo-cd.sh`](../deploy-argo-cd.sh).

## Troubleshooting

```bash
kubectl -n external-secrets get pods
kubectl -n external-secrets logs deploy/external-secrets            # controller
kubectl -n external-secrets logs deploy/external-secrets-webhook    # webhook
kubectl get crd | grep external-secrets.io                         # CRDs present?
```
