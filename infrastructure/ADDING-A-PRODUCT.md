# Adding a new product — agent playbook

Mechanical, copy-paste guide for adding a new **product** (platform) to this
infrastructure monorepo and wiring it into **Argo CD**. Written so a small/cheap
model can execute it end-to-end. Follow the steps in order; each step lists the
exact file, a template, and the gotchas.

**Concrete examples already in the repo** (copy their shape):
- `external-secrets` — simplest: one chart, one component.
- `postgres` — two charts (operator + cluster), CRDs, raw manifests, migrations.
- `argo-cd` — single chart, self-managed, namespace-scoped RBAC, gateway route.

Related docs: [platforms/postgres/docs/README.md](../platforms/postgres/docs/README.md)
(GitOps upgrade flow), [releases/README.md](releases/README.md) (app-of-apps),
[releases/ARGO.md](releases/ARGO.md) (script vs GitOps),
[platforms/argo-cd/README.md](../platforms/argo-cd/README.md) (RBAC model).

---

## Mental model (the pipeline)

```
registry.yaml (chart pin)  ──mirror-charts.sh──▶  infrastructure/charts/<chart>/   (vendored, in git)
images/<comp>/images.yaml  ──mirror-images.sh──▶  GHCR mirror + recorded digest
environments/<env>/<product>/<component>-values.yaml   (per-env chart overrides, references the mirrored image)
environments/<env>/<product>/manifests/*.yaml          (raw manifests the chart can't express)
releases/<env>-<product>-<component>.yaml  (Argo CD Application: chart + values)
releases/<env>-<product>.yaml              (app-of-apps parent; renders the components)
releases/<env>.yaml                        (ROOT app-of-apps; include list of product parents)
projects/<env>.yaml                        (AppProject: allowed destination namespaces)
```

- **Charts are vendored** into git (not pulled at sync). **Images are mirrored** to
  GHCR and referenced by the values file.
- Argo CD reconciles the vendored chart + values from `main` (per-env root →
  product parent → component apps).

---

## Naming conventions & gotchas (READ FIRST)

- File names: `<env>-<product>.yaml` (parent, one hyphen after env),
  `<env>-<product>-<component>.yaml` (component, two hyphens after env).
  `env` ∈ `kind`, `dev`, `prod`.
- **Root wiring differs by environment.** The **kind** root
  (`releases/kind.yaml`) lists product **parents explicitly** in
  `directory.include` — you MUST add the new parent file to that list. The
  **dev/prod** roots use globs (`include: "<env>-*.yaml"`,
  `exclude: "<env>-*-*.yaml"`), so a **hyphen-free** product parent is picked up
  automatically. A **hyphenated product name** (e.g. `external-secrets`) breaks
  the dev/prod glob — its parent `<env>-<product>.yaml` matches the
  `<env>-*-*.yaml` exclude and is silently dropped — so prefer single-word
  product names, or switch that env's root to an explicit include list. The
  parent's own child glob `"<env>-<product>-*.yaml"` is always fine (it never
  matches the parent file, which has no trailing hyphen after the product).
- **Image ↔ values coupling:** bumping the `tag` in `images.yaml` only changes
  what gets mirrored. The workload uses the image string in the **values** file —
  update both, together.
- **Sync waves:** operator/CRDs/prereqs at `sync-wave: "0"`, dependent workloads
  at `"1"`. The parent app-of-apps enforces ordering across the child apps.
- **Multi-source `$values`:** component apps render the vendored chart (source 1)
  with a values file pulled via the `$values` ref (source 2). Keep both sources.
- `targetRevision: main` is baked into every Application (kind local-branch
  testing overrides it with `ARGOCD_TARGET_REVISION=<branch>`).
- **Values-file names are a convention, not a requirement:** use
  `<component>-values.yaml` for multi-component products; a single-component
  product may use `values.yaml` if the release Application and validation map
  use that same path.

## Operator product decision (required before editing files)

Before adding a chart, classify the product. An **operator chart** installs a
controller and often CRDs, but may not install the workload it controls.

