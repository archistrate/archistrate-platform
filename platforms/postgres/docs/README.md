# Upgrading PostgreSQL (CloudNativePG) — GitOps & deployment process

End-to-end guide for **upgrading the Helm charts and container images** that
make up the CloudNativePG (CNPG) PostgreSQL platform, and how those changes
flow through GitOps into a running environment.

The platform ships as **two vendored Helm charts** (operator + cluster) plus
**mirrored images**, reconciled by **ArgoCD** from this monorepo. The shared
`postgres` product deploys the **operator only**; the **cluster** chart is reused
by each application that needs a database, in the application's own namespace. An
upgrade is always a *config change committed to git* — never a manual
`helm upgrade` against a GitOps-managed cluster.

- Platform overview: [../README.md](../README.md)
- Operational procedures (deploy/rollback/promote): [RUNBOOK.md](RUNBOOK.md)
- Schema migrations: [MIGRATIONS.md](MIGRATIONS.md)

---

## TL;DR — the upgrade in five moves

1. **Edit the pin** — bump a chart `version` in
   [../../../infrastructure/registry.yaml](../../../infrastructure/registry.yaml)
   and/or an image `tag` in
   [../../../infrastructure/images/](../../../infrastructure/images) `<component>/images.yaml`.
2. **Stage the artifact** — run `mirror-charts.sh` **locally** so the
   re-vendored chart lands in your branch and gets validated (charts are
   vendored into git). Image mirroring is **CI-driven**: `mirror-images.yml`
   copies the image to GHCR on **every branch push** (feature branches
   included, so you can test in kind pre-merge); the digest-update PR is opened
   only on `main`.
3. **Validate** — the `helm-validate` workflow lints + templates both charts
   against every environment on the PR (same as `validate-helm.sh` locally).
4. **Merge to `main`** — `main` is the single source of truth ArgoCD watches.
5. **ArgoCD reconciles** — auto-sync rolls out the operator (shared `postgres`
   product); app-owned cluster upgrades roll out via each consuming app's own
   Application. Verify health.

---

## What "an upgrade" actually is

| You want to change | Edit this pin | Vendored/mirrored artifact | Consumed by |
| --- | --- | --- | --- |
| Operator chart (controller, CRDs, webhooks) | `charts[].version` for `cloudnative-pg-operator` in `registry.yaml` | `infrastructure/charts/cloudnative-pg-operator/**` | operator ArgoCD app |
| Cluster chart (`Cluster`, roles, `Database`s) | `charts[].version` for `cloudnative-pg-cluster` in `registry.yaml` | `infrastructure/charts/cloudnative-pg-cluster/**` | cluster ArgoCD app |
| Operator image (CNPG controller) | `tag` in `images/cloudnative-pg-operator/images.yaml` | GHCR mirror + `digest` in that file | `operator-values.yaml` (`image.tag`) |
| PostgreSQL server image (DB version) | `tag` in `images/cloudnative-pg-cluster/images.yaml` | GHCR mirror + `digest` in that file | `cluster-values.yaml` (`cluster.imageName`) |

Two guarantees make this safe and deterministic:

- **Vendor, don't reference.** Charts are unpacked and committed under
  [../../../infrastructure/charts/](../../../infrastructure/charts); ArgoCD
  renders them from the repo with no external chart repo/OCI dependency at sync
  time.
- **Images are mirrored to GHCR** and pinned by tag (and digest) in
  [../../../infrastructure/images/](../../../infrastructure/images), so the
  running cluster never pulls straight from an upstream registry.

> Image `tag` values are referenced by the environment values files
> (`operator-values.yaml` → `image.tag`, `cluster-values.yaml` →
> `cluster.imageName`). Bumping the tag in `images.yaml` is not enough on its
> own — update the matching value overlay so the deployed workload actually
> uses the new tag. The `digest` field is auto-recorded by the mirror step for
> tamper-evident pinning.

---

## The pieces involved

```
infrastructure/
├── registry.yaml                     # SOURCE OF TRUTH: chart pins + GHCR target
├── charts/<name>/                    # vendored (unpacked) chart source, committed
├── images/<component>/images.yaml    # image tag + mirrored digest
├── environments/<env>/postgres/      # per-env values (operator/cluster) + raw manifests
└── releases/<env>-postgres-*.yaml    # ArgoCD Applications (operator wave 0, cluster wave 1)

scripts/
├── staging/   # local authoring + CI gate
│   ├── mirror-charts.sh   # re-vendor charts pinned in registry.yaml
│   ├── mirror-images.sh   # copy images to GHCR + write digests back
│   └── validate-helm.sh   # helm lint + template + YAML checks (the gate)
└── argocd/
    └── argocd-sync.sh     # register/sync ArgoCD apps for an environment

.github/workflows/
├── mirror-charts.yml   # re-vendor on registry.yaml change → PR
├── mirror-images.yml   # mirror + digest on images change → PR
└── helm-validate.yml   # lint/template both charts × every env (PRs: via ci.yml)
```

---

## GitOps upgrade flow (end to end)

