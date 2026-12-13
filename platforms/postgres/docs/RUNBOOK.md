# RUNBOOK — PostgreSQL (CloudNativePG)

Operational procedures for mirroring, validating, deploying, rolling back, and
promoting the PostgreSQL platform across environments (`kind` → `dev` → `prod`).

> **Model.** The shared `postgres` product ships the **operator only**
> (cluster-wide, in `cnpg-system`). Databases are owned by the application that
> needs them: each app deploys its own `Cluster` into its own namespace, reusing
> the cluster chart. Cluster-scoped procedures below apply to those app-owned
> clusters (substitute the app's namespace/release for the examples).

The platform is delivered as **two vendored Helm charts**:
- the **operator** chart — [`infrastructure/charts/cloudnative-pg-operator`](../../../infrastructure/charts/cloudnative-pg-operator) (shared `postgres` product)
- the **cluster** chart — [`infrastructure/charts/cloudnative-pg-cluster`](../../../infrastructure/charts/cloudnative-pg-cluster) (reused per app)
- operator prereq — [`infrastructure/environments/<env>/postgres/manifests/prereq`](../../../infrastructure/environments/kind/postgres/manifests/prereq)

Both charts are **vendored** (unpacked into git). Config differs only by
environment values under
[`infrastructure/environments`](../../../infrastructure/environments); ArgoCD
Applications live in [`infrastructure/releases`](../../../infrastructure/releases).

---

## Conceptsa

| Item | Meaning |
| --- | --- |
| Vendored chart | Upstream chart source committed under `infrastructure/charts/`. Refreshed by `mirror-charts.sh`. |
| Mirrored image | Container image copied to your GHCR namespace; tag+digest tracked in `infrastructure/images/**/images.yaml`. |
| Environment | A directory (`kind`/`dev`/`prod`) holding per-env values + release manifests. Not a git branch. |
| Promotion | Deploy the same vendored chart + mirrored image to the next environment. A values/release change, never a rebuild. |

---

## 1. Refresh charts / images (publish artifacts)

**When:** bumping the operator chart, cluster chart, operator image, or
PostgreSQL image.

**Charts** — edit the pin in
[`infrastructure/registry.yaml`](../../../infrastructure/registry.yaml), then:
```bash
scripts/staging/mirror-charts.sh                 # re-vendors changed charts
```
**Images** — edit the `tag` in the relevant
`infrastructure/images/<component>/images.yaml`, then:
```bash
scripts/staging/mirror-images.sh                 # copies to GHCR + records digest
```

Commit the results on a branch; the `mirror-charts` / `mirror-images` workflows
also do this automatically and open a PR when the vendored copy or digests
change.

**Verification** — `git status` shows the updated chart files and/or
`images.yaml` digests.

---

## 2. Pre-deploy validation (the gate)

**When:** before every deploy/upgrade in any environment.

```bash
scripts/staging/validate-helm.sh kind dev prod
```
Runs `helm lint` + `helm template` for **both** charts against every
environment's values, and checks that all `*-values.yaml` are valid YAML.

Preview the live delta against a running environment (example: keycloak's
app-owned database, which reuses the cluster chart):
```bash
helm template keycloak-db infrastructure/charts/cloudnative-pg-cluster \
  -f infrastructure/environments/kind/keycloak/db-cluster-values.yaml \
  | kubectl diff -f - || true
```

**Gate:** review the output. **Stop** if anything is unexpected; fix the
values overlay, not the vendored chart.

---

## 3. Deploy / upgrade

### 3a. Local (kind) — imperative

```bash
scripts/manual/deploy-postgres.sh kind
```
This installs the operator chart, applies the namespace + ESO + kind storage,
installs the cluster chart, waits for readiness, then applies networking.

### 3b. GitOps (any env) — ArgoCD

```bash
deprecated/scripts/argocd/argocd-app-of-apps-sync.sh <env>       # applies infrastructure/releases/<env>-*.yaml
```
ArgoCD reconciles the operator (sync-wave 0) then the cluster (sync-wave 1).

> **Feature-branch testing on kind:** ArgoCD reads the **remote** repo at each
> app's `targetRevision` (baked to `main`), not your local working tree. To
> point kind at a **pushed** branch, override it:
> ```bash
> git push origin <branch>
> ARGOCD_TARGET_REVISION=<branch> deprecated/scripts/argocd/argocd-app-of-apps-sync.sh kind
> ```
> This applies the leaf component Applications with `targetRevision=<branch>`,
> bypassing the app-of-apps root (whose self-heal would otherwise revert it).
> Reset to `main` by re-running `deprecated/scripts/argocd/argocd-app-of-apps-sync.sh kind` without the
> variable. For pure-local iteration without pushing, use the imperative path
> (3a), which renders your working tree directly.

> **Prerequisite for the cluster app:** the `postgres` namespace, ESO
> `ExternalSecret`s, and (kind) `StorageClass`/PVs must exist first. On kind,
> `deploy-postgres.sh` applies them; for dev/prod apply
> `infrastructure/environments/<env>/postgres/manifests/{namespace,external-secrets}.yaml` (and a
> cloud `StorageClass` in the cluster values) before the cluster app syncs.

**Verification**
```bash
kubectl -n cnpg-system rollout status deploy/cloudnative-pg
kubectl -n postgres get cluster
kubectl -n postgres wait --for=condition=Ready cluster/postgres --timeout=300s
kubectl -n postgres get pods
```

---

## 4. Rollback

**Operator or cluster (fast — Helm revision, local installs)**
```bash
helm history cloudnative-pg -n cnpg-system
helm rollback cloudnative-pg <previous-revision> -n cnpg-system

helm history postgres -n postgres
helm rollback postgres <previous-revision> -n postgres
```

**GitOps** — revert the values/release commit; ArgoCD reconciles back. Or:
```bash
argocd app rollback <env>-postgres-cluster <history-id>
```

**Config (pinned version)** — revert the chart pin in `registry.yaml` or the
image `tag` in `images.yaml`, re-run the mirror script, redeploy.

> **Data safety:** the kind StorageClass uses `Retain`, and databases use
> `databaseReclaimPolicy: retain`. Deleting the `Cluster`/`Database` does not
> delete the underlying PVs/data.

**Verification** — repeat the health checks in step 3.

---

## 5. Promotion (kind → dev → prod)

**When:** an environment is validated and the next stage should run the **same**
vendored chart + mirrored image.

1. `kind`: complete steps 2–3 and confirm healthy.
2. Open a PR to `main` recording the validated chart/image pins.
3. `dev`: `deprecated/scripts/argocd/argocd-app-of-apps-sync.sh dev`, then validate.
4. `prod`: `deprecated/scripts/argocd/argocd-app-of-apps-sync.sh prod`, then validate.

**Rule:** the chart pins (`registry.yaml`) and image tags (`images.yaml`) are
shared and are **not** bumped between environments during a promotion — only
the target environment's values/release are applied.

---

## 6. Add a database or role (app-owned cluster)

Databases live in the namespace of the application that owns them. Using
keycloak as the worked example:

1. Backing secret + `ExternalSecret` →
   [`infrastructure/environments/kind/keycloak/manifests/db-secrets.yaml`](../../../infrastructure/environments/kind/keycloak/manifests/db-secrets.yaml).
2. `cluster.roles` + `databases:` entry → the app's
   `infrastructure/environments/<env>/<app>/db-cluster-values.yaml`.
3. Schema/grants → application migrations (see [`MIGRATIONS.md`](MIGRATIONS.md)).

---

## Troubleshooting

```bash
kubectl -n cnpg-system get pods
kubectl -n cnpg-system logs deploy/cloudnative-pg            # operator
kubectl -n <app-namespace> get externalsecret,secret,cluster,database
kubectl -n <app-namespace> describe cluster <cluster-name>
```

| Symptom | Likely cause | Action |
| --- | --- | --- |
| `helm template` fails for cluster chart | Bad values overlay | Fix the app's `db-cluster-values.yaml`; re-run `validate-helm.sh` |
| Pods `ImagePullBackOff` | Missing/incorrect pull secret | Set `GHCR_USER`+`GHCR_TOKEN`, redeploy |
| Cluster stuck not `Ready` | ESO secrets not synced | `kubectl -n <app-namespace> get externalsecret,secret` |
| ArgoCD app OutOfSync on CRDs | Operator app not healthy yet | Ensure `<env>-postgres-operator` (wave 0) is Synced/Healthy first |
| `mirror-images.sh` errors | No `crane`/`skopeo` or not logged in to GHCR | Install crane; `crane auth login ghcr.io` |
