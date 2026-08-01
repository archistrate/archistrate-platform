# External Secrets Operator (ESO) on KIND — CI mirror + CD

This directory deploys the [External Secrets Operator](https://external-secrets.io/)
(ESO) as **shared, cluster-wide infrastructure**. ESO syncs secrets from an
external vault (HashiCorp Vault, AWS/GCP/Azure, 1Password, ...) into native
Kubernetes Secrets that **any** workload can consume — it is not tied to
PostgreSQL or any single application.

Consumers (e.g. the [postgres](../postgres) stack) define their own
`SecretStore`/`ExternalSecret` resources in their own namespaces; this
deployment only installs the operator itself.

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
| [`variables.yaml`](variables.yaml) | ESO chart + image versions and registry (single source of truth). |
| [`../../../../.github/workflows/mirror-external-secrets.yml`](../../../../.github/workflows/mirror-external-secrets.yml) | CI: mirror chart + image → GHCR. |
| [`deploy-external-secrets.sh`](deploy-external-secrets.sh) | Install ESO to KIND from the mirror. |
| [`argocd-application.yaml`](argocd-application.yaml) | CD placeholder for ArgoCD (commented). |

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
helm registry login ghcr.io -u <github-user>

./deploy-external-secrets.sh
```

The script installs the operator (controller, webhook, cert-controller) into the
`external-secrets` namespace, overriding the image to pull from your GHCR mirror.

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
