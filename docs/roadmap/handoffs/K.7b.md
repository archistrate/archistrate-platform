# Step K.7b handoff: Kafka Connect and A3 (build and verify, 2026-12-23)

## What changed (branches `se3/K.7b-kafka-connect` in both repos; `main` with C.2b, C.4 and K.5c merged in)
* **Platform (P10, kind only):** Strimzi also watches `ex-11-kafka-markets`; the `examples` project allows `KafkaConnect`
  and `KafkaConnector`; ClickHouse allows `KeeperMap` and has the user `ex11_markets_connect`. **The namespace moved from the
  Spark tier to the Kafka tier** (ADR 0010).
* **Workloads:** image `connect`, Component `manifests/connect` (`EX11_CONNECT=auto|0|1`), the console's third path, A3.
* **Fixed in the verify:**
  * platform `5dd68a3`: a ClickHouse restore under another name, and the drill, failed for a database with a `KeeperMap` table.
    They now leave it out. Also ADR 0010: what the namespace move did on the Mac;
  * workloads `dac1815`: A3 and `verify.sh` killed Connect 35 ms after the first sight, always too late on the Mac. Now measured;
  * workloads `5a9f1f8`, `5053842`: the CA's copy syncs before Connect. Without it Strimzi gave up, and Connect came 8 minutes late.

## How it was verified (Mac, arm64, Argo CD)
* **The move:** `PruneSkipped` in Argo CD's log: without the annotation the namespace would be gone. Same UID, brokers not restarted.
* `helm upgrade argocd` (revision 8) changed only `additionalProjects`. ClickHouse's servers restarted one at a time.
* **With Connect:** deploy 2 min, `verify.sh` **218/218**, teardown 2 min. The first run was 217/218 (the kill, above).
* **A3 8/8** with `EX11_DISRUPTIVE=1`, on the first deployment, after the kill was fixed. **`EX11_CONNECT=0`:** 68 s, **215/215**, teardown 2 min.
* Zero leftovers each time, also checked directly. Never more than one Spark application at once.
* `check.sh --kafka --grant --lake --backup` **128/128**. 159 apps, 158 Synced/Healthy (the paused root is OutOfSync until the merge).
* **Connect's memory:** about 0.5 GiB, peak 0.83 (limit 1).

## Open issues
* The sink's flaw on a quiet topic isn't reported upstream yet (DESIGN §7.6).
* **Decided (owner):** the unchanged MPL-2.0 data file in the connector's jar (Public Suffix List) is fine, for this file only.

## Next action
**Owner:** merge the platform PR, then the workloads PR. Then turn the root's sync back on and expect 159/159. Only then delete
the platform branch:
`kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`
