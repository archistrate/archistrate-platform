# RUNBOOK — External Secrets Operator (ESO)

Operational procedures for installing, upgrading, rolling back, and promoting
the External Secrets Operator across environments (`kind` → `dev` → `prod`).

The artifact (Helm chart + image) is mirrored to GHCR and is **immutable** once
published. Promotion never rebuilds — it re-points each environment at the same
already-published version. Only per-environment values overlays differ.

- Shared version/registry: [`variables.yaml`](variables.yaml)
- Per-env overrides: `<env>/values/values.yaml`
- Scripts: [`deploy-external-secrets.sh`](deploy-external-secrets.sh),
  [`validate-helm.sh`](validate-helm.sh), [`helm-diff.sh`](helm-diff.sh)

---

## Roles / concepts

| Item | Meaning |
| --- | --- |
| Artifact pipeline | CI mirrors upstream chart/image → GHCR. Keyed on a **version**. |
| Config/release | Which version + values each environment runs. Keyed on a **git commit**. |
| Promotion | Same GHCR artifact, next environment. A config change, not a rebuild. |

---

## 1. Publish an artifact (breaks the chicken-and-egg)

**When:** you bumped the chart/image version in [`variables.yaml`](variables.yaml)
and need it in GHCR before you can deploy.

**Preconditions**
- You changed `helmCharts.externalSecrets.version` and/or `images.externalSecrets.tag`.

**Procedure**
1. Commit the version bump on a candidate branch:
   ```bash
   git checkout -b mirror/eso-<version>
   git commit -am "eso: bump chart to <version>"
   git push -u origin mirror/eso-<version>
   ```
2. The `mirror-external-secrets` workflow runs automatically for `mirror/**`
   branches (or trigger it manually: **Actions → mirror-external-secrets →
   Run workflow**, selecting your branch).
3. Confirm the artifact exists:
   ```bash
   helm show chart oci://ghcr.io/<namespace>/charts/external-secrets --version <version>
   ```

**Verification** — the `helm show chart` command prints the chart metadata.

---

## 2. Pre-upgrade compare (the gate)

**When:** before every deploy/upgrade in any environment.

**Preconditions**
- Logged in to GHCR: `helm registry login ghcr.io`.

**Procedure**
1. Snapshot current vs. new chart values:
   ```bash
   ./validate-helm.sh <env>
   ```
   Writes `<env>/values/current-release-values.yaml` and
   `<env>/values/new-chart-values.yaml`.
2. Render the manifest delta that the upgrade would apply:
   ```bash
   ./helm-diff.sh <env>
   ```
   Uses the `helm-diff` plugin if installed; otherwise falls back to a
   manifest-level diff (or prints the would-be manifest on first install).

**Gate:** review the diff. **Stop** if anything is unexpected. Merge any needed
changes into `<env>/values/values.yaml` (overrides only).

> Optional richer diffs:
> `helm plugin install https://github.com/databus23/helm-diff`

---

## 3. Deploy / upgrade

**When:** the pre-upgrade diff is reviewed and accepted.

**Preconditions**
- Target cluster reachable: `kubectl cluster-info`.
- Artifact published (step 1).

**Procedure**
```bash
./deploy-external-secrets.sh <env>
```

**Verification**
```bash
kubectl -n external-secrets get pods
kubectl -n external-secrets rollout status deploy/external-secrets
kubectl -n external-secrets rollout status deploy/external-secrets-webhook
kubectl get crd | grep external-secrets.io
```
All deployments should be `Available`; CRDs should be present.

---

## 4. Rollback

**When:** a deploy/upgrade regressed the environment.

**Procedure (fast — Helm revision)**
```bash
helm history external-secrets -n external-secrets
helm rollback external-secrets <previous-revision> -n external-secrets
```

**Procedure (config — pinned version)**
1. Revert `variables.yaml` to the last known-good version (and re-publish if the
   old artifact is not already in GHCR).
2. Redeploy:
   ```bash
   ./deploy-external-secrets.sh <env>
   ```

**Verification** — repeat the health checks in step 3.

---

## 5. Promotion (kind → dev → prod)

**When:** an environment has been validated and you want the next stage to run
the **same** artifact.

**Procedure**
1. `kind`: complete steps 2–3 and confirm healthy.
2. Open a PR to `main` recording the validated version (merges the candidate
   branch from step 1).
3. `dev`: run the gate + deploy:
   ```bash
   ./helm-diff.sh dev && ./deploy-external-secrets.sh dev
   ```
4. Validate `dev`, then repeat for `prod`:
   ```bash
   ./helm-diff.sh prod && ./deploy-external-secrets.sh prod
   ```

**Rule:** the version in [`variables.yaml`](variables.yaml) is shared and is not
bumped between environments during a promotion — only the target environment
changes.

---

## Troubleshooting

```bash
kubectl -n external-secrets get pods
kubectl -n external-secrets logs deploy/external-secrets            # controller
kubectl -n external-secrets logs deploy/external-secrets-webhook    # webhook
kubectl get crd | grep external-secrets.io                         # CRDs present?
```

| Symptom | Likely cause | Action |
| --- | --- | --- |
| `unable to access oci://.../charts/external-secrets` | Not logged in / artifact not mirrored | `helm registry login ghcr.io`; run step 1 |
| Pods `ImagePullBackOff` | Missing/incorrect pull secret | Set `GHCR_USER`+`GHCR_TOKEN`, redeploy |
| `helm-diff` not used | Plugin absent | Install plugin (optional); fallback still works |
| Empty `current-release-values.yaml` | First-time install | Expected; populated after first deploy |
