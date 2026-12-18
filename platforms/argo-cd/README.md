# Argo CD platform

Argo CD delivered as a **vendored Helm chart** + **mirrored image** + per-environment
values — the same shape as [postgres](../postgres/README.md) and
[external-secrets](../external-secrets/README.md). Argo CD is the GitOps engine for
this monorepo and, after a one-time bootstrap, **manages itself**.

Deployment topology (kind):

- **Multi-tenant** — full install (API server + UI + RBAC + AppProjects); not Core.
- **High Availability** — `redis-ha` + replicated server / repo-server / applicationset.
- **Namespace-scoped** — `createClusterRoles: false` (see [below](#namespace-scoped-rbac-the-decision)).
- **Single-instance hub-and-spoke** — one controller, in-cluster (hub == first spoke).

## Layout

```
infrastructure/
├── charts/argo-cd/                              # vendored chart (argo-cd 10.3.3, appVersion v3.5.1)
├── images/argo-cd/images.yaml                   # image source quay.io/argoproj/argocd
├── environments/kind/deprecated/argo-cd/
│   ├── server-values.yaml                       # chart overrides (HA, namespaced, image)
│   └── manifests/
│       ├── httproute.yaml                        # kgateway exposure (cd.argo.kind.archistrate.dev)
│       └── rbac.yaml                             # controller RBAC (this doc)
└── releases/
    ├── kind-argo-cd.yaml                         # app-of-apps parent
    └── kind-argo-cd-server.yaml                  # Application (self-managed)

scripts/bootstrap/deploy-argo-cd.sh               # the ONE manual step
```

## The one manual step

Argo CD cannot install itself, so [`scripts/bootstrap/deploy-argo-cd.sh`](../../scripts/bootstrap/deploy-argo-cd.sh)
installs the chart, applies the controller **RBAC** + the kgateway **HTTPRoute**,
then applies the AppProject + root app-of-apps so Argo CD takes over. Everything
else (postgres, external-secrets, … and Argo CD itself) is GitOps.

```bash
scripts/bootstrap/deploy-argo-cd.sh kind     # export GHCR_USER/GHCR_TOKEN if the mirror is private
```

## Self-management (Argo CD manages Argo CD)

After bootstrap, Argo CD manages **itself** like any other platform — it is just
another Application in the app-of-apps tree:

1. **Bootstrap (imperative, once):** the installer runs `helm upgrade --install
   argocd …` because Argo CD can't install itself the first time.
2. **Adoption (GitOps, thereafter):** the root app-of-apps includes
   [`kind-argo-cd.yaml`](../../infrastructure/releases/kind-argo-cd.yaml) (parent)
   → [`kind-argo-cd-server.yaml`](../../infrastructure/releases/kind-argo-cd-server.yaml),
   which renders the **same** vendored chart with the **same**
   [`server-values.yaml`](../../infrastructure/environments/kind/deprecated/argo-cd/server-values.yaml).
   The running Argo CD adopts its own install and keeps it in sync.

The handshake that makes adoption clean (not a duplicate install) is a matching
**`releaseName: argocd`** in both the helm bootstrap and the Application. From then
on you upgrade Argo CD the GitOps way — bump the chart pin / values in git and Argo
CD applies the change to itself. This self-referential loop (Argo CD manages the
app that manages Argo CD) is the well-known "Argo CD manages Argo CD" pattern.

**Caveats:**

- **Its RBAC is NOT self-managed.** [`manifests/rbac.yaml`](../../infrastructure/environments/kind/deprecated/argo-cd/manifests/rbac.yaml)
  is bootstrap-only (chicken-and-egg — Argo CD can't grant itself the cluster
  access it needs before it has it), so RBAC changes require re-running the
  installer, not a git commit.
- **Self-upgrade = brief self-disruption.** Bumping the Argo CD image/chart makes
  the controller roll its own Deployments; a short blip during switchover is normal.
- **`prune: true` on itself.** Safe in practice (the chart is the source of truth,
  applied server-side, and `crds.keep: true` protects CRDs), but a bad values
  change reconciles straight onto the live Argo CD — treat its values like
  production config.

## Namespace-scoped RBAC (the decision)

We keep Argo CD **namespace-scoped** (`createClusterRoles: false`) instead of the
chart's default cluster-wide install, and grant the controller exactly the access
it needs via raw manifests
([`manifests/rbac.yaml`](../../infrastructure/environments/kind/deprecated/argo-cd/manifests/rbac.yaml)).
This is **"Option B": a namespaced install plus a narrow, explicit cluster grant.**

### Why it can't be *purely* namespaced

Argo CD's application-controller applies manifests using its own ServiceAccount
(`argocd-application-controller` in `argocd`). Kubernetes RBAC has a hard split,
and this is a **Kubernetes invariant, not an Argo CD limitation**:

| Resource | Scope | Grantable by |
| --- | --- | --- |
| `Deployment`, `Secret`, `ConfigMap`, and **custom resources** (postgres `Cluster`, kagent `Agent`, ESO `ExternalSecret`) | namespaced | `Role` in that namespace |
| **`CustomResourceDefinition`**, `ClusterRole`/`ClusterRoleBinding`, admission webhooks, `StorageClass`, `Namespace` | cluster-scoped | `ClusterRole` **only** |

A `Role` can never authorize creating a CRD or any cluster-scoped object. So any
platform whose chart installs CRDs needs a `ClusterRole` — there is no
namespace-only way around it.

### Worked example — CloudNativePG (postgres)

The postgres platform is two charts, and its objects land on **both** sides of the line:

**Cluster-scoped** → needs the ClusterRole grant:

- `CustomResourceDefinition`s — `clusters.postgresql.cnpg.io`, `databases.postgresql.cnpg.io`, `poolers.postgresql.cnpg.io`, … (operator chart)
- `ClusterRole` / `ClusterRoleBinding` + `ValidatingWebhookConfiguration` / `MutatingWebhookConfiguration` (operator chart)
- `StorageClass` (kind local-storage manifest)

**Namespaced** → covered by a per-namespace `Role` **owned by the product**:

- the operator `Deployment` in `cnpg-system`
- the `Cluster` CR, managed-role `Secret`s, `Database` CRs, and PDB in `postgres`

Both grants ship with postgres in
[`environments/kind/postgres/manifests/prereq/argocd-rbac.yaml`](../../infrastructure/environments/kind/postgres/manifests/prereq/argocd-rbac.yaml)
and are deployed by the postgres ApplicationSet at **sync-wave `-2`** (the
imperative `deploy-postgres.sh` / `deploy-postgres.sh` manual path applies the
same `prereq/` dir).

**kagent is the same shape:** `kagent-crds` installs cluster-scoped CRDs (covered
by the ClusterRole); the kagent controller `Deployment` and `Agent` CRs are
namespaced (covered by a `kagent` Role in
[`environments/kind/kagent/manifests/prereq/argocd-rbac.yaml`](../../infrastructure/environments/kind/kagent/manifests/prereq/argocd-rbac.yaml),
deployed at wave `-2` by the kagent ApplicationSet when the tier is toggled on).

### What we grant, and who owns it

Two tiers, split by lifecycle so Argo CD's bootstrap never depends on other
products existing:

1. **Argo CD bootstrap** (the [`bootstrap`](../../infrastructure/bootstrap) Helm
   chart) applies
   [`bootstrap/templates/cluster-rbac.yaml`](../../infrastructure/bootstrap/templates/cluster-rbac.yaml)
   — **one narrow ClusterRole** (`argocd-appcontroller-cluster`, limited to
   `customresourcedefinitions`, `clusterroles`, `clusterrolebindings`,
   `roles`, `rolebindings`, `validating/mutatingwebhookconfigurations`,
   `storageclasses`, `namespaces`, `persistentvolumes`) plus a `Role` in the
   **`argocd`** namespace (for self-management). It grants namespaced
   `roles`/`rolebindings` so the controller can lay down its OWN per-namespace
   grants (item 2) declaratively.
2. **Each product** ships its own per-namespace `Role`+`RoleBinding`
   (`argocd-appcontroller-ns`, bound to `argocd-application-controller`) in its
   `manifests/prereq/argocd-rbac.yaml`, deployed by that product's ApplicationSet
   at **sync-wave `-2`** — e.g.
   [postgres](../../infrastructure/environments/kind/postgres/manifests/prereq/argocd-rbac.yaml)
   (`cnpg-system` + `postgres`) and
   [external-secrets](../../infrastructure/environments/kind/external-secrets/manifests/prereq/argocd-rbac.yaml).

### ⚠️ Security caveat: `bind` + `escalate`

Operator charts create their own `ClusterRole`s. Kubernetes' privilege-escalation
prevention means that to *create* a `ClusterRole`, the controller must already hold
those permissions **or** carry the `bind` / `escalate` verbs on RBAC. The narrow
ClusterRole therefore includes `bind` and `escalate` on `clusterroles` /
`clusterrolebindings`.

This is **powerful** — it effectively lets Argo CD grant arbitrary permissions, so
in a security sense the isolation is partial. It's the unavoidable cost of
GitOps-managing operators under a namespaced install. If that's not acceptable,
use **Option A**: install the operators' CRDs + cluster RBAC out-of-band and keep
them out of Argo CD, leaving Argo CD with only the per-namespace Roles.

### Why the per-namespace RBAC is now a GitOps prerequisite

Namespaces + per-namespace RBAC are deployed by each product's ApplicationSet as
**sync-wave `-2`** prerequisites (the `manifests/prereq/` bundle), before the
operator (wave `0`). This is possible because the ONE out-of-band cluster grant
(item 1) allows the controller to create namespaced `roles`/`rolebindings`
cluster-wide — so Argo CD lays down its own per-namespace admin declaratively.

Only the **cluster grant** itself, the **AppProject**, and the **ApplicationSets**
remain out-of-band (installed by the bootstrap Helm chart) — chicken-and-egg:
Argo CD needs the cluster grant *before* it can reconcile ClusterRoles /
cross-namespace resources, so it cannot create its own cluster grant.

### Adding a managed namespace

1. Ship a `Role` + `RoleBinding` for it in the **product's** own
   `manifests/prereq/argocd-rbac.yaml` (`sync-wave: "-2"`, bound to
   `argocd-application-controller` in `argocd`). Its ApplicationSet deploys it as
   a prerequisite.
2. Add the namespace to `project.destinationNamespaces` in the bootstrap chart
   values so the AppProject
   [`bootstrap/templates/appproject.yaml`](../../infrastructure/bootstrap/templates/appproject.yaml)
   admits it as a `destination` (the list is explicit).
3. If the product installs a cluster kind not already in the narrow ClusterRole,
   add that kind to `argo-cd/manifests/rbac.yaml` and re-run
   `scripts/bootstrap/deploy-argo-cd.sh kind`.

> The AppProject is an Argo CD-level guardrail (which namespaces an app *may*
> target); the RBAC above is the Kubernetes-level enforcement (what the controller
> *can* actually do). Both must permit a namespace.

## Access

Exposed at `cd.argo.kind.archistrate.dev` through kgateway
([`manifests/httproute.yaml`](../../infrastructure/environments/kind/deprecated/argo-cd/manifests/httproute.yaml));
add `127.0.0.1 cd.argo.kind.archistrate.dev` to `/etc/hosts`.

```bash
# Admin password (initial):
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
# CLI (self-signed cert → --insecure):
argocd login --insecure --grpc-web cd.argo.kind.archistrate.dev --username admin
```
