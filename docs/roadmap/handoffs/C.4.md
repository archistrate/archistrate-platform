# Step C.4 handoff: lake access and SQL clients (build and verify, 2026-12-23)

## What changed (branch `se3/C.4-clickhouse-lake-clients`; kind, dev, prod)
* **Tier, wave 5:** `lake` (collection `lake_<hash>`, Job `clickhouse-access-lake`: database `lakehouse`), `routes` (HTTPS and native on 443).
* **Servers:** `remote_url_allow_hosts`, masking of `lake_*`, `allow_database_iceberg`. **SQL:** user `steve`; lake grants per namespace.
* **Other tiers:** Polaris principal, slash and NetworkPolicy; RustFS user `clickhouse-lake` (only `delta/`); Gateway listener; Terraform role.
* **Rebased onto K.5c** (`bc58a27`): now `fbcc437`, was `67e8bb2`. Both sides kept (K.7a's users and grants, C.2b's alert).
* **Fixed in the verify** (`07cb6e6`):
  * DBeaver listed no table in `lakehouse`. Personal users now have `show_data_lake_catalogs_in_system_tables` on.
  * `check.sh` read the replication queue once, right after its own inserts. It now waits up to 30 seconds.

## How it was verified (Mac, arm64, Argo CD)
* `check.sh` with all seven options **150 of 150**, no insert lost. The first run was 149 of 150 (the queue check, now fixed).
* **Spark:** `spark-platform-smoke` passed with the slash. Its run has 1,000 rows and the table 2,000, in Spark and on both replicas.
  A second run of `polaris-config` reports the catalog as unchanged.
* **Refused:** an Iceberg namespace without a grant (a temporary one, removed), writes also as admin, and at RustFS itself the
  lake key on `warehouse/`, on two other buckets and for every write.
* **From the workstation:** `clickhouse-client` 26.8.73, and the owner with DBeaver 26.1.3 (Windows). Wrong password and plaintext refused.
* Outside ClickHouse no server restarted. 159 apps, 158 Synced/Healthy. The paused root is OutOfSync until the merge.

## Open issues
* EKS isn't tested. The lake role's ARN isn't secret: give it an external ID (Phase D, AUTH.md §7). `deltaLake()` doesn't work on kind (README §13).
* On an update, `clickhouse-access-lake` can fail until the servers have restarted. It retries (twice here) and leaves the failed pods.
* **Don't point all of `kind-polaris` at a branch:** `kind-polaris-db` would lose its backup generation. Only `config` and `networking` track it.

## Next action
**Owner:** merge the PR, then turn the root's sync back on and expect 159/159. Only then delete the branch:
`kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`
