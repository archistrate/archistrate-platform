# Step K.5a handoff: the Spark bars stream (build + verify, 2026-12-22)

## What changed (workloads `se3/K.5a-spark-bars`; platform `se3/K.5a-spark-bars`)
* **Build** (`faaa009`, pins `88ed4cc`): `spark/bars_stream.py` (ConfigMap `ex11-spark-jobs`): trades → watermark →
  `dropDuplicatesWithinWatermark(event_id)` → 1-min OHLCV + VWAP → Iceberg `lakehouse.ex11_markets.bars_1m`, then
  table → `ex11.markets.bars.1m.v1`; S3 checkpoints per query and name; driver `/progress` + `/table`. Spark
  KafkaUser/client, `_lib/polaris.sh` (namespace + writer/reader principals), BFF start/stop/restart of the
  `SparkApplication` (audited), Lab panel, Lake page Iceberg section; verify.sh covers S3, R2, B5.
* **Verify** (`169d48c`, pins `2ff5957`; DESIGN §7.3 "Found in the verify"): Argo CD's Role needed `configmaps`;
  `_lib/polaris.sh` gives each client its own `groups` mapper (Keycloak applies `microprofile-jwt` only to holders of
  its mapped roles, so Polaris saw no principal role); a stream started from the Git defaults has no generation
  (the first control record is generation 0, so the first change never showed as pending).
* **Platform** (this branch): kind Polaris catalog `kmsUnavailable: true` (RustFS STS rejects the `kms:Decrypt key/*`
  statement Polaris adds to read-only vends); the Spark operator pod carries `watched-namespaces` as an annotation
  (it reads the list only at start: it had never watched `ex-11-kafka-markets`). Both applied live by hand (catalog
  via `polaris_config.py`, operator `rollout restart`); merging rolls the operator once.

## How it was verified (Mac, images `2ff5957`)
* Teardown → fresh deploy 97 s → verify **137/137** (16 min) → teardown 105 s, zero leftovers, 143/143 Synced/Healthy.
* S3: driver killed at 4,851 rows → 6,640, 0 duplicate (security, minute). R2: restart with its checkpoint 0
  duplicates; new checkpoint from `latest` after 60 s down: 19 minutes without a bar, 0 duplicates; from `earliest`:
  177 duplicates. B5: `maxOffsetsPerTrigger` 500 → largest batch 498. 0 rows dropped by the watermark.
* Local: cargo fmt/clippy/test (+1 test), lint/render, platform `validate-helm.sh kind` and polaris-config tests.

## Open issues
* Snapshots aren't expired (~8,600/day; teardown removes them). No pandas/pyarrow: K.5b takes the interval join.
  Platform `prod` operator values list only `spark`: add the annotation there with its first app namespace.

## Next action
Owner: review and merge the workloads and platform PRs for K.5a. Then K.5b (build) in a new session.