| Question | Record the answer in the product README and release design |
| --- | --- |
| Does the chart bundle CRDs or cluster RBAC? | Which cluster-scoped kinds require the Argo CD bootstrap ClusterRole? |
| Does the chart create the actual workload? | If no, create a separate GitOps component for its custom resources at wave `1`. |
| What starts at wave `0`? | Operator/CRDs/prerequisites. |
| What starts at wave `1`? | Workload CRs that require the operator/CRDs to be Healthy. |
| Which images run now vs later? | Operator/controller images now; workload images when a CR is introduced. |

Example: Strimzi's operator chart installs the controller + Kafka CRDs at wave
`0`; it does **not** create Kafka brokers. A later `Kafka` custom resource is a
separate wave-`1` component. No second Helm chart is required.

---

## Step-by-step

Assume placeholders: `<product>` (e.g. `kafka`), `<chart>` (chart dir name, often
same as product), `<component>` (e.g. `operator`), `<namespace>`, `<env>`.

### 1. Pin the chart — [registry.yaml](registry.yaml)

Add under `charts:`:

```yaml
  - name: <chart>
    upstreamRepo: "https://<upstream-helm-repo>"
    upstreamName: "<upstream-chart-name>"
    version: "<x.y.z>"
```

`upstreamRepo` supports either a traditional HTTP chart repository or an OCI
prefix:

```yaml
# Traditional Helm repository
upstreamRepo: "https://charts.example.com"
# OCI registry; mirror-charts.sh pulls oci://<registry>/<namespace>/<upstreamName>
upstreamRepo: "oci://quay.io/example-helm"
```

Do not invent a separate `*-crds` chart pin unless it actually exists and is
publicly pullable. First inspect the main chart: many operator charts bundle
their CRDs under `crds/`.

### 2. Vendor the chart

```bash
scripts/staging/mirror-charts.sh <chart>     # → infrastructure/charts/<chart>/ (commit it)
```

Inspect the vendored chart before proceeding:

```bash
find infrastructure/charts/<chart>/crds -type f 2>/dev/null || true
helm template <release> infrastructure/charts/<chart> --include-crds >/tmp/<chart>.yaml
```

### 2a. CRD lifecycle policy (required for operator charts)

Record whether the chart contains CRDs and how upgrades are performed. Do **not**
assume a normal Helm/Argo CD sync upgrades CRDs the same way it upgrades normal
templates. Before upgrading an operator chart, review the CRD diff and follow
the upstream operator's documented CRD-upgrade procedure; apply CRDs separately
when that procedure requires it. Keep CRDs at wave `0`; never allow dependent
custom resources to sync first.

### 3. Track the image(s) — `infrastructure/images/<component>/images.yaml`

```yaml
images:
  - name: <image-name>
    role: <component>
    source: "<upstream/registry/image>"     # e.g. ghcr.io/org/image
    tag: "<image-tag>"
    digest: ""                               # filled by mirror-images.sh
```

Mirrors to `<registry.target>/images/<image-name>:<tag>`
(`registry.target` is in [registry.yaml](registry.yaml)).

Create an image inventory before selecting entries:

| Image | Used by | Needed now? | Mirror decision |
| --- | --- | --- | --- |
| `<operator-image>` | chart-installed controller | yes | mirror + reference in values |
| `<workload-image>` | later custom resource/workload | no until that CR exists | add before adding the CR |
| dependency image | chart dependency | assess separately | mirror or explicitly allow upstream pull |

This prevents an operator-only deployment from accidentally claiming that its
future workload images are available.

### 4. Mirror the image(s)

Runs in CI on any branch push touching `images/**`; or locally:

```bash
scripts/staging/mirror-images.sh <component>
```

### 5. Per-env values — `infrastructure/environments/<env>/<product>/<component>-values.yaml`

Only overrides. Reference the **mirrored** image + pull secret. Example shape:

```yaml
image:
  repository: "<registry.target>/images/<image-name>"   # the GHCR mirror
  tag: "<image-tag>"                                     # keep in sync with images.yaml
imagePullSecrets:
  - name: ghcr-pull-secret
```

