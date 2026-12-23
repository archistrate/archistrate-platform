# Upgrading a product's Helm chart (canonical DevOps process)

Product-agnostic sequence for shipping a **chart** and/or **image** bump through
staging → GitOps. Placeholders: `<product>` (e.g. `postgres`, `kafka`),
`<chart>` (chart dir under `charts/`), `<component>` (image role, e.g.
`operator`), `<values-file>` (e.g. `operator-values.yaml`). The chart track and
image track are independent; they converge at validation.

Scripts live in [`scripts/staging`](../scripts/staging) and
[`scripts/bootstrap`](../scripts/bootstrap). GitHub Actions:
`mirror-charts.yml`, `mirror-images.yml`, `build-images.yml` (platform-built images).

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
   Local fixes in `infrastructure/chart-patches/<chart>/*.patch` are re-applied
   automatically; if one no longer applies, the script fails that chart. Rebase
   the patch, or drop it if upstream fixed the issue.

## B. Image track (independent of A)

3. **Bump the tag** in `infrastructure/images/<component>/images.yaml`.
4. **Bump the matching image ref** in the values that consume it —
   `infrastructure/environments/<env>/<product>/<values-file>`. `images.yaml`
   and the values ref move **together**.

> **Platform-built images** (an `images.yaml` entry with a `build:` block, e.g.
> `opensearch`, `opensearch-mcp-server`): bump the version in BOTH the entry's
> `tag` and its `build.args` (and any pinned version inside the `Dockerfile`),
> then verify locally with `DRY_RUN=1 scripts/staging/build-images.sh <component>`.
> On push, `build-images.yml` (not `mirror-images.yml`) builds + pushes the tag
> and records the digest. A plugin/package change WITHOUT an upstream version
> change needs a new tag scheme (prod ECR tags are immutable) — see "Special
> case — OpenSearch".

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
   `ARGOCD_TARGET_REVISION=<branch> deprecated/scripts/argocd/argocd-app-of-apps-sync.sh kind`.)*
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
  to it; `argocd-app-of-apps-sync.sh` is the legacy app-of-apps launcher.
- Argo CD syncs the **remote** branch — push **before** you sync; `mirror-images`
  runs in **CI on push** (or pre-seed with `mirror-images.sh`).
- **Kubernetes floor is 1.37** (Agent Substrate needs PodCertificateRequest +
  ClusterTrustBundle GA; EKS cannot enable beta APIs). Never let the kind node
  image or EKS `kubernetes_version` drop below it; EKS upgrades one minor at a
  time.
