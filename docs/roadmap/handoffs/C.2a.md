# Step C.2a handoff: shared ClickHouse cluster (build + verify, 2026-12-22)

## What changed (branch `se3/C.2a-clickhouse-cluster`)
* **Tier** `kind|dev|prod-clickhouse`: certificates, secrets, networking (0), Keeper ×3 (1), servers ×2 (2), access (3).
* **Access as code** (`products/clickhouse/access-job/`, SQL per environment), `deploy-clickhouse.sh`, `clickhouse/check.sh`.
* **Fixed in the verify, after `7e798be`** (C.2b and C.3 are stacked on this branch: merge it again):
  * `855f063` `keeper-values.yaml`, all environments: Keeper's log cache and read-ahead capped at 16 MiB each. The default
    is 1 GiB. On kind also 256 / 384 MiB instead of 192 / 256. `check.sh`: 8 new checks (OOM kills, refused requests).
  * the last commit: docs only (README §4 and §7, ADR 0009 "As built", this file, §8).

## Why (found under load, not by the acceptance checks)
Minutes of small inserts, or days of idling, brought all three Keepers to 90 % of their memory. They refused writes, both
replicas turned read-only and the Keepers were OOM-killed in a loop, with every app and custom resource still Healthy.
The fix, pushed to the branch, recovered that cluster without manual steps. The same load then failed no insert.

## How it was verified (Mac, arm64, the real Argo CD)
* First sync: all waves in about 70 s, no manual step. `check.sh --failover`: **73 of 73**, no insert lost.
* SIGKILL instead of a pod delete: leader, one insert waited 6.3 s; server, one retry. 300 of 300 rows on both replicas.
* Memory that can't be reclaimed: Keeper 170–240 MiB, at most 287 under load; servers 180–340. The VM uses 1.7 GiB more.
* 151 apps, 150 Synced/Healthy. The paused root is OutOfSync (only `ApplicationSet/kind-clickhouse`) until the merge.

## Open issues
* **C.2b needs alerts** for `KeeperIsExceedingMemorySoftLimitHit`, read-only tables and a missing replica: Argo CD shows none.
* A deleted server takes about 30 s to stop: it waits for the other replica's idle connection. Clients are gone after 3 s.
* RollingSync started the access Job twice in the same second. Harmless: it is idempotent. EKS hasn't been tested.

## Next action
Owner: review and merge the PR. Then turn the root's sync back on, which moves the tier to `main`, and expect 151/151:
`kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`
Only then delete the branch. Merge it (or `main`) into `se3/C.3-clickhouse-kafka` as well. Next: C.2b or C.3.
