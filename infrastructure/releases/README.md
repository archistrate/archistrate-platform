# infrastructure/releases

This directory now holds **only** the preserved, legacy **app-of-apps** tree.

## Two GitOps delivery paths

| Path | Location | Status |
| --- | --- | --- |
| **ApplicationSets (bootstrap chart)** | [`../bootstrap`](../bootstrap) + explicit files in [`../environments/<env>/applicationsets/`](../environments/kind/applicationsets) | **PRIMARY** — installed by [`scripts/bootstrap/deploy-argo-cd.sh`](../../scripts/bootstrap/deploy-argo-cd.sh) |
| **app-of-apps** | [`app_of_apps/`](app_of_apps) | **LEGACY / preserved** — switch back with [`scripts/argocd/argocd-sync.sh`](../../scripts/argocd/argocd-sync.sh) |

The primary path defines **which products deploy** and **which branch** Argo CD
syncs from explicit, static `ApplicationSet` files (one per product tier) under
`environments/<env>/applicationsets/`. See
[`../bootstrap/README.md`](../bootstrap/README.md).

## Legacy app-of-apps (`app_of_apps/`)

The former single `kind` root was split into **grouped roots** (no monolithic
`kind` parent):

- `kind-platform.yaml` — external-secrets (shared dep) + argo-cd
- `kind-data.yaml` — postgres + kafka
- `kind-agents.yaml` — kagent

`dev`/`prod` keep their single-root app-of-apps (`dev.yaml`, `prod.yaml`). Apply
a group directly, e.g.:

```bash
kubectl apply -f infrastructure/releases/app_of_apps/kind-platform.yaml
# or drive the whole legacy tree:
scripts/argocd/argocd-sync.sh kind
```

See [`app_of_apps/README.md`](app_of_apps/README.md) and
[`app_of_apps/ARGO.md`](app_of_apps/ARGO.md) for the original documentation.
