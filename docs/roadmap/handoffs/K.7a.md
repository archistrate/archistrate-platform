# Step K.7a handoff: Kafka engine and `ch-sink` (build 2026-12-22, verify 2026-12-23)

## What changed (branches `se3/K.7a-clickhouse-sink` in both repos)
* **Platform (kind only):** `30-ex11-markets.sql` (database `ex11_markets`; owner, INSERT-only and read-only users), their
  Secrets, the network grant, the trades collection and ACL, three new vault keys. README §5 and §9.
* **Workloads:** `ch-sink` on lake-sink's consumer (now `ex11_common::sink`), nine tables and views, the console's
  ClickHouse page and ch-sink panel, `EX11_CLICKHOUSE=auto|0|1`, `verify.sh` and `teardown.sh` sections. DESIGN §7.6 "As built".
* **Changed from the plan:** teardown empties the database but doesn't drop it or its users (ADR 0010 decision 4).
* **Fixed in the verify: nothing.** Its commits are docs only: this file, §8, a merge of `main`, and results in DESIGN §7.6.

## How it was verified (Mac, arm64, Argo CD)
* The five apps were Synced/Healthy on the branch in 20 s. The old vault keys didn't change.
* **With ClickHouse:** deploy 73 s, `verify.sh` **214/214**, teardown 2 min. **`EX11_CLICKHOUSE=0`:** 55 s, **205/205**, 2 min.
* Rows on both replicas: p50 ~3 s, p99 5.5 s. Both tables equal the auditor (fresh, after a kill, after a pause).
* Zero leftovers both times, also checked directly in ClickHouse, Prometheus' Kafka metrics and Kubernetes.
* `check.sh --kafka --grant` **100/100**. Brokers not restarted; never more than one Spark driver at once.
* Build session (throwaway local kind, amd64): a replay of ~9,400 records added no row through `ch-sink`.

## Open issues
* A backlog replays as 5-second batches, one INSERT each: hours of retained trades take long to catch up (DESIGN §7.6).
* `keeper-1` used ~330 of 384 MiB all night before this session, and less under the lab's load. C.2b's alerts should cover it.
* Not tested: a cluster without the ClickHouse tier at all (only `EX11_CLICKHOUSE=0`).

## Next action
1. **Owner:** merge the platform PR, then the workloads PR. Turn the root's sync back on and expect 153/153. Only then
   delete the platform branch:
   `kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`
2. K.7b needs P10 (the `KafkaConnect` grant) first.
