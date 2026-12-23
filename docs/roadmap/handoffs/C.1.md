# Step C.1 handoff: ClickHouse operator tier (build + verify, 2026-12-22)

## What changed (branch `se3/C.1-clickhouse-operator`)
* **Charts** `clickhouse-operator` and `clickhouse-cluster` 0.0.9, vendored. Patch `0001` renders the manager Role into
  each watched namespace; upstream `main` still can't do that.
* **Images:** operator `v0.0.9`, server and Keeper `26.8.73.10`; ECR repositories in both Terraform roots.
* **Tier** `kind|dev|prod-clickhouse` (wave 4): prereq (namespaces, Argo CD RBAC, StorageClass) → operator.
* **Bootstrap:** include list, destinations, health checks for both CRs. **CI:** `validate-helm.sh` checks the CRs.
* **Docs:** `platforms/clickhouse/README.md` (alpha + Altinity first), UPGRADING, AUTH, FOLDERS, playbook, notices.
* The verify session needed no fixes: it changed only this file and the §8 row.

## How it was verified
* **Build (local):** `validate-helm.sh kind dev prod`, a 1+1 cluster on a throwaway amd64 kind cluster, health checks.
* **Mac (arm64), commit `8fcbb6d`:** the GHCR digests match `images.yaml`. Bootstrap release 7: 37 s, only the intended
  diff, 143/143 Synced/Healthy after it. The tier was Healthy ~30 s after the apply, with no drift after a hard refresh.
* Secrets: the operator has access in `clickhouse` and in none of the other 37 namespaces. No `forbidden` in the log.
* Metrics 401 / 403 / 200 (no token / operator / Prometheus). Webhooks warn and reject (server-side dry-run).
* **145/145 Synced/Healthy**; no pod restarted outside Argo CD's own rollout.

## Open issues
* Server and Keeper haven't run on arm64 yet, nor the CR health checks in the live Argo CD: both come with C.2a.
* The lease-loss exits from the build (overloaded host) didn't recur: 0 restarts in 11 minutes. Watch it in C.2a.
* Never set `crd.enabled: false`: Argo CD would prune the CRDs, and the clusters with them.
* **Until the merge**, the live `kind-clickhouse` tracks this branch, so don't delete the branch. Don't run the
  bootstrap `helm upgrade` from a tree without C.1 (`main`, K.6b): it would drop the tier's destinations and health checks.

## Next action
Owner: open, review and merge the PR. The root app then adopts `kind-clickhouse` and moves it to `main`; check 145/145
before deleting the branch. K.6b's verify can start now (145 apps, not 143); its §8 row will conflict with this one's.
Then C.2a (build).