Create one per environment you support (`kind`, and later `dev`/`prod`).
The chart's actual value schema may differ from the generic example (for
example, registry/repository/name/tag fields); inspect `helm show values` and
verify the rendered image in step 11.

### 6. Raw manifests and Kustomize bundles (choose location deliberately)

Before creating raw YAML, decide whether it is **environment-specific** or a
truly shared product artifact. Do not put a kind/dev/prod overlay in
`infrastructure/products/` merely because it is a custom resource.

| Resource characteristic | Correct location | Example |
| --- | --- | --- |
| Tied to one environment's topology, storage, hostname, replica count, or secret wiring | `infrastructure/environments/<env>/<product>/manifests/` | kind local PVs, an HTTPRoute, an `ExternalSecret`, a single-node Kafka CR |
| Multiple related raw resources for one environment | `.../manifests/<component>/kustomization.yaml` | `kind/.../manifests/cluster/` containing StorageClass, PV, and workload CRs |
| Shared, environment-agnostic artifact consumed by multiple environments | `infrastructure/products/<product>/` | application migration SQL or a reusable Kustomize base with no env values |

Environment manifests may be applied out-of-band by a bootstrap script (namespace,
RBAC, pull secret) or GitOps-managed by a dedicated Kustomize Application. For a
wave-`1` workload CR bundle, add a component Application whose `source.path`
points at the environment's `manifests/<component>` directory; do not try to put
the workload CR into the operator Helm values.

### 7. Releases (Argo CD app-of-apps)

**Component app** — `infrastructure/releases/<env>-<product>-<component>.yaml`:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: <env>-<product>-<component>
  namespace: argocd
  annotations:
    argocd.argoproj.io/sync-wave: "0"        # "1" for workloads that need CRDs first
  finalizers:
    - resources-finalizer.argocd.argoproj.io
spec:
  project: <env>
  destination:
    server: https://kubernetes.default.svc
    namespace: <namespace>
  sources:
    - repoURL: https://github.com/senglehardt/devenv.git
      targetRevision: main
      path: infrastructure/charts/<chart>
      helm:
        releaseName: <release-name>
        valueFiles:
          - $values/infrastructure/environments/<env>/<product>/<component>-values.yaml
    - repoURL: https://github.com/senglehardt/devenv.git
      targetRevision: main
      ref: values
  syncPolicy:
    automated: { prune: true, selfHeal: true }
    syncOptions: [CreateNamespace=true, ServerSideApply=true]
```

**Parent app-of-apps** — `infrastructure/releases/<env>-<product>.yaml`:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: <env>-<product>
  namespace: argocd
  finalizers:
    - resources-finalizer.argocd.argoproj.io
spec:
  project: <env>
  destination:
    server: https://kubernetes.default.svc
    namespace: argocd
  source:
    repoURL: https://github.com/senglehardt/devenv.git
    targetRevision: main
    path: infrastructure/releases
    directory:
      recurse: false
      include: "<env>-<product>-*.yaml"
  syncPolicy:
    automated: { prune: true, selfHeal: true }
    syncOptions: [ServerSideApply=true]
```

**Register the parent in the ROOT** — `infrastructure/releases/<env>.yaml`. Add the
parent filename to the explicit `directory.include` list (mind the multi-line
backslash string). For `kind.yaml`:

```yaml
      include: "{\
        kind-postgres.yaml,\
        kind-external-secrets.yaml,\
        kind-argo-cd.yaml,\
        kind-<product>.yaml\
        }"
```

> `dev.yaml`/`prod.yaml` roots use `include: "<env>-*.yaml"` + `exclude:
> "<env>-*-*.yaml"`; a hyphen-free product needs no change, a hyphenated one must
> be handled like kind's explicit list.

### 8. AppProject destinations — `infrastructure/projects/<env>.yaml`

Add each namespace the product deploys into:

```yaml
    - server: https://kubernetes.default.svc
      namespace: <namespace>
```

### 9. Argo CD RBAC (namespace-scoped install)