```mermaid
flowchart TD
    A[Edit pin<br/>registry.yaml version / images.yaml tag + values] --> B{Artifact type}
    B -->|chart| C[Local: mirror-charts.sh<br/>re-vendor into charts/]
    B -->|image| C2[Edit tag in images.yaml + values overlay]
    C --> E[Commit on branch + open PR]
    C2 --> E
    E --> G[helm-validate workflow<br/>lint + template x all envs]
    G -->|green| H[Merge to main]
    H --> M[CI: mirror-images.yml<br/>copy image to GHCR + record digest]
    H --> I[ArgoCD auto-sync watches main]
    M -.image available.-> I
    I --> J[Wave 0: operator app Synced/Healthy]
    J --> K[Wave 1: cluster app Synced/Healthy]
    K --> L[Verify: rollout + Cluster Ready]
```

The asymmetry is deliberate:

- **Charts are vendored into git**, so the PR gate (`helm-validate`) only sees
  what's committed on your branch. Re-vendor **locally** with `mirror-charts.sh`
  so validation tests the chart you're actually pinning. (`mirror-charts.yml`
  runs only on push to `main` and opens a *separate* follow-up PR — too late for
  your gate.)
- **Images are external artifacts** never pulled during `helm template`/`lint`,
  so they don't gate validation. `mirror-images.yml` copies them to GHCR on
  **every branch push** (feature branches included, for kind testing); the
  digest PR is opened only on `main`. Mirroring is safe on any branch because
  whether an environment uses a tag is governed by its values file.

---

## Step-by-step

### 1. Bump the pin

- **Chart:** edit the chart's `version` in
  [../../../infrastructure/registry.yaml](../../../infrastructure/registry.yaml).
- **Image:** edit the image `tag` in the relevant
  `infrastructure/images/<component>/images.yaml`, **and** update the matching
  reference in the environment values (`operator-values.yaml` /
  `cluster-values.yaml`).

### 2. Stage the chart locally (images are CI-mirrored)

Charts are vendored into git, so re-vendor **locally** to get the change into
your branch — this is what the PR gate validates:

```bash
scripts/staging/mirror-charts.sh                 # re-vendor changed chart(s)
```

Image mirroring is **not** part of the local loop: `mirror-images.yml` copies
the image to GHCR on **every branch push** (feature branches included), so a
feature branch can pull the new tag for kind testing before it merges. The
digest-update PR is opened only on `main`. (Also triggerable via
**workflow_dispatch**; weekly drift check Mon 06:30 UTC.) Run
`scripts/staging/mirror-images.sh` by hand only if you need the image in GHCR
before CI finishes — e.g. before ArgoCD's first pull — to avoid a transient
`ImagePullBackOff`.

Requirements: `helm` + `yq` for `mirror-charts.sh`; `crane` (or `skopeo`) +
GHCR login only if you run `mirror-images.sh` locally.

### 3. Validate (the gate)

```bash
scripts/staging/validate-helm.sh kind dev prod
```

Runs `helm lint` + `helm template` for **both** charts against **every**
environment's values and checks all `*-values.yaml` are valid YAML. The
`helm-validate` workflow runs the identical script on the PR. **Stop and fix
the values overlay (never the vendored chart) if anything is unexpected.**

Preview the live delta against a running environment (example: keycloak's
app-owned database, which reuses the cluster chart):

```bash
helm template keycloak-db infrastructure/charts/cloudnative-pg-cluster \
  -f infrastructure/environments/kind/keycloak/db-cluster-values.yaml \
  | kubectl diff -f - || true
```

### 4. Merge to `main`

Merge the PR (your pin change and/or the automation PR). `main` is what ArgoCD
tracks (`targetRevision: main` in each Application).

### 5. Reconcile with ArgoCD

With auto-sync enabled (`automated.prune` + `selfHeal`), merging is enough —
ArgoCD rolls the change out. To register apps for an environment and/or make the
first convergence synchronous:

```bash
deprecated/scripts/argocd/argocd-app-of-apps-sync.sh <env>       # kind | dev | prod
```

Ordering is enforced by sync-waves across the app-of-apps tree: **wave 0**
(operator + migrations ConfigMap) becomes Healthy before **wave 1** (cluster)
syncs. See [../../../infrastructure/releases/README.md](../../../infrastructure/releases/README.md)
and [../../../infrastructure/releases/ARGO.md](../../../infrastructure/releases/ARGO.md).

### 6. Verify

```bash
kubectl -n cnpg-system rollout status deploy/cloudnative-pg
kubectl -n postgres get cluster
kubectl -n postgres wait --for=condition=Ready cluster/postgres --timeout=300s
kubectl -n postgres get pods
kubectl -n argocd get applications | grep '^<env>'
```

A PostgreSQL **image** bump triggers CNPG's rolling upgrade (replicas first,
then a switchover). Data is preserved: the kind StorageClass uses `Retain` and
databases use `databaseReclaimPolicy: retain`.

---

## Feature-branch testing on kind (before merge)

Exercise a chart/image bump on kind from a **feature branch** before it reaches
`main` (and thus dev/prod). ArgoCD reads the **remote** branch, so every change
must be committed and pushed — nothing is read from your local working tree.

