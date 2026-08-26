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

The branch each Application tracks is the element's `targetRevision` in its
static ApplicationSet file under
[`environments/kind/applicationsets/`](environments/kind/applicationsets)
(default `main`). The generators are **self-managed** by the `kind-applicationsets`
app-of-applicationsets (bootstrap `applicationSets.selfManaged: true`): for a
clean bump, edit the element `targetRevision`(s), **push**, and sync that
Application. For a quick local override use the imperative script below — but its
element-revision rewrite fights the self-managed app's `selfHeal`, so pause it
first (`kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'`)
or set `applicationSets.selfManaged: false`.

| Scope | Where |
| --- | --- |
| **One app** | that element's `targetRevision` in `kind-<product>.yaml` |
| **Whole product** | every element in `kind-<product>.yaml` |
| **All products** | `ARGOCD_TARGET_REVISION=<branch>` (rewrites every element at apply) |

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
    `scripts/argocd/deploy-applicationsets.sh kind` (no env var). If you set a
    per-product/component `targetRevision:` in the values file, **remove that
    line** and re-run. (Re-enable the self-managed app if you paused it.)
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