Argo CD here is **namespace-scoped** (`createClusterRoles: false`), so its
controller SA needs explicit grants — see
[platforms/argo-cd/README.md](../platforms/argo-cd/README.md).

- **Namespaced resources (owned by THIS product):** ship a `Role` + `RoleBinding`
  for `<namespace>` in the product's own
  `environments/<env>/<product>/manifests/argocd-rbac.yaml`, binding
  `argocd-application-controller` (ns `argocd`). Copy
  [postgres's](environments/kind/postgres/manifests/argocd-rbac.yaml). Apply it
  from the product's installer when the namespace is created — do **not** put it
  in argo-cd's `rbac.yaml` (that would fail when the namespace doesn't exist yet).
- **CRDs / cluster-scoped resources:** already covered by the single narrow
  `ClusterRole` in [argo-cd/manifests/rbac.yaml](environments/kind/argo-cd/manifests/rbac.yaml)
  (CRDs, cluster RBAC, webhooks, StorageClass, namespaces). No change unless the
  chart needs a cluster kind not listed there — then add that kind to the
  `ClusterRole` rules and re-run `scripts/bootstrap/deploy-argo-cd.sh kind`.

For every environment that has a release Application, create the corresponding
product-owned `manifests/argocd-rbac.yaml` and a bootstrap path
(`scripts/bootstrap/deploy-<product>.sh`) that creates the namespace and applies
it **before** Argo CD syncs the product. Update the AppProject destination in the
same change. A kind-only bootstrap script is not sufficient if dev/prod
Applications are enabled.

### 10. Validation map — [scripts/staging/validate-helm.sh](../scripts/staging/validate-helm.sh)

Add to `CHART_VALUES` (key = chart dir, value = env-relative values path):

```bash
  ["<chart>"]="<product>/<component>-values.yaml"
```

### 11. Validate

```bash
scripts/staging/validate-helm.sh kind dev prod     # helm lint + template all charts × envs
```

Also sanity-check new YAML: `yq -e '.' <file>` and `bash -n <script>`.

For each operator product, run these targeted checks too:

```bash
# Confirm the exact image reference that Kubernetes will pull.
helm template <release> infrastructure/charts/<chart> \
  -f infrastructure/environments/kind/<product>/<values-file> --include-crds \
  | grep 'image:.*<registry.target>/images/<image-name>:<tag>'

# Confirm the AppProject/root/product files parse and the product parent is included.
yq -e '.' infrastructure/releases/kind-<product>.yaml
yq -r '.spec.source.directory.include' infrastructure/releases/kind.yaml

# After bootstrap, confirm the controller may manage the target namespace.
kubectl auth can-i --as=system:serviceaccount:argocd:argocd-application-controller \
  '*' '*' -n <namespace>
```

### 11a. Prevent API-defaulting drift

After the first Argo CD sync, confirm every managed resource is `Synced`. API
servers and controllers can write default values into live resources; if those
values are omitted from Git, Argo CD repeatedly reports `OutOfSync` despite a
healthy workload. Declare stable defaults explicitly in the source manifest
rather than broadly ignoring differences.

Examples: Gateway API admission can default route `parentRefs.group`/`kind` and
`backendRefs.group`/`kind`/`weight`; External Secrets Operator can default
`remoteRef.conversionStrategy`, `remoteRef.decodingStrategy`,
`remoteRef.metadataPolicy`, and Secret template engine/merge settings. Do not
copy `status`, generated IDs, timestamps, or controller-owned dynamic fields
into Git.

### 12. Deploy

Script folders (by purpose):
- `scripts/bootstrap/` — **GitOps prerequisites** (objects only: namespaces, Argo
  CD RBAC, pull secrets). No charts/CRs. Env-parameterized (`kind`/`dev`/`prod`);
  the kind flow calls these from `scripts/kind/deploy-kind.sh`.
- `scripts/manual/` — **imperative, Argo CD-independent installers** (`helm
  install` the whole product) — the local alternative to GitOps.
