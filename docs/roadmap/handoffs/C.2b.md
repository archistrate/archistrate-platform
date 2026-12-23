# Step C.2b handoff: backups, Grafana SSO, monitoring (build 2026-12-22, verify 2026-12-23)

## What changed (branch `se3/C.2b-clickhouse-backups`; kind, dev, prod)
* **Tier, wave 4:** `backups` (CronJob), `monitors` (scrapes, 9 alerts), `monitoring` (dashboard), `grafana` (Job, into `monitoring`).
* **`scripts/clickhouse/restore.sh`** (list, backup, drill, restore, delete); `check.sh --backup --grafana`.
* **Other tiers:** RustFS user `clickhouse-backup`; Grafana plugin image and `org_mapping`; Keycloak roles; Terraform bucket, 2 roles.
* **Rebased onto K.7a** (`f9adc07`): now `9d77b2f`, was `32fe4a1`. Both sides kept; K.7a's users get the new profile lock.
* **Fixed in the verify** (C.4 is stacked on this branch):
  * `989aa5f` `monitors.yaml`, README §12: `ClickHouseBackupMissing` never fired if no backup had ever succeeded. It now
    counts from the CronJob's creation. Tested with `promtool`: the old rule fails that case. The later commits are docs.

## How it was verified (Mac, arm64, Argo CD)
* The tier synced and both servers restarted, one at a time, within a minute. Grafana's rollout: 100 of 100 probes answered.
* `check.sh --failover --kafka --grant --backup --grafana` **122 of 122**, no insert lost.
* **Restore:** 3.2M rows, full plus differential. Database dropped, restored in place: equal hashes on both replicas. The
  restored database then passed `check.sh --kafka` (87 of 87). `ex11_markets` is in the backups; its drill passed (no tables).
* **K.7a intact:** same database, users, grants, passwords and collection before and after.
* **SSO** by script and by the owner in a browser: a `clickhouse-users` member, a Grafana viewer, `platform-admin`; both dashboards.
* 157 apps, 156 Synced/Healthy. The paused root is OutOfSync until the merge.

## Open issues
* **`deploy-rustfs.sh` restarts RustFS when run away from the Mac:** without the gateway CA it writes another trust bundle.
  Copy the Mac's `~/.local/state/archistrate/tls/ca.crt` and pass it as `GATEWAY_CA=<file>`. C.4 needs this too.
* Not run: the CronJob on its own schedule (started by hand), an alert firing on the Mac, EKS.
* The test's backups of `platform_smoke` (about 660 MB) expire with their week.

## Next action
1. **Owner:** merge the PR, then turn the root's sync back on and expect 157/157. Only then delete the branch:
   `kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`
2. **C.4:** after the merge, `git rebase --onto origin/main 32fe4a1 se3/C.4-clickhouse-lake-clients`; before it, onto this branch.
