# Argo CD bootstrap chart

The **one manual step** that stands up GitOps. A small umbrella Helm chart that
installs Argo CD + the handover objects (AppProject, controller cluster RBAC,
kgateway HTTPRoute). It **does not define products** — those are explicit static
ApplicationSets (see below), applied by `deploy-argo-cd.sh` after the chart.

```
scripts/bootstrap/deploy-argo-cd.sh kind
# = helm dependency build + helm upgrade --install argocd infrastructure/bootstrap
#   + kubectl apply the static ApplicationSets under environments/kind/applicationsets/
```

Argo CD itself is **not** managed by Argo CD: a merged change to `environments/<env>/bootstrap/values.yaml`
(for example an `argocd-cm` setting) takes effect only when this chart is applied again. Re-run
`deploy-argo-cd.sh`, or only its `helm upgrade --install argocd infrastructure/bootstrap -n argocd -f
infrastructure/environments/<env>/bootstrap/values.yaml --wait` step, adding `-f` for each file in
`BOOTSTRAP_VALUES_EXTRA` (check the change first: diff `helm get manifest argocd -n argocd` against
`helm template`).

## What it renders

| Template | Purpose |
| --- | --- |
| `argo-cd` subchart | Installs Argo CD (HA, namespace-scoped, multi-tenant). |
| `crds/` | The 3 argo CRDs (Application/ApplicationSet/AppProject), installed **first** so the AppProject applies in the same release. |
| `templates/appproject.yaml` | The `AppProject` scoping the products (explicit namespace list in values). |
| `templates/cluster-rbac.yaml` | The ONE out-of-band controller cluster grant (also allows namespaced `roles`/`rolebindings` so per-namespace RBAC can be a GitOps prereq). |
| `templates/httproute.yaml` | kgateway HTTPRoute for the Argo CD UI. |