**Chart change (1–3)**

1. Bump the chart `version` in
   [../../../infrastructure/registry.yaml](../../../infrastructure/registry.yaml).
2. `scripts/staging/mirror-charts.sh` — re-vendor into `infrastructure/charts/`,
   then **review the git diff** for breaking chart changes.
3. `scripts/staging/validate-helm.sh kind dev prod` — lint + template both charts
   across every environment. (The script is `validate-helm.sh`; `helm-validate.yml`
   is the CI workflow that runs it.)

**Image change — independent of the chart change (4)**

4. Bump the image `tag` in `infrastructure/images/<component>/images.yaml`
   **and** the matching reference in the env values
   (`operator-values.yaml` → `image.tag`, `cluster-values.yaml` →
   `cluster.imageName`). **Both are required and belong in the same commit:**
   `images.yaml` controls what gets *mirrored*; the values file controls what the
   workload actually *pulls*.

**Publish + test on kind (5–8)**

5. Commit and push the branch — `git push origin <branch>` — including the
   vendored chart, `registry.yaml`, `images.yaml`, and the values overlay.
6. On push, `mirror-images.yml` mirrors changed tags to GHCR (runs on **any**
   branch; the digest PR is opened only on `main`). **Wait for it to finish** —
   or pre-seed with `scripts/staging/mirror-images.sh` — so a brand-new tag
   exists in GHCR before ArgoCD pulls it, avoiding a transient `ImagePullBackOff`.
7. Point kind's ArgoCD at your pushed branch:
   ```bash
   ARGOCD_TARGET_REVISION=<branch> deprecated/scripts/argocd/argocd-app-of-apps-sync.sh kind
   ```
   Plain `argocd-app-of-apps-sync.sh kind` tracks `main`. This override applies the leaf
   component Applications at `<branch>` and bypasses the app-of-apps root; if the
   root is already running it will fight the override — the script warns and
   prints the `--cascade=orphan` fix. Kind prerequisites must already exist
   (namespace, ESO `ExternalSecret`s, `StorageClass`/PVs).
8. ArgoCD reconciles from the **remote branch on GitHub** (not your local tree):
   operator (wave 0) then cluster (wave 1). Verify with the checks in
   [§ Verify](#6-verify) above.

**Reset + promote**

9. Return kind to `main`: `deprecated/scripts/argocd/argocd-app-of-apps-sync.sh kind` (no override).
10. Open a PR → `helm-validate` gates it → merge to `main`. On merge,
    `mirror-images.yml` records digests and the dev/prod ArgoCD apps (tracking
    `main`) reconcile. The **vendored chart is shared**, so dev/prod pick it up
    automatically; bump each environment's **values** to move its image tag.

---

## CI workflows

| Workflow | Trigger | Does | Result |
| --- | --- | --- | --- |
| [mirror-charts.yml](../../../.github/workflows/mirror-charts.yml) | push to `main` touching `registry.yaml`/script; weekly; manual | installs helm+yq, runs `mirror-charts.sh` | PR `automation/mirror-charts` with vendored `charts/**` diff |
| [mirror-images.yml](../../../.github/workflows/mirror-images.yml) | push to **any branch** touching `images/**`/`registry.yaml`/script; weekly; manual | logs into GHCR, runs `mirror-images.sh` | mirrors tags to GHCR on any branch; digest-update PR only on `main` |
| [helm-validate.yml](../../../.github/workflows/helm-validate.yml) | push to `main` touching `charts/**`/`environments/**`; manual; on PRs, called by [ci.yml](../../../.github/workflows/ci.yml) when those paths change | runs `validate-helm.sh kind dev prod` | must pass for the required `ci-ok` check before merge |

CI == local: every workflow calls the same `scripts/staging/*.sh` you run by
hand.

---

## Rollback

- **GitOps (preferred):** revert the pin/values/digest commit; ArgoCD
  reconciles back. Or `argocd app rollback <env>-postgres-cluster <history-id>`.
- **Config:** revert the chart `version` in `registry.yaml` or the image `tag`
  in `images.yaml`, re-run the mirror script, redeploy.
- **Local (helm):** `helm history <release> -n <ns>` then
  `helm rollback <release> <rev> -n <ns>`.

Full detail: [RUNBOOK.md](RUNBOOK.md) §4.

---

## Promotion (kind → dev → prod)

Promotion runs the **same** vendored chart + mirrored image in the next
environment — it applies the target env's values/release, and does **not** bump
`registry.yaml`/`images.yaml`. See [RUNBOOK.md](RUNBOOK.md) §5.

---

## Guardrails

- Chart pins (`registry.yaml`) and image tags/digests (`images.yaml`) are the
  **only** version knobs; the vendored chart source and mirrored images are
  generated artifacts — don't hand-edit them.
- Never `helm upgrade` a GitOps-managed environment directly; ArgoCD
  `selfHeal` will revert it. Change git instead.
- The `ci-ok` check (which includes `helm-validate` when charts or values change) must be green before merge.
- Bumping an image `tag` requires a matching values change to take effect.
