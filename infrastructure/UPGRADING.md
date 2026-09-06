# Upgrading a product's Helm chart (canonical DevOps process)

Product-agnostic sequence for shipping a **chart** and/or **image** bump through
staging → GitOps. Placeholders: `<product>` (e.g. `postgres`, `kafka`),
`<chart>` (chart dir under `charts/`), `<component>` (image role, e.g.
`operator`), `<values-file>` (e.g. `operator-values.yaml`). The chart track and
image track are independent; they converge at validation.

Scripts live in [`scripts/staging`](../scripts/staging) and
[`scripts/bootstrap`](../scripts/bootstrap). GitHub Actions:
`mirror-charts.yml`, `mirror-images.yml`.

> A product may have **several** charts/components (e.g. an operator + a cluster
> chart, each with its own values file and image). Apply the relevant track to
> each one you're bumping.

## A. Chart track

1. **Bump the chart version** in [`registry.yaml`](registry.yaml) (the `<chart>`
   entry under `charts:`).
2. **Vendor it:** `scripts/staging/mirror-charts.sh <chart>` → writes
   `infrastructure/charts/<chart>/`. **Review the diff** for breaking changes —
   especially **CRDs** for operator charts (follow the upstream CRD-upgrade
   procedure and keep CRDs at sync-wave `0`). Commit the vendored chart.

## B. Image track (independent of A)

3. **Bump the tag** in `infrastructure/images/<component>/images.yaml`.
4. **Bump the matching image ref** in the values that consume it —
   `infrastructure/environments/<env>/<product>/<values-file>`. `images.yaml`
   and the values ref move **together**.

## C. Validate the final state

5. `scripts/staging/validate-helm.sh kind [dev prod]` — helm lint + template with
   the **new chart + new values**. Run this **after** A and B so it validates what
   will actually deploy (not the pre-bump state).

## D. Ship to the branch

6. `git push origin <branch>`.
7. `mirror-images.yml` mirrors the new tag to GHCR on the branch push (paths
   `images/**`). **Wait for it to finish**, or pre-seed locally with
   `scripts/staging/mirror-images.sh <component>`.

## E. Point Argo CD at the branch (kind)

**There are two levels of branch tracking — know which one you're changing:**

1. The **app-of-applicationsets** root (`kind-applicationsets`, rendered by the
   bootstrap chart) tracks `global.targetRevision`. Pointing it at a branch only
   changes which branch the **generator files** (ApplicationSet YAML) are read
   from — the *structure* of the tree.
2. Each **generated child Application** tracks the **element's `targetRevision`**
   in its static ApplicationSet file under
   [`environments/kind/applicationsets/`](environments/kind/applicationsets)
   (default `main`). This is what decides which branch the **chart + values +
   manifests** (i.e. the actual workload) sync from.

So to make your local kind actually deploy a pushed branch's charts/images you
must move level 2 (the element revisions), not just level 1.

The generators are **self-managed** by `kind-applicationsets` (bootstrap
`applicationSets.selfManaged: true`). Two ways to move the child apps to a branch:

- **Clean / durable (recommended):** edit the element `targetRevision`(s) in
  `kind-<product>.yaml`, **push**, then sync `kind-applicationsets` (or wait for
  auto-sync). Because it's committed, self-heal keeps it — no conflict.
- **Quick local override:** run the imperative script with
  `ARGOCD_TARGET_REVISION=<branch>` (below). It rewrites every element's
  `targetRevision` at apply time, but that fights the self-managed root's
  `selfHeal`, so **pause the root first**:
  `kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'`
  (or set `applicationSets.selfManaged: false`).

| Scope | Where |
| --- | --- |
| **One app** | that element's `targetRevision` in `kind-<product>.yaml` |
| **Whole product** | every element in `kind-<product>.yaml` |
| **All products** | `ARGOCD_TARGET_REVISION=<branch>` (rewrites every element at apply) |

### Local branch-test loop (push → GHCR → local kind syncs the branch)

```bash
# 1. commit + push your branch (charts/values/images/manifests)
git push origin <branch>
# 2. wait for mirror-images.yml (CI) to push the new image tags to GHCR
#    (or pre-seed locally: scripts/staging/mirror-images.sh <component>)
# 3. pause the self-managed root so the override sticks
kubectl -n argocd patch app kind-applicationsets --type merge \
  -p '{"spec":{"syncPolicy":{"automated":null}}}'
# 4. repoint every generated Application at the branch and apply
ARGOCD_TARGET_REVISION=<branch> scripts/argocd/deploy-applicationsets.sh kind
```

8. **All products (imperative override):**
   `ARGOCD_TARGET_REVISION=<branch> scripts/argocd/deploy-applicationsets.sh kind`
   rewrites every element's `targetRevision` at apply time. A plain run uses
   whatever is committed (usually `main`). Bootstrapping Argo CD itself is the
   one-time `scripts/bootstrap/deploy-argo-cd.sh kind`, which hands over to this
   script.

   **Per product (recommended when bumping one product):** edit that product's
   ApplicationSet elements' `targetRevision`, push, then apply:

   ```bash
   scripts/argocd/deploy-applicationsets.sh kind
   ```
   `ARGOCD_TARGET_REVISION` overrides whatever is committed in the files at
   apply time.

   *(Legacy app-of-apps equivalent for the global override:
   `ARGOCD_TARGET_REVISION=<branch> scripts/argocd/argocd-sync.sh kind`.)*