- `scripts/kind/` — kind cluster lifecycle (`deploy-kind.sh`, `deploy-kgateway.sh`).

- **GitOps:** merge to `main`; the root app-of-apps picks up the new parent and
  its components. Or `scripts/argocd/argocd-sync.sh <env>` to register/observe.
- **Local branch test on kind:** push the branch, then
  `ARGOCD_TARGET_REVISION=<branch> scripts/argocd/argocd-sync.sh kind`.
- **Bootstrap (if the product needs GitOps prereqs):** add
  `scripts/bootstrap/deploy-<product>.sh` (objects only, modeled on
  `deploy-kafka.sh`) that creates the namespace(s) + applies `argocd-rbac.yaml`
  (+ pull secret), and call it from `scripts/kind/deploy-kind.sh`. Cluster-scoped
  kinds the product's GitOps manifests create (e.g. PersistentVolumes) must be
  allowed in `argo-cd/manifests/rbac.yaml`.
- **Imperative (optional):** add `scripts/manual/deploy-<product>.sh` modeled on
  `deploy-external-secrets.sh` if you want a non-GitOps install path.

---

## Final checklist

- [ ] `registry.yaml` chart pinned; chart vendored under `infrastructure/charts/<chart>/`
- [ ] upstream repository type verified (HTTP or OCI); no non-existent split CRD chart pin
- [ ] operator decision recorded: chart-installed components, CRDs, wave-`0` operator,
      and any future wave-`1` workload custom resources
- [ ] CRD upgrade procedure reviewed and documented from upstream
- [ ] `images/<component>/images.yaml` added; image mirrored (CI or script)
- [ ] image inventory identifies controller, future workload, and dependency images
- [ ] `<component>-values.yaml` per env; image string matches the mirror + tag
- [ ] raw `manifests/` added if needed
- [ ] component app(s) + parent app created; correct `sync-wave`
- [ ] parent added to ROOT `include` (explicit list if the name has a hyphen)
- [ ] namespace(s) added to `projects/<env>.yaml`
- [ ] Argo CD RBAC: per-namespace Role/RoleBinding (+ ClusterRole kind if novel);
      re-ran `deploy-argo-cd.sh`
- [ ] Argo CD comparison is `Synced` after the first reconciliation; stable API/
  controller defaults are declared explicitly in source manifests
- [ ] `validate-helm.sh` `CHART_VALUES` updated; `validate-helm.sh kind dev prod` green
- [ ] `yq`/`bash -n` sanity checks pass

## Common failure modes

| Symptom | Cause | Fix |
| --- | --- | --- |
| Product not deployed by root | Parent not in ROOT `include` list | Add `kind-<product>.yaml` to the explicit list |
| `helm template` fails for the product | Bad values overlay | Fix `<product>/<component>-values.yaml`; never edit the vendored chart |
| `ImagePullBackOff` | Image not mirrored / wrong tag / missing pull secret | Run `mirror-images.sh`; align `images.yaml` tag with values; ensure `ghcr-pull-secret` |
| App `OutOfSync` on CRDs / forbidden | Namespace-scoped RBAC gap | Add per-namespace Role (or a cluster kind to the ClusterRole); re-run `deploy-argo-cd.sh` |
| Healthy resource remains `OutOfSync` after every sync | API server or controller defaulted fields omitted from Git | Add only stable defaults to the manifest; do not commit `status` or generated fields |
| App rejected by project | Namespace not whitelisted | Add destination to `projects/<env>.yaml` |
| Wave 1 syncs before CRDs exist | Missing/incorrect `sync-wave` | Operator/CRDs `"0"`, workloads `"1"` |
| OCI chart cannot vendor | Used `--repo` syntax or bad OCI path | Use `oci://` in `upstreamRepo`; verify `helm show chart <OCI-ref>` |
| Operator is Healthy but no workload exists | Operator chart only installs controller/CRDs | Add the product's wave-`1` custom-resource Application |
| Operator upgrade breaks CRs | CRD upgrade was assumed to be normal Helm sync | Review/apply CRDs using the upstream documented procedure |