- **Validate CRs, not just charts.** `validate-helm.sh` renders charts; custom
  resources in `manifests/` (and other tiers that consume the product's CRDs)
  are only checked by the API server at sync. After a CRD bump, validate them
  offline against the new CRD schemas with unknown fields rejected.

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

## Special case — agentgateway (two OCI charts + provisioned data-plane image)

agentgateway is a normal chart-based product on the **ApplicationSet path**, but
with three wrinkles worth calling out when upgrading:

1. **Two OCI charts move together.** Bump **both** `agentgateway-crds` and
   `agentgateway` in [`registry.yaml`](registry.yaml) to the same `v<x.y.z>`
   (the tag carries a `v` prefix, e.g. `v1.7.0`), then re-vendor both:

   ```bash
   scripts/staging/mirror-charts.sh agentgateway-crds agentgateway
   ```

   **Review the `agentgateway.dev` CRD diff** (`agentgatewaypolicies`,
   `agentgatewaybackends`, `agentgatewaymodels`, `agentgatewayparameters`) — the
   CRDs sync at wave `0`, ahead of the controller (wave `1`) and the data-plane
   CRs (wave `2`). Do **not** re-vendor or bump the Kubernetes Gateway API CRDs
   here — those are owned by the out-of-band kgateway bootstrap
   (`kind/scripts/deploy-kgateway.sh`), a cross-product prerequisite.

2. **Two images move together (controller + provisioned proxy).** Bump the tag
   in `images/agentgateway/images.yaml` for **both** `agentgateway-controller`
   **and** `agentgateway` (the data-plane proxy the controller provisions), then
   bump the matching refs in
   `environments/kind/agentgateway/values.yaml` — `controller.image.tag` **and**
   `proxy.image.tag`. The proxy tag is **mandatory**: the controller injects the
   proxy image into each provisioned Gateway via `AGW_PROXY_IMAGE_*`, and an
   empty tag falls back to the upstream default (bypassing the GHCR mirror). Keep
   all four (both chart versions + both image tags) on the same version as the
   chart `appVersion`.

3. **Validate the provisioned image, not just the Deployment.** `validate-helm.sh`
   lints/templates the `agentgateway` chart with the values file, but the proxy
   image only shows up in the controller **env**, so confirm it explicitly:

   ```bash
   helm template agentgateway infrastructure/charts/agentgateway \
     -f infrastructure/environments/kind/agentgateway/values.yaml -n agentgateway-system \
     | grep -A1 -E 'AGW_PROXY_IMAGE_(REGISTRY|REPOSITORY|TAG)'
   ```

The `agentgateway` GatewayClass is created by the controller at runtime (not a
manifest), and inbound JWT validation is JWKS-based against Keycloak — neither
needs a values change on a routine version bump.

4. **Coupled to Agent Substrate.** substrate's router and egress gateway ARE
   agentgateway: the substrate chart pins one agentgateway digest
   (`images.agentgateway`) and the substrate tier reuses this product's mirror
   for it. Move agentgateway to the version the target substrate release pins
   (v1.7.0 for substrate 1.0.x) — compare the digest in
   `charts/substrate/values.yaml` with `images/agentgateway/images.yaml`.
5. **Validate CRs against the new CRD schemas offline** (Helm/Argo CD only see
   the server's verdict at sync): every `agentgateway.dev` CR in
   `environments/*/{agentgateway,kagent,opensearch}/manifests` should validate
   against `charts/agentgateway-crds/templates` with unknown fields rejected.

## Special case — kagent (major upgrade 0.9 → 1.0)

kagent 1.0 is a re-architecture, not a chart bump. Read the release notes and
[platforms/kagent/README.md "Migrating an existing 0.9 install"](../platforms/kagent/README.md)
first. What changed and what the platform does about it:

| 1.0 change | Platform consequence |
| --- | --- |
| CRD group `kagent.dev/v1alpha2` → **`api.kagent.dev/v1alpha3`** (new CRDs, no conversion) | Every Agent/ModelConfig/RemoteMCPServer manifest is rewritten — including **other tiers'** (`opensearch/manifests/kagent-rag.yaml`). Old CRs are pruned with the old CRDs: export first. |
| Agents run as **Agent Substrate actors** (deployment-backed agents removed) | Requires the `substrate` tier (separate product) + a kagent-owned WorkerPool and platform Harness (`manifests/runtime`). |
| No bundled/URL-file database; **owner + read/write logins** with `SET ROLE` | `kagent-db-setup` Sync-hook Job runs the vendored upstream `setup.sql`; ESO renders two connection Secrets. Start from a fresh DB (schema not migrated). |
| kmcp, built-in agent charts, querydoc, grafana-mcp removed | Their values, images, ECR repos and pull-secret manifests are deleted. |
| Harness runtime images are **digest-pinned** and pulled by substrate's atelet | `images/kagent/images.yaml` records tag **and** digest. `config.harnessImages` points at the ECR mirror (dev/prod) and at the GHCR mirror (kind). atelet pulls anonymously on kind, so those three GHCR packages must be **public**. |
| kagent's MCP identity: the 0.x shared Keycloak service account via the `kagent-agentgateway-egress` proxy | **Retired.** Agents use per-actor Substrate Actor JWTs (`RemoteMCPServer.spec.actorJwt`) on agentgateway `/mcp/actors/*`. The `kagent` client is STANDARD-only. |
| oauth2-proxy subchart 7.x → 10.x | Image is `registry` + `repository` + tag (`v7.15.6`); `extraEnv` replaces the chart list (keep the sign-in checksum entry). |

For later **routine** kagent bumps (1.0.x → 1.y):

1. Upgrade the **substrate tier first** (kagent is a substrate client in its
   version-skew order), then bump `kagent-crds` + `kagent` together in
   `registry.yaml` and re-vendor (`mirror-charts.sh kagent-crds kagent`;
   `chart-patches/kagent/0001` must still apply — drop it once upstream renders
   the agent-facing RemoteMCPServers in the release namespace).
2. Re-vendor `products/kagent/db-setup/setup.sql` from the release tag
   (`go/core/pkg/postgressetup/setup.sql`) and diff it.
3. Image track: bump controller/ui/tools tags, and for the three harness images
   copy the new digests from `charts/kagent/files/builtin-harness-images.json`
   into `images/kagent/images.yaml` **and** every env's `config.harnessImages`
   (kind: GHCR, dev/prod: ECR; plus `release:`). On kind, new image packages
   created by the mirror must be made public (atelet pulls anonymously). The controller rejects a catalog whose `release` differs
   from its own version.
4. Validate: `validate-helm.sh kind dev prod`, then validate every
   `api.kagent.dev` CR (`kagent/manifests`, `opensearch/manifests/kagent-rag.yaml`)
   against `charts/kagent-crds/templates` offline.

## Special case — Agent Substrate (four charts, version-skew order)

The substrate tier ([platforms/substrate/README.md](../platforms/substrate/README.md))
installs four charts of ONE release (`kagent-dev/substrate`). Upstream's
version-skew policy fixes the upgrade order — a component may be at most one
release ahead of the components after it, never ahead of those before it:

```
substrate-crds -> substrate-podcert -> substrate-atelet -> substrate -> clients (kagent)
```

The tier's sync waves (0 → 1 → 2 → 3) encode that order, so a single PR that
bumps all four is applied in the right sequence. Procedure:

1. Read the release notes and `charts/substrate/README.md` upgrade notes
   (CRD storage-version migrations, preview gates, image-cache format,
   RustFS/Job recreation notes). Patch/minor releases within 1.x are
   compatible; a new major means reinstall.
2. **Chart track:** bump all four `substrate*` entries in `registry.yaml` to the
   same version and `mirror-charts.sh substrate-crds substrate-podcert
   substrate-atelet substrate`. Review the `ate.dev` CRD diff. The two
   platform patches in `chart-patches/substrate/` re-apply automatically
   (`0001` namespaced credential-provider Secret RBAC, `0002` configurable
   gVisor asset base URL). If one fails, rebase it on the new template, or
   drop it if upstream now covers it. Never hand-edit `charts/substrate`.
3. **Image track:** bump every `images/substrate/images.yaml` component to the
   release tag (`v<x.y.z>`, the charts' appVersion) and `image.tag` in the
   three values files per env. Bump `substrate-bootstrap` too: its
   `KUBECTL_ATE_VERSION` + both SHA-256s (from the release's `.sha256` assets)
   and a new tag (`v<x.y.z>-1`; ECR tags are immutable). If the chart pins a
   new `images.agentgateway` digest, move the agentgateway product first.
4. Re-vendor `products/substrate/db-setup/setup.sql`
   (`pkg/postgressetup/setup.sql`) and diff it.
5. **Validate:** `validate-helm.sh kind dev prod`; `DRY_RUN=1
   scripts/staging/build-images.sh substrate`; validate the kagent WorkerPool +
   Harness against the new `charts/substrate-crds` / `kagent-crds` schemas.
6. **Sandbox assets (dev/prod), BEFORE syncing:** if the chart's
   `gvisor-default` SandboxConfig added or changed a gVisor version, run
   `scripts/staging/mirror-substrate-assets.sh dev` (and `prod`), with AWS
   credentials that can write the assets bucket. On S3, a missing `s3://`
   asset has no internet fallback, so new nodes could not start sandboxes.
   `DRY_RUN=1` lists what would be copied.
7. Ship (D–F). After sync, `kubectl ate get workers` (all ACTIVE) and the
   `ate.dev/WorkerPool` health check.

Never rotate the bootstrap-created CA/JWT pools as part of an upgrade (see the
substrate README runbooks).

## Special case — Argo Workflows (SSO + S3 artifacts)

Argo Workflows / Argo Events bump through the normal tracks (A–F) — see
[platforms/argo-workflows/README.md "Upgrade"](../platforms/argo-workflows/README.md#upgrade).
Two extra checks, because the values carry functional overrides:

1. **SSO + artifact keys still render.** Helm silently ignores renamed keys, so
   after re-vendoring confirm `server.sso.*` and `artifactRepository.s3.*` still
   land in the controller ConfigMap (the argo-server reads SSO from there):

   ```bash
   helm template argo-workflows infrastructure/charts/argo-workflows -n argo-workflows-system \
     -f infrastructure/environments/dev/argo-workflows/argo-workflows-values.yaml \
     | grep -A20 -E '^ +(sso|artifactRepository):'
   ```

   Also confirm the server args still include `--auth-mode=sso`, and that the
   chart's ServiceAccount names (`argo-workflows`, `argo-workflows-server`) and
   aggregate ClusterRoles (`argo-workflows-admin`/`-view`, referenced by
   `manifests/sso.yaml`) are unchanged — the Terraform Pod Identity associations
   and the SSO RoleBindings depend on them.
2. **Keycloak / Terraform are separate.** The OIDC client is a product-owned
   `KeycloakOIDCClient` (no realm-import change on a version bump). The S3
   bucket + Pod Identity roles are Terraform (section "dev/prod (EKS)" below) —
   a chart bump never touches them unless a ServiceAccount name changes.

## Special case — cert-manager (platform PKI product)

cert-manager + trust-manager are normal vendored charts (A–F) with cluster-wide
blast radius — every product's TLS depends on them:

1. **Read the release notes first** (API removals, CRD changes). Bump
   `cert-manager` and/or `trust-manager` in [`registry.yaml`](registry.yaml),
   re-vendor (`scripts/staging/mirror-charts.sh cert-manager trust-manager`) and
   review the `crd-*.yaml` diff. CRDs are rendered by the chart
   (`crds.enabled: true`) and **kept** on uninstall (`crds.keep: true`), so a
   chart sync upgrades them in place.
2. **All images move together**: bump `images/cert-manager/images.yaml`
   (controller, webhook, cainjector, startupapicheck, acmesolver to the same
   `v<x.y.z>`; trust-manager separately) and every `image.tag` in
   `environments/<env>/cert-manager/*-values.yaml`. Confirm with
   `helm template … | grep -E 'image:|solver-image'` that nothing points at quay.io.
3. **Upgrade cert-manager before trust-manager** (waves 0 → 1); trust-manager's
   webhook certificate is issued by cert-manager.
4. **Verify after sync**: `kubectl get certificates -A` all `Ready`, `Bundle
   platform-ca-bundle` `Synced`, and a consumer still serves (e.g. OpenSearch
   cluster health green).

## Special case — OpenSearch (operator + cluster chart + built image)

Three independently versioned parts — bump them in this order and never skip a
compatibility row of the operator's matrix
(<https://github.com/opensearch-project/opensearch-k8s-operator#compatibility>):

1. **Operator** (`opensearch-operator` chart + `images/opensearch-operator`):
   re-vendor, then review the **CRD diff** (`charts/opensearch-operator/files/*.yaml`,
   rendered from `templates/crds.yaml`; they are too large for client-side apply —
   ServerSideApply is already on). Keep `legacyAPI.enabled: false`. Bump
   `manager.image.tag` in `operator-values.yaml`. Read the release notes for
   deprecations — the auxiliary CRDs (users/roles/ISM/templates/snapshot
   policies) are removed in v4; the platform does not use them.
2. **OpenSearch / Dashboards version** (data plane):
   - Snapshot first (dev/prod: `PUT _snapshot/platform-s3/pre-upgrade-<date>`,
     see platforms/opensearch/README.md §6 "Snapshots"), and **never downgrade** (Lucene indices are not
     backward compatible). Majors (`3.x → 4.x`) need the upstream
     breaking-changes review and usually an operator bump.
   - Bump `images/opensearch/images.yaml`: the `opensearch` entry's `tag` **and**
     `build.args.OPENSEARCH_VERSION` (the Dockerfile installs the
     `repository-s3` + `prometheus-exporter` plugins for exactly that version —
     confirm the exporter release `<version>.0` exists), and the
     `opensearch-dashboards` tag. They must be **identical**: the
     opensearch-cluster chart renders `<image>:<version>`.
   - Bump `cluster.general.version` **and** `cluster.dashboards.version` in
     `cluster-values.yaml` (lockstep).
   - Push; wait for `build-images.yml` + `mirror-images.yml`; Argo CD syncs and
     the operator performs a **quorum-safe rolling restart** (Lua health reports
     `UPGRADING` → Progressing until RUNNING/green-or-yellow).
   - Plugin-only rebuild for the SAME OpenSearch version: GHCR accepts an
     overwritten tag, prod ECR (immutable tags) does not — bump the OpenSearch
     version instead, or publish under a new image name.
3. **opensearch-cluster chart**: re-vendor and diff `templates/cluster.yaml`
   against our values — the chart silently ignores renamed keys and has
   null-valued defaults the CRD rejects (`dashboards.tls.secret` — we pin
   `dashboards.tls` explicitly). Render and check:

   ```bash
   helm template opensearch infrastructure/charts/opensearch-cluster -n opensearch \
     -f infrastructure/environments/kind/opensearch/cluster-values.yaml \
     | yq 'select(.kind=="OpenSearchCluster") | .spec.general.image, .spec.dashboards.image, .spec.security'
   ```
4. **Security / config payloads** are NOT version-coupled, but re-run the
   config Job's payloads against the new version on kind (the throwaway test in
   [platforms/opensearch/README.md](../platforms/opensearch/README.md) §1 applies
   them twice and expects "unchanged").
5. **Data Prepper (phase 2)**: the upstream `data-prepper` chart lags the image
   (chart app 2.8.0 vs image 2.16.x) — bump the image in values independently of
   the chart and re-check the pipeline schema.

## Special case — Spark (operator + platform-built runtime + library matrix)

Three independently versioned parts. The runtime is a **compatibility matrix**,
not a single version — always move it as a set:

| Component | Pinned | Constraint |
| --- | --- | --- |
| Apache Spark K8s Operator | chart `1.8.0` / image `1.0.0` | Kubernetes **>= 1.34**, Spark 4.x |
| Spark (base image) | `apache/spark:4.0.4-scala2.13-java21-python3-ubuntu` | Spark line supported by BOTH the Polaris Spark client and Delta |
| Polaris Spark client | `polaris-spark-4.0_2.13:1.8.0` **bundle** | bundles the Iceberg Spark runtime (1.11.0) — never add a second `iceberg-spark-runtime` jar; match the Polaris **server** minor |
| Delta | `delta-spark_4.0_2.13:4.2.0` | the version Polaris builds/tests its client with; Delta 4.3+ NPEs in `AbstractDeltaCatalogClient` when Polaris delegates `CREATE TABLE` (verified) |
| Hadoop S3A | `hadoop-aws:3.4.1` | **must equal** the image's `hadoop-client-*-3.4.1.jar` |
| AWS SDK v2 | `iceberg-aws-bundle:1.11.0` (SDK 2.44.4) + `s3-transfer-manager:2.44.4` | ONE SDK for S3A and Iceberg S3FileIO; transfer-manager version = bundle's SDK |
| Kafka | `spark-sql-kafka-0-10`/`spark-token-provider` = Spark version; `kafka-clients`/`commons-pool2` = Spark's parent-POM pins | |

1. **Operator** (`spark-kubernetes-operator` chart + `images/spark` operator
   entry): re-vendor (`mirror-charts.sh` re-applies
   `chart-patches/spark-kubernetes-operator/0001-workload-deletecollection.patch`
   — drop it once upstream grants `deletecollection`), review the **CRD diff**
   (`crds/*.yaml`; `v1` is the storage version) and the values schema (1.8.0
   uses `networkPolicy.enable`; upstream main renamed it `enabled`). Bump
   `image.tag` in every `operator-values.yaml`. Running SparkApplications
   survive an operator restart (workload resources are not owned by the release).
2. **Runtime image** (`images/spark/Dockerfile`): pick the new set from the
   table above (check Maven Central for `polaris-spark-<sparkMinor>`,
   `delta-spark_<sparkMinor>` and `iceberg-spark-runtime-<sparkMinor>`; the
   Polaris client is usually the laggard), update `SPARK_BASE_TAG`, every jar
   line **and its SHA-1** (`curl -s <maven-url>.sha1`), and bump the image tag
   revision (`4.0.4-1` → `4.0.4-2`, or `<newSpark>-1`) — prod ECR tags are
   immutable. Then:

   ```bash
   docker build -t spark:test infrastructure/images/spark     # checksums verified in-build
   # local-mode smoke: Delta + Iceberg writes, class loading (S3A, transfer manager,
   # Polaris catalog, Kafka source), S3A FileSystem init — see platforms/spark/README.md
   ```
   and run `lakehouse_smoke.py` against a throwaway Polaris (README "Local
   verification"). Update the tag in **every** reference: `defaults.json`
   (`spark.kubernetes.container.image`), `history-server.yaml`,
   `spark-connect/server.yaml` (+ `runtimeVersions.sparkVersion` if Spark moved),
   per env.
3. **After deploy**: `argo submit --from workflowtemplate/spark-platform-smoke
   --watch` in each environment (SparkPi + Iceberg/Delta via Polaris); for
   Kafka, `spark-kafka-to-lakehouse`. Then `scripts/spark/check-token-renewal.sh`
   (about 25 minutes): jobs that outlive their Polaris token still commit.
4. **Kubernetes floor**: the operator chart requires 1.34+ — keep EKS
   (`kubernetes_version`, Terraform) and the kind node image at or above it.

## Special case — ClickHouse (alpha operator + cluster chart)

The operator is **alpha**: read [platforms/clickhouse/README.md](../platforms/clickhouse/README.md) §1 first (what
contains the risk, and when to leave for Altinity). Upgrade in this order: **operator, Keeper, servers**.

1. **Operator, one version at a time.** Both charts always move together. In `registry.yaml` set the new version for
   `clickhouse-operator` **and** `clickhouse-cluster`, then:

   ```bash
   scripts/staging/mirror-charts.sh clickhouse-operator clickhouse-cluster
   git diff infrastructure/charts/clickhouse-operator/templates/crd/    # removed or renamed fields? served versions?
   scripts/staging/validate-helm.sh kind dev prod                       # step 3 checks our CRs against the new CRDs
   ```

   * If `chart-patches/clickhouse-operator/0001-manager-role-per-watched-namespace.patch` no longer applies, compare
     the manager Role's rules with upstream before you rebase it. Drop it once upstream renders the Role per watched
     namespace.
   * Bump `clickhouse-operator` in `images/clickhouse/images.yaml` (`v<chart version>`) and `manager.image.tag` in every
     `operator-values.yaml`.
   * Stay on `v1alpha1` until a release serves `v1alpha2` and documents the migration.
   * Compare the ports in every `clickhouse/manifests/networking.yaml` with `templateNetworkPolicy` in the operator's
     source: our NetworkPolicies replace the operator's.
2. **Keeper, then the servers.** Take a backup first (`scripts/clickhouse/restore.sh backup`). Use the newest patch of the LTS line, as the full
   four-part tag, the same for both images: `images/clickhouse/images.yaml`, then `keeper-values.yaml`, then
   `cluster-values.yaml`. Never downgrade across a feature release.
   When the new version fixes ClickHouse/ClickHouse#136141 (26.11, 26.12, or a later 26.8 patch), remove the slash at the
   end of `endpoint` in `environments/kind/polaris/manifests/config/files/polaris.json`, and its three notes (README §8).
3. **After each step**, run `scripts/clickhouse/check.sh --failover --kafka --grant --backup --grafana --lake --routes`. It tests every setting that we
   override, and an operator version can undo one without an error.

## Special case — Polaris (catalog server + admin tool + metastore schema)

1. Bump the `polaris` chart pin, re-vendor, and diff `values.yaml` /
   `templates/configmap.yaml` (`application.properties` is generated from
   values — renamed keys are silently dropped; render and grep it).
2. Bump **both** images together in `images/polaris/images.yaml` and every
   `polaris-values.yaml` + `manifests/bootstrap/kustomization.yaml`: the admin
   tool and server share the relational-jdbc schema and must be the same version.
3. **Schema migrations**: back up `polaris-db` first (CNPG backup / `pg_dump`).
   Read the release notes for metastore schema changes; the bootstrap Sync-hook
   Job is idempotent but does NOT migrate schemas by itself unless the release
   says so. Never downgrade after a schema change.
4. Re-run the config payloads (the config Job is idempotent — a no-op second
   sync proves convergence) and the Spark smoke workflow.
5. Keep the **Polaris Spark client** (Spark image) on the same minor as the
   server (see the Spark matrix above).

## Special case — monitoring (kube-prometheus-stack rendered twice + Grafana DB)

1. Bump the `kube-prometheus-stack` pin, re-vendor, and read the chart's
   `UPGRADE.md` for every major you cross (majors usually mean a Prometheus
   Operator CRD change).
2. **CRDs first.** They ship with the `prometheus-operator` release
   (`crds.enabled`, server-side apply). Diff `charts/crds/crds/` against the
   previous vendor; the operator and both releases must use the same chart
   version, so update `operator-values.yaml` and `stack-values.yaml` in one
   change.
3. Update every image in `images/monitoring/images.yaml` **and** every env's
   values together. node-exporter's values `tag` omits `-distroless` (the
   subchart appends it); the mirrored tag keeps it.
4. **Grafana majors** migrate the database schema on start (in `grafana-db`):
   back it up first and never downgrade afterwards. Re-check `grafana.ini`
   deprecations (`auth.generic_oauth` keys) and re-run a scripted SSO login for
   an admin, an editor, a viewer and a user without a role.
5. Verify after sync: all Prometheus targets `up` (`count by (job) (up)`), an
   invalid `PrometheusRule` is rejected (admission webhook), Grafana
   `/api/health` reports `database: ok`.

## Special case — Jaeger (one chart rendered twice + OpenSearch storage)

1. Bump the `jaeger` pin in `registry.yaml`, re-vendor
   (`scripts/staging/mirror-charts.sh jaeger`). The chart patch
   `chart-patches/jaeger/0001-release-scoped-configmaps.patch` must still apply
   (two releases share the `jaeger` namespace); drop it once upstream names the
   ConfigMaps per release.
2. Bump `images/jaeger/images.yaml` **and** `jaeger.image.tag` in all six
   values files (`<env>/jaeger/{collector,query}-values.yaml`) together.
   Collector and query must run the same version.
3. Jaeger v2 is an OpenTelemetry Collector distribution: read the Jaeger
   CHANGELOG **and** the collector-contrib component notes for renamed or
   deprecated config keys (e.g. `spanmetrics` → `span_metrics`,
   `service.telemetry.resource` → `resource.attributes`), then validate every
   rendered config with the new binary:

   ```bash
   helm template jaeger-collector infrastructure/charts/jaeger -n jaeger \
     -f infrastructure/environments/kind/jaeger/collector-values.yaml \
     | yq 'select(.metadata.name=="jaeger-collector-user-config") | .data["user-config.yaml"]' > /tmp/c.yaml
   docker run --rm -v /tmp/c.yaml:/c.yaml jaegertracing/jaeger:<new> validate --config /c.yaml
   ```
4. **Index mappings.** The collector re-installs the `jaeger-span` /
   `jaeger-service` templates at startup; new mappings apply to the NEXT daily
   index. If a release changes the OpenSearch API calls Jaeger makes, the
   least-privilege roles `platform_jaeger_write/_read` (opensearch tier
   securityconfig) may need a new action — symptoms are `no permissions for
   [...]` in the collector/query logs. Re-run the role verification
   ([platforms/jaeger](../platforms/jaeger/README.md#11-verification)).
5. Verify after sync: `JaegerCollectorDown` silent, a test span appears in the
   UI (`https://jaeger.<host>`), `jaeger-span-<today>` exists with ISM policy
   `platform-jaeger-retention`, and the Monitor tab shows RED metrics.

## Special case — Agent Registry (no-auth server + gateway-enforced access)

1. Bump the `agentregistry` pin in `registry.yaml` and re-vendor
   (`scripts/staging/mirror-charts.sh agentregistry`). Review the chart diff
   for new RBAC, Services, ports or env defaults: the values disable RBAC and
   the ServiceAccount token, and the NetworkPolicies admit only ports 8080 and
   31313.
2. Bump `images/agentregistry/images.yaml` **and** `image.tag` in the three
   `<env>/agentregistry/agentregistry-values.yaml` together (the chart's
   appVersion is `v<chart version>`).
3. **Authentication.** Read the release notes for anything that turns on
   server-side authn/authz (upstream has an `AuthnProvider` hook) or adds
   **unauthenticated** endpoints outside `/v0` (oauth2-proxy sends every
   non-`/v0` path straight to the server; e.g. the MCP Registry compatibility
   API `/v0.1`, kept off with `AGENT_REGISTRY_MCP_REGISTRY_COMPAT_ENABLED`).
   Any new mutating path outside `/v0` must be routed through agentgateway
   before upgrading.
4. **MCP tool allow-list.** List the new server's tools/prompts (port-forward
   `svc/agentregistry 31313`, `tools/list` + `prompts/list`) and update
   `agentregistry-mcp-tools` in every env's `manifests/agentgateway.yaml` and
   the sample Agent's `tools` (`manifests/kagent.yaml`). Only read-only tools
   belong there.
5. **kagent deploy runtime.** Check whether the release can deploy into kagent
   1.0 (`api.kagent.dev/v1alpha3` / its gRPC control plane). Until it can, keep
   `rbac.enabled: false` (platforms/agentregistry/README.md §8).
6. Schema migrations run at server start (advisory-locked across replicas):
   back up `agentregistry-db` first on kind
   (`scripts/bootstrap/cnpg-backups.sh backup agentregistry-db`). Verify after
   sync with the matrix in platforms/agentregistry/README.md §9.

## Special case — Argo CD itself (the GitOps engine)

Argo CD is **not** a normal product: it is the engine that reconciles everything
else, and on kind it is **installed imperatively** by the bootstrap umbrella
chart (`infrastructure/bootstrap`, which vendors the `argo-cd` chart as a
subchart) — **not** by an ApplicationSet element. Self-management is **not wired
up by default** (see `platforms/argo-cd/README.md` and
`infrastructure/bootstrap/README.md` "Self-management & dev/prod (TODO)"). That
changes both *how you bump it* and *how branch-testing works*.

### The two values files (which is which)

Both files carry Argo CD chart overrides, but only one is live at a time
depending on which delivery path you use:

| File | Consumed by | When it's live |
| --- | --- | --- |
| [`environments/kind/bootstrap/values.yaml`](environments/kind/bootstrap/values.yaml) (the `argo-cd:` key) | the bootstrap umbrella chart via `helm upgrade --install argocd infrastructure/bootstrap` (run by `scripts/bootstrap/deploy-argo-cd.sh`) | **current / default path** — this is what the running Argo CD actually renders from |
| [`environments/kind/deprecated/argo-cd/server-values.yaml`](environments/kind/deprecated/argo-cd/server-values.yaml) | the **legacy** self-management Application [`deprecated/infrastructure/releases/app_of_apps/kind-argo-cd-server.yaml`](../deprecated/infrastructure/releases/app_of_apps/kind-argo-cd-server.yaml) (multi-source, `$values` ref) **and** `scripts/staging/validate-helm.sh` (helm lint/template of the `argo-cd` chart) | only when you run the **legacy app-of-apps** flow (`deprecated/scripts/argocd/argocd-app-of-apps-sync.sh`); otherwise it's just what CI lints |

So `server-values.yaml` is the **standalone chart-overrides file** (HA sizing,
namespace-scoped RBAC, image, `server.insecure`) for the *legacy* "Argo CD
manages Argo CD" Application and for validation. In the current bootstrap flow
the **same overrides live under the `argo-cd:` key** of `bootstrap/values.yaml`.
Keep the two in sync if you care about the legacy path or want `validate-helm.sh`
to reflect what deploys; otherwise `bootstrap/values.yaml` is the source of
truth. (The `config.cm.admin.enabled: false` in `server-values.yaml` is
deliberately **not** carried into `bootstrap/values.yaml` — the bootstrap overlay
keeps the local `admin` as an SSO break-glass.)

### The chart version is pinned in TWO places

Unlike a normal product (one `registry.yaml` entry), the Argo CD chart version
must match in **both**:

1. [`registry.yaml`](registry.yaml) `argo-cd.version` — what `mirror-charts.sh`
   vendors into `infrastructure/charts/argo-cd/`.
2. [`bootstrap/Chart.yaml`](bootstrap/Chart.yaml) `dependencies[argo-cd].version`
   — the subchart pin the umbrella resolves (recorded in `bootstrap/Chart.lock`).

If these drift, `helm dependency build` fails or vendors the wrong chart. After
changing (2), **regenerate `bootstrap/Chart.lock`** with `helm dependency update
infrastructure/bootstrap` and commit it — the deploy script's `helm dependency
build` will refuse to run against a stale lock.

### Upgrade procedure (chart + image)

1. **Chart track (A), but bump the version in both places** — edit
   `registry.yaml` **and** `bootstrap/Chart.yaml` to the new chart version, then
   `scripts/staging/mirror-charts.sh argo-cd` to re-vendor
   `infrastructure/charts/argo-cd/`. **Review the diff** (Argo CD ships its own
   CRDs — `crds.keep: true` protects them; follow upstream CRD-upgrade notes).
   Then **regenerate and commit the lock**:
   `helm dependency update infrastructure/bootstrap` (this rewrites
   `bootstrap/Chart.lock` to the new version — commit it alongside the vendored
   chart). Do **not** rely on the bootstrap script for this: it runs `helm
   dependency build`, which *enforces* the committed `Chart.lock` and **fails**
   with "the lock file (Chart.lock) is out of sync with the dependencies file
   (Chart.yaml)" if you bumped `Chart.yaml` without updating the lock.

   **1a. Re-check the `argo-cd:` value overrides against the new subchart
   schema.** The overrides under the `argo-cd:` key of
   [`bootstrap/values.yaml`](bootstrap/values.yaml) (`createClusterRoles`,
   `crds.install/keep`, `configs.params.*`, `configs.cm.*`, `dex.enabled`,
   `server.service.type`) are validated against the **subchart's** value schema.
   Helm does **not** error on an unknown/renamed key — it silently ignores it, so
   a major bump that moves a key turns your override into a **no-op** (e.g. losing
   `server.insecure` breaks the kgateway TLS-terminated path). Two checks:

   ```bash
   # A. Schema diff — what upstream changed in the chart's OWN value schema.
   #    mirror-charts.sh re-vendored charts/argo-cd; diff it BEFORE committing.
   #    Any key you override that shows up removed/renamed here must be fixed.
   git -C infrastructure diff -- charts/argo-cd/values.yaml README.md

   # B. Render-and-verify — confirm each override actually MATERIALISED in the
   #    merged release (catches silent no-ops the schema diff might miss):
   helm template argocd infrastructure/bootstrap \
     -f infrastructure/environments/kind/bootstrap/values.yaml \
     > /tmp/bootstrap-rendered.yaml
   # server.insecure + progressive syncs land in argocd-cmd-params-cm:
   grep -E 'server\.insecure|applicationsetcontroller\.enable\.progressive\.syncs' \
     /tmp/bootstrap-rendered.yaml
   # createClusterRoles:false → the ONLY ClusterRole is the bootstrap one:
   grep -c '^kind: ClusterRole$' /tmp/bootstrap-rendered.yaml   # expect 1
   ```

   If a key moved, update it under `argo-cd:` (and mirror the change into the
   legacy `argo-cd/server-values.yaml`, per the note in step 3) before shipping.

   **1b. Drop the stale subchart archive.** `bootstrap/charts/` (gitignored) holds
   a version-named `argo-cd-<ver>.tgz` that `helm dependency build` regenerates
   from `Chart.lock`. It self-heals on the next build, but a leftover
   `argo-cd-<old>.tgz` can linger locally and confuse a manual `helm template`; if
   you see the wrong version resolve, clear it: `rm -f
   infrastructure/bootstrap/charts/*.tgz` (the deploy script's `helm dependency
   build` re-vendors the pinned one).
2. **Re-render the bootstrap CRD snapshot** — the bootstrap chart sets
   `argo-cd.crds.install: false` and ships its **own** copies of the 3 Argo CRDs
   in [`bootstrap/crds/`](bootstrap/crds) so Helm installs them **before** the
   `AppProject` in the same release. That snapshot does **not** update itself when
   you re-vendor the chart in step 1, so re-render it from the newly vendored
   chart and commit the diff:

   ```bash
   for file in crd-application.yaml crd-applicationset.yaml crd-appproject.yaml; do
     helm template argocd infrastructure/charts/argo-cd \
       --include-crds \
       --set crds.annotations.argocd\\.argoproj\\.io/sync-options=ServerSideApply=true \
       --show-only "templates/crds/$file" |
       sed '/^# Source:/d' \
       > "infrastructure/bootstrap/crds/$file"
   done
   ```

   > **Helm's `crds/` dir is install-only.** `helm upgrade` (i.e. re-running
   > `deploy-argo-cd.sh` in step 6) installs `crds/` on FIRST install and **never
   > upgrades them**. So a CRD *schema* bump must be applied out-of-band — that's
   > why the re-rendered CRDs carry `ServerSideApply=true` +
   > `helm.sh/resource-policy: keep`. After committing, apply the new schema
   > directly: `kubectl apply --server-side -f infrastructure/bootstrap/crds/`.
   > Review the CRD diff first (follow upstream Argo CD CRD-upgrade notes).
3. **Image track (B)** — bump the tag (and `digest` via `mirror-images.sh
   argo-cd`) in [`images/argo-cd/images.yaml`](images/argo-cd/images.yaml), then
   bump `global.image.tag` in the **per-env overlay**
   `environments/<env>/bootstrap/values.yaml` (the live path — the base
   `bootstrap/values.yaml` deliberately leaves `image: {}` for the overlay to
   fill) **and** `argo-cd/server-values.yaml` (legacy/validation) so they don't
   diverge. The image tag is normally the chart `appVersion` (the Argo CD
   version).
4. **Validate (C)** — `scripts/staging/validate-helm.sh kind` lints/templates the
   `argo-cd` chart with `server-values.yaml`.
5. **Ship (D)** — push the branch; `mirror-images.yml` mirrors the new tag.
6. **Apply.** Because Argo CD is bootstrap-installed (not an ApplicationSet
   element, not self-managed by default), you upgrade it by **re-running the
   bootstrap script** — it's a `helm upgrade --install`, so it converges the live
   controller onto the new chart/image:

   ```bash
   scripts/bootstrap/deploy-argo-cd.sh kind
   ```

   > **Self-upgrade = brief self-disruption.** The controller rolls its own
   > Deployments (server / repo-server / applicationset / redis-ha); a short blip
   > during switchover is normal. Its **RBAC is bootstrap-only** — RBAC changes
   > require re-running the installer, not a git commit.

### Can I point Argo CD *itself* at a branch before merging to main?

**Short answer: the section E `ARGOCD_TARGET_REVISION` / per-element
`targetRevision` mechanism does NOT move Argo CD's own install** — that mechanism
only repoints the **self-managed applicationsets root** and the **generated child
Applications** (the products). Argo CD itself is rendered by **helm from your
local working tree** at bootstrap time, so its "branch" is simply **whatever you
have checked out locally**:

- **To test a new Argo CD chart/image on a branch:** commit it to the branch,
  `git checkout <branch>` **locally**, and re-run
  `scripts/bootstrap/deploy-argo-cd.sh kind`. Helm reads the local
  `infrastructure/bootstrap` + `charts/argo-cd` + `bootstrap/values.yaml` — there
  is no remote-branch tracking to set, and `ARGOCD_TARGET_REVISION` here only
  changes which branch the **applicationsets root** (and thus the *products*)
  reconcile from, not Argo CD.
- **The remote-branch, GitOps-tracked style is only available via the legacy
  self-management path.** [`deprecated/infrastructure/releases/app_of_apps/kind-argo-cd-server.yaml`](../deprecated/infrastructure/releases/app_of_apps/kind-argo-cd-server.yaml)
  is a multi-source Application whose two sources have a `targetRevision` (both
  currently `main`) — pointing those at `<branch>` (then syncing via
  `deprecated/scripts/argocd/argocd-app-of-apps-sync.sh kind`) makes Argo CD reconcile **its own** chart
  + `server-values.yaml` from the remote branch, exactly like any other app in
  section E. This only applies if you have opted into that legacy self-managed
  Application; the default bootstrap flow does not use it.

| You want… | Do this |
| --- | --- |
| Branch-test a normal product (charts/values/images) | Section E (element `targetRevision` or `ARGOCD_TARGET_REVISION`) |
| Branch-test **Argo CD itself**, default (bootstrap) path | `git checkout <branch>` locally → re-run `deploy-argo-cd.sh kind` (helm renders local files) |
| Branch-test **Argo CD itself**, GitOps-tracked | Legacy only: set `targetRevision: <branch>` on both sources of `kind-argo-cd-server.yaml`, sync via `argocd-app-of-apps-sync.sh` |

### Promote

Same as section F: verify on kind, then **open a PR → merge to `main`**. For the
default path there is nothing to "reset to main" (the install tracks your local
checkout, so `git checkout main` restores it); for the legacy path, restore the
two `targetRevision:` fields to `main` before merging.

## dev/prod (EKS): ECR image mirror + Terraform lifecycle

`dev`/`prod` run on EKS and follow the **same chart/image tracks (A–F)** above —
with two deltas.

### 1. Images are mirrored to ECR, not GHCR

The chart track (A) is identical (charts are environment-agnostic, vendored
once). The image track (B) differs only in **where the tag lands and which
values file references it**:

- kind values reference the **GHCR** mirror (`ghcr.io/archistrate/images/<img>`);
  dev/prod values reference the **ECR** mirror
  (`<acct>.dkr.ecr.<region>.amazonaws.com/<prefix>/<img>`).
- So a version bump updates `images/<component>/images.yaml` **and** the ECR ref
  in `environments/dev/<product>/<values-file>` (and `prod`) together — exactly
  like kind, just a different registry string.
- The ECR repositories are provisioned by Terraform
  ([`terraform/modules/ecr`](terraform/modules/ecr)); the GHCR→ECR mirroring step
  is wired per environment (CI job / `mirror-images.sh` target). **Validation is
  the same:** `scripts/staging/validate-helm.sh dev prod` (helm lint+template
  with the new chart + ECR values). CI (`helm-validate.yml`) already runs
  `kind dev prod`.

> Everything else — sync waves, ApplicationSet elements, the `aws-secrets-manager`
> ClusterSecretStore, Pod Identity — is unaffected by a routine chart/image bump.

### 2. Cluster/infra upgrades are a SEPARATE Terraform lifecycle

Chart/image bumps are GitOps (this doc). **Cluster-level** changes — EKS
Kubernetes version, managed node group AMIs/instance types, VPC, ECR repos, the
EKS add-ons (EBS CSI, AWS Load Balancer Controller, CoreDNS/kube-proxy/VPC-CNI),
and Pod Identity roles — are **Terraform**, not Helm, and ship through a
different pipeline:

1. Edit the input in [`terraform/environments/dev`](terraform/environments/dev)
   (e.g. `cluster_version`, node group desired/min/max, add-on versions) — the
   env root is the only place with env-specific values; modules stay generic.
2. `terraform fmt` + `terraform validate` (offline, no creds). CI
   (`terraform-validate.yml`) re-checks on PR.
3. Open a PR → `terraform-plan.yml` posts the plan (assumes an AWS role via GitHub
   OIDC; **inert until** the `AWS_TERRAFORM_ROLE_ARN` repo variable is set).
4. Merge → `terraform-apply.yml` applies (same OIDC gate). EKS control-plane and
   node group upgrades are rolling; follow the AWS upgrade order (control plane →
   node groups → add-ons) and the module READMEs.

See [`terraform/README.md`](terraform/README.md) for the layout, remote-state
bootstrap (`global/remote-state`, S3 + DynamoDB), and the local-state default
used while no AWS account is wired.

> **Don't conflate the two.** A Keycloak/Kafka/kagent **version bump** never
> touches Terraform; an **EKS/node/add-on** change never touches a chart or
> values file. The `argo-cd` self-upgrade (above) is its own third path
> (bootstrap `helm upgrade`).
