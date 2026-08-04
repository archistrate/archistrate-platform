# RUNBOOK — PostgreSQL (CloudNativePG)

Operational procedures for installing, upgrading, rolling back, and promoting
the PostgreSQL stack across environments (`kind` → `dev` → `prod`).

The stack has two parts:
- the **CloudNativePG operator** (a Helm chart, mirrored to GHCR, immutable), and
- the **Postgres resources** (raw CRs: `Cluster`, storage, databases, ESO wiring)
  applied by [`deploy-postgres.sh`](deploy-postgres.sh).

Promotion never rebuilds — it re-points each environment at the same
already-published operator chart/image. Only per-environment values overlays
differ.

- Shared version/registry: [`variables.yaml`](variables.yaml)
- Per-env operator overrides: `<env>/values/values.yaml`
- Scripts: [`deploy-postgres.sh`](deploy-postgres.sh),
  [`validate-helm.sh`](validate-helm.sh), [`helm-diff.sh`](helm-diff.sh)

---

## Roles / concepts

| Item | Meaning |
| --- | --- |
| Artifact pipeline | CI mirrors upstream chart/images → GHCR. Keyed on a **version**. |
| Config/release | Which version + values each environment runs. Keyed on a **git commit**. |
| Promotion | Same GHCR artifact, next environment. A config change, not a rebuild. |

---

## 1. Publish an artifact (breaks the chicken-and-egg)

**When:** you bumped the CNPG chart, operator image, or Postgres image in
[`variables.yaml`](variables.yaml) and need it in GHCR before deploying.

**Preconditions**
- You changed `helmCharts.cloudnativePg.version`, `images.cnpgOperator.tag`,
  and/or `images.postgres.tag`.

**Procedure**
1. Commit the version bump on a candidate branch:
   ```bash
   git checkout -b mirror/cnpg-<version>
   git commit -am "cnpg: bump chart to <version>"
   git push -u origin mirror/cnpg-<version>
   ```
2. The `mirror-postgres` workflow runs automatically for `mirror/**` / `release/**`
   branches (or trigger it manually: **Actions → mirror-postgres → Run workflow**).
3. Confirm the artifact exists:
   ```bash
   helm show chart oci://ghcr.io/<namespace>/charts/cloudnative-pg --version <version>
   ```

**Verification** — `helm show chart` prints the chart metadata.

---

## 2. Pre-upgrade compare (the gate)

**When:** before every deploy/upgrade in any environment.

**Preconditions**
- Logged in to GHCR: `helm registry login ghcr.io`.

**Procedure**
1. Snapshot current vs. new operator chart values:
   ```bash
   ./validate-helm.sh <env>
   ```
   Writes `<env>/values/current-release-values.yaml` and
   `<env>/values/new-chart-values.yaml`.
2. Render the operator manifest delta the upgrade would apply:
   ```bash
   ./helm-diff.sh <env>
   ```
   Uses the `helm-diff` plugin if installed; otherwise falls back to a
   manifest-level diff (or prints the would-be manifest on first install).
3. For the raw Postgres CRs, preview with:
   ```bash
   kubectl diff -f postgres-cluster.yaml || true
   kubectl diff -f postgres-databases.yaml || true
   ```

**Gate:** review the diffs. **Stop** if anything is unexpected. Merge needed
changes into `<env>/values/values.yaml` (overrides only).

> Optional richer diffs:
> `helm plugin install https://github.com/databus23/helm-diff`

---

## 3. Deploy / upgrade

**When:** the pre-upgrade diff is reviewed and accepted.

**Preconditions**
- Target cluster reachable: `kubectl cluster-info`.
- External Secrets Operator installed (shared infra):
  `../external-secrets/deploy-external-secrets.sh`.
- Artifact published (step 1).

**Procedure**
```bash
./deploy-postgres.sh <env>
```

**Verification**
```bash
kubectl -n cnpg-system rollout status deploy/cloudnative-pg
kubectl -n postgres get cluster
kubectl -n postgres wait --for=condition=Ready cluster/postgres --timeout=300s
kubectl -n postgres get pods
```
The operator should be `Available`; the `Cluster` should reach `Ready`.

---

## 4. Rollback

**When:** a deploy/upgrade regressed the environment.

**Operator (fast — Helm revision)**
```bash
helm history cloudnative-pg -n cnpg-system
helm rollback cloudnative-pg <previous-revision> -n cnpg-system
```

**Operator (config — pinned version)**
1. Revert `variables.yaml` to the last known-good version (re-publish if needed).
2. Redeploy: `./deploy-postgres.sh <env>`.

**Postgres Cluster CR** — CNPG reconciles the `Cluster`. To revert a Cluster
change, restore the previous `postgres-cluster.yaml` and re-apply via
`./deploy-postgres.sh <env>`.

> Data safety: the dedicated StorageClass uses `Retain`. Deleting the `Cluster`
> does NOT delete the underlying PVs. Restore-from-backup is a first-class CNPG
> operation (not yet wired here).

**Verification** — repeat the health checks in step 3.

---

## 5. Promotion (kind → dev → prod)

**When:** an environment is validated and the next stage should run the **same**
artifact.

**Procedure**
1. `kind`: complete steps 2–3 and confirm healthy.
2. Open a PR to `main` recording the validated version (merges the `mirror/**`
   candidate branch from step 1).
3. `dev`: gate + deploy:
   ```bash
   ./helm-diff.sh dev && ./deploy-postgres.sh dev
   ```
4. Validate `dev`, then repeat for `prod`:
   ```bash
   ./helm-diff.sh prod && ./deploy-postgres.sh prod
   ```

**Rule:** the version in [`variables.yaml`](variables.yaml) is shared and is not
bumped between environments during a promotion — only the target environment
changes.

> `dev`/`prod` are **environments (directories)**, not git branches. The only
> branch involved is the short-lived `mirror/**` candidate branch used to publish
> the artifact before merging to `main`.

---

## Troubleshooting

```bash
kubectl -n cnpg-system get pods
kubectl -n cnpg-system logs deploy/cloudnative-pg            # operator
kubectl -n postgres get externalsecret,secret,cluster
kubectl -n postgres describe cluster postgres
```

| Symptom | Likely cause | Action |
| --- | --- | --- |
| `unable to access oci://.../charts/cloudnative-pg` | Not logged in / artifact not mirrored | `helm registry login ghcr.io`; run step 1 |
| Pods `ImagePullBackOff` | Missing/incorrect pull secret | Set `GHCR_USER`+`GHCR_TOKEN`, redeploy |
| Cluster stuck not `Ready` | ESO secrets not synced | Check `kubectl -n postgres get externalsecret,secret` |
| `helm-diff` not used | Plugin absent | Install plugin (optional); fallback still works |
| Empty `current-release-values.yaml` | First-time install | Expected; populated after first deploy |