9. Argo CD reconciles from the **remote** branch on GitHub (not your local working
   copy) — so the push in step 6 must be done first.

## F. Verify → promote

10. Verify on kind: `kubectl -n argocd get applications` (Synced / Healthy).
11. **Reset kind to main:** if you used the global env var, just re-run
    `scripts/argocd/deploy-applicationsets.sh kind` (no env var). If you edited a
    per-product/component element `targetRevision:` in the ApplicationSet file,
    **restore it to `main`**, push, and re-sync. (Re-enable the self-managed
    `kind-applicationsets` app if you paused it:
    `kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`.)
12. **Open a PR → merge to `main`** → dev/prod reconcile from `main`.

## Gotchas

- `registry.yaml` (chart version) and `images.yaml` (image tag) are **separate** —
  a chart bump doesn't require an image bump and vice-versa.
- The correct script is `validate-helm.sh` (not `helm-validate.sh`), and it runs
  **after** the image/values bump.
- The branch override is `scripts/argocd/deploy-applicationsets.sh` (ApplicationSet
  path); `scripts/bootstrap/deploy-argo-cd.sh` bootstraps Argo CD and hands over
  to it; `argocd-sync.sh` is the legacy app-of-apps launcher.
- Argo CD syncs the **remote** branch — push **before** you sync; `mirror-images`
  runs in **CI on push** (or pre-seed with `mirror-images.sh`).

## Worked example — CloudNativePG (postgres)

Two charts + two images: `<chart>` = `cloudnative-pg-operator` /
`cloudnative-pg-cluster`; `<component>` = same; `<values-file>` =
`operator-values.yaml` / `cluster-values.yaml` under
`environments/kind/postgres/`. The operator chart ships the CRDs (review the CRD
diff in step 2). Bump only the track(s) you're changing.

## Special case — operator with NO Helm chart (Keycloak)

The **Keycloak operator has no Helm chart**, so the chart track (A) does **not**
apply — there is no `registry.yaml` entry and `mirror-charts.sh` ignores it. Per
the [official install guide](https://www.keycloak.org/operator/installation) the
operator is installed with **kustomize**, so it is **vendored via kustomize**
(not a hand-edited file download) into
`infrastructure/products/keycloak/operator/keycloak-operator.yaml`. Upgrade it
with the reproducible vendoring script (read steps 1 and 2 completely):

1. **Re-vendor** at the new version (single command):
   ```bash
   scripts/staging/vendor-keycloak-operator.sh <x.y.z>
   # (no arg = the tag in images/keycloak-operator/images.yaml)
   ```
   It renders the official **`cluster-wide`** kustomization base
   (`github.com/keycloak/keycloak-k8s-resources//kubernetes/cluster-wide?ref=<x.y.z>`)
   and applies this repo's conventions as **kustomize transforms** (so re-runs
   never drift): namespace `keycloak-system`; `WATCH_NAMESPACE=keycloak`;
   operator image + `RELATED_IMAGE_KEYCLOAK` → GHCR mirror;
   `imagePullPolicy: IfNotPresent`; and a fix for the OpenShift-only binding's SA
   subject namespace. The **cluster-wide** base is required so the operator in
   `keycloak-system` can watch the *separate* `keycloak` namespace — the
   single-namespace base only grants RBAC in its own namespace.
2. **Image track (B):** bump the tag in
   `infrastructure/images/keycloak-operator/images.yaml` **and**
   `infrastructure/images/keycloak/images.yaml` **first** (the script reads the
   operator tag as its default version and mirrors both images), then re-run the
   script. Also align the Keycloak CR `spec.image` in
   `environments/kind/keycloak/manifests/keycloak-instance.yaml`. Keep operator
   and server tags on the same version.
3. **Review the CRD diff** (`keycloaks`, `keycloakrealmimports`, …) in the
   regenerated file. CRDs sync at wave `0`; follow Keycloak's upstream
   CRD-upgrade guidance and never let a Keycloak CR sync before its CRD.
4. **Validate (C):** the script runs `yq` on its output; also
   `validate-helm.sh` templates the reused `cloudnative-pg-cluster` chart with
   the keycloak DB values. Review the git diff before committing.

> The local toy installer `kind/scripts/update_keycloak.sh` uses the same
> kustomize mechanism but targets the non-GitOps `kind/` manifests and upstream
> images; the GitOps vendoring script above is the source of truth for
> `infrastructure/`.

The **database** for Keycloak reuses the `cloudnative-pg-cluster` chart — bump it
via the normal tracks (A/B) against `environments/kind/keycloak/db-cluster-values.yaml`.
