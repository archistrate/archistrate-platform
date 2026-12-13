# External Secrets Operator (ESO) platform

Shared infrastructure that syncs secrets from an external vault into native
Kubernetes `Secret`s for **any** workload (PostgreSQL, apps, …). Delivered with a
single vendored Helm chart, following the same monorepo patterns as the postgres
platform.

> **Shared, deploy-once.** ESO is intentionally independent of any single
> consumer. Deploy it once per cluster; consumers then declare
> `SecretStore`/`ExternalSecret` resources in their own namespaces (e.g. the
> keycloak DB ESO wiring in
> [`infrastructure/environments/kind/keycloak/manifests/db-secrets.yaml`](../../infrastructure/environments/kind/keycloak/manifests/db-secrets.yaml)).

## Repository layout (kind)

```
infrastructure/
├── charts/external-secrets/                       # vendored ESO chart (2.8.0)
├── images/external-secrets/images.yaml            # controller image tag + digest
├── environments/kind/external-secrets/
│   └── operator-values.yaml                        # chart overrides (mirror image + pull secret)
└── releases/
    ├── kind-external-secrets.yaml                  # product app-of-apps parent
    └── kind-external-secrets-operator.yaml         # component Application (sync-wave 0)

scripts/manual/deploy-external-secrets.sh           # imperative install (kind)
platforms/external-secrets/                         # this doc + docs/RUNBOOK.md
```

## Design decisions (same as postgres)

- **Vendor, don't reference.** The chart is unpacked into
  [`infrastructure/charts/external-secrets`](../../infrastructure/charts/external-secrets)
  and committed. ArgoCD renders it straight from the repo.
- **Image mirrored to GHCR.** The controller image (also used by the webhook)
  is pinned by tag/digest in
  [`infrastructure/images/external-secrets/images.yaml`](../../infrastructure/images/external-secrets/images.yaml).
  The values set it for the controller AND the webhook (the chart's top-level
  `image` covers only the controller).
- **Webhook TLS from cert-manager.** `webhook.certManager` issues the webhook
  certificate from ClusterIssuer `platform-internal-ca` and cainjector fills the
  webhook `caBundle`; ESO's own cert-controller is not deployed. The cert-manager
  ApplicationSet is therefore sync-wave `-2`, before this one (`-1`).
- **Environments are directories.** Only `kind` is wired today.
- **App-of-apps + AppProject.** The `kind-external-secrets` parent aggregates the
  operator component (sync-wave 0); the root `kind.yaml` includes the parent; all
  apps are scoped to the `kind` `AppProject`.

## Quick start (kind)

```bash
# Imperative (local):
helm registry login ghcr.io -u <github-user>   # if the mirror is private
scripts/manual/deploy-external-secrets.sh kind

# GitOps: reconciled by ArgoCD via the kind root app-of-apps.
deprecated/scripts/argocd/argocd-app-of-apps-sync.sh kind
```

## Mirror + validate

```bash
scripts/staging/mirror-charts.sh external-secrets    # re-vendor chart pinned in registry.yaml
scripts/staging/mirror-images.sh external-secrets    # mirror image to GHCR + record digest
scripts/staging/validate-helm.sh                      # helm lint + template + values YAML
```

CI runs the same steps via
[`.github/workflows`](../../.github/workflows): `mirror-charts.yml`,
`mirror-images.yml`, `helm-validate.yml`.

## Related docs

- [`docs/RUNBOOK.md`](docs/RUNBOOK.md) — mirror / validate / deploy / rollback.
- [`infrastructure/releases/README.md`](../../infrastructure/releases/README.md) — ArgoCD apps.