Argo CD **Application health checks** and **ApplicationSet Progressive Syncs** are
enabled in the argo-cd `configs` (needed by the ApplicationSets' RollingSync).

## Products = explicit static ApplicationSets

Product definitions are **plain, reviewable YAML** — one `ApplicationSet` file per
tier under [`../environments/<env>/applicationsets/`](../environments/kind/applicationsets):

```
environments/kind/applicationsets/
  kind-shared-infra.yaml   # external-secrets (ESO)
  kind-postgres.yaml       # operator (+ commented cluster stack)
  kind-kafka.yaml
  kind-kagent.yaml
```

Each is a standard ApplicationSet: a `list` generator with one explicit element
per component, a `RollingSync` strategy (sync-wave steps), a static `template`,
and a `templatePatch` (the only place goTemplate `if/else` is legal) that builds
each Application's **sources** — `helm` (chart + `$values`) or `path`
(directory/kustomize).

- **Toggle a product:** add/remove/edit its file (or comment elements, like the
  postgres cluster stack). The diff shows the exact operational change.
- **Bootstrap a subset (deploy only some products):** set
  `applicationSets.include` (glob / brace-list) in
  `environments/<env>/bootstrap/values.yaml` — the self-managed
  `<env>-applicationsets` root then reconciles only the matched files. Argo CD
  itself always installs from this chart. Example (ESO + postgres + kagent,
  nothing else):

  ```yaml
  applicationSets:
    include: "{kind-shared-infra.yaml,kind-postgres.yaml,kind-kagent.yaml}"
  ```

  Empty/absent `include` = every file under `applicationsets/`. Use
  `applicationSets.exclude` for the inverse.
- **Per-machine layering:** `BOOTSTRAP_VALUES_EXTRA` (colon-separated values
  files, last wins) is layered on `values.yaml` by `deploy-argo-cd.sh` and
  `deploy-applicationsets.sh` alike, so the seeders follow the same subset.
  `kind/scripts/quickstart.sh up --without <tiers>` writes its opt-outs to
  `~/.local/state/archistrate/quickstart-values.yaml` this way
  ([QUICKSTART.md](../../QUICKSTART.md)). Re-run with the same variable: an
  upgrade without it drops the overlay.
- **Pick a branch:** each element's `targetRevision` (default `main`), or
  `ARGOCD_TARGET_REVISION=<branch> scripts/bootstrap/deploy-argo-cd.sh kind`
  rewrites them at apply time.
- **ESO gating:** RollingSync rolls out `wave -2 → 0 → 1`, and the `*-secrets`
  (ExternalSecret) sits at wave 0 while the workload is wave 1 — so kagent/
  postgres workloads don't start until ESO has materialised the secret.

## Prerequisites are GitOps now

Namespaces + the per-namespace Argo CD controller RBAC are **not** created by
scripts any more — each product ships a `manifests/prereq/` bundle
(namespaces + `argocd-rbac.yaml`) that its ApplicationSet deploys at **sync-wave
`-2`**, before the operator (wave `0`). The broadened cluster ClusterRole in
`cluster-rbac.yaml` lets the controller lay down those namespaced grants itself.

What remains genuinely out-of-band (true secrets / host config): the kagent
`OPENAI_API_KEY` backing secret, the postgres vault secret, and the kafka
`/etc/hosts` entries. See `scripts/bootstrap/deploy-{kafka,kagent}.sh`.

## Registry auth is node-level (no imagePullSecrets)

Image pull auth is handled at the **node**, not per-namespace. `deploy-kind.sh`
generates a Docker `config.json` from your local `GHCR_USER`/`GHCR_TOKEN` and
mounts it into the kind nodes at `/var/lib/kubelet/config.json`; the kubelet uses
it as a cluster-wide pull credential. So **no `imagePullSecrets` are needed in
any manifest**, and Argo CD never manages a registry secret — the repo stays
clean of infrastructure credentials. The generated file
(`kind/.ghcr-docker-config.json`) is gitignored; only the blank mount +
`kind/ghcr-docker-config.json.example` template are committed.

This is the local analog of the cloud pattern:

| | kind | AKS | EKS |
| --- | --- | --- | --- |
| Node pull auth | kubelet `config.json` | `az aks update --attach-acr` (kubelet MI `AcrPull`) | node IAM role `AmazonEC2ContainerRegistryReadOnly` |

On AKS/EKS the workload/app **secrets** (not registry) come from Key Vault /
Secrets Manager via ESO using **Workload Identity** — Argo CD manages the
`ExternalSecret`/`SecretStore` CRs, ESO (not Argo CD) holds the vault access.

## Self-management & dev/prod (TODO)

- **Argo CD self-management** is not wired up by default; add a static
  ApplicationSet element pointing at the vendored argo-cd chart (and commit
  `bootstrap/charts`) if you want Argo CD to manage itself.
- **dev/prod:** the chart's own `values.yaml` is **env-agnostic** — every
  environment-specific value (`global.environment`/`project`/`domain`/`image`,
  `project.destinationNamespaces`, and the Argo CD HA sizing / replica counts)
  lives ONLY in the per-env overlay `environments/<env>/bootstrap/values.yaml`.
  To onboard dev/prod, copy the kind overlay to
  `environments/<env>/bootstrap/values.yaml` and set those values (image repo
  differs by registry — GHCR on kind, ACR/ECR on AKS/EKS; keep hard pod
  anti-affinity ON for multi-node clusters), plus (AKS/EKS) storage/gateway
  specifics + registry auth (attach-ACR / ECR instead of the kind kubelet
  `config.json`). Mirror the static ApplicationSets under
  `environments/<env>/applicationsets/`, repointing the `environments/kind/...`
  value/manifest paths in each element. The base chart is reused as-is — no
  chart edits per env.

## Legacy path

The previous app-of-apps tree is preserved under
[`deprecated/infrastructure/releases/app_of_apps`](../../deprecated/infrastructure/releases/app_of_apps) (grouped roots, no monolithic
`kind` root). Switch back with `deprecated/scripts/argocd/argocd-app-of-apps-sync.sh`.
