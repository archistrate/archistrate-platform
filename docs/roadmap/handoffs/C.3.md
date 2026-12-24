# Step C.3 handoff: Kafka integration (build + verify, 2026-12-22)

## What changed (branch `se3/C.3-clickhouse-kafka`; kind, dev, prod)
* **Spike passed, no fallback:** the Kafka engine signs in with a Keycloak token fetched through kgateway.
* **Tier, wave 5 (optional):** `keycloak-client.yaml`, `kafka-integration.yaml` (one named collection per grant).
* **Kafka tier:** listener peer, CA reader, KafkaUser `clickhouse`, topic `clickhouse.smoke`.
* **Docs:** README §5 (grant) and §9 (Kafka), ADR 0009 "As built (C.3)", ADR 0010 rows, AUTH §4.13.
* **Fixed in the verify: nothing.** After `112d5f8` there is only a docs commit (this file, §8, ADR 0009).

## What the design didn't know
* Each collection's name is generated per cluster (a hash with a key from the vault). C.2b (`backups`) and C.4 (`lake`)
  follow the same rule.
* A server that restarts without a collection that a Kafka table uses refuses DDL for that whole database.

## How it was verified
* **Build** (throwaway local kind, amd64, no Argo CD): 100 of 100, client-secret rotation, no kafka tier at all.
* **Verify** (Mac, arm64, Argo CD, Let's Encrypt gateway certificate): both new apps Healthy in under 30 s.
  `check.sh --kafka --grant` **100 of 100**, `--failover` **73 of 73**, with a Kafka table in place on the restarted server.
  Tokens last 5 minutes: both consumers still read new events after 9 and 11 minutes, with no error.
* The brokers didn't restart (same pods, 0 restarts). Outside `clickhouse` no pod was replaced.
* 153 apps, 152 Synced/Healthy. The paused root is OutOfSync (`kind-clickhouse`, `kind-kafka`) until the merge.

## Open issues
* EKS isn't tested.

## Next action
1. **Owner:** merge archistrate/archistrate-platform#172, then turn the root's sync back on and expect 153/153. Only then delete the branch:
   `kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`
2. **C.2b, K.7a** (stacked on the build commit, before its rebase): `git rebase --onto origin/main 464624e <branch>` after the
   merge. Before it, use `origin/se3/C.3-clickhouse-kafka` instead of `origin/main`.
