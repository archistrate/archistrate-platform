# Step K.3a handoff: console admin actions and the audit trail (2026-12-21)

## What changed (archistrate/archistrate-workloads#8 + #159; branches `se3/K.3a-kafka-console-admin`)
* **Plan:** K.3 split into K.3a (Cluster-area admin actions) and K.3b (Lab area) at the start of the build (owner).
* **BFF (`admin.rs`, `audit.rs`):** create/alter/grow/produce/delete scratch topics; DeleteRecords on any `ex11.*`
  topic but the audit topic; offset resets (earliest, latest, timestamp, offset; GET preview) only for an **empty**
  group (409 names the members); `/api/scratch` (caps, budget); quotas on `/api/acls`. Scratch rules (DESIGN §3.2):
  ≤ 12 partitions, `retention.bytes` 1–32 MiB, `compact` only as `compact,delete`, Σ partitions × retention ≤ 64 MiB.
  Every attempt after sign-in writes one `audit.v1` record (`ok`/`error`/`denied`, CloudEvents headers). Changes need
  `kafka-admin`, `X-Requested-By: kafka-console` (CSRF) and a typed `confirm` on destructive ones.
* **`ex11-common`:** `groups::alter_offsets` (AlterConsumerGroupOffsets via `rdkafka-sys`); every producer sets
  `allow.auto.create.topics=false` (workloads ADR 0003 decision 6 amended).
* **SPA (`admin.tsx`):** admin panels on the Topics, Topic and Group pages (hidden from viewers), Audit link, quotas.
* **No platform change:** the BFF's `KafkaUser` already had every ACL.

## How it was verified
* Local: fmt/clippy/tests (audit records validate against `audit.v1`; name, config and budget rules), cargo-deny,
  npm typecheck/build/licenses, lint, render + kubeconform.
* Mac (branch, platform untouched): fresh deploy 50 s → verify **71/71** (54 + 17 K.3a) in 3 min 28 s → teardown, zero
  leftovers. Browser pass as the admin: create, produce (murmur2 picked the partition), group reset preview + apply,
  Audit page. A re-creation repro stayed 404 for 6.5 min on the fixed images.

## Open issues
* Found: librdkafka **producers** auto-create topics by default; the BFF's producer recreated a deleted scratch topic
  after 4 min 16 s with `retention.bytes=-1` (fixed). AlterConfigs replaces all overrides (the BFF merges).
* The first verify after deploy had a one-off `Local: Authentication failure` for the `lab` identity (2 checks);
  the next Jobs, a rerun and the fresh-deploy run passed. The Mac's network degraded the same hour (RTT 8 → 80 ms,
  API timeouts): the final teardown ran through the SSH tunnel.
* An aborted verify leaves its group-reader Jobs until their 600 s TTL; teardown reports them, a rerun passes.

## Next action
K.3a is closed in §8 by this PR (no follow-up plan PR). The example is torn down and no Argo CD app is pinned to a
branch. K.3b (the Lab area) in a new session; it starts by deploying from workloads `main` (`deploy.sh`, `verify.sh`
71/71).
