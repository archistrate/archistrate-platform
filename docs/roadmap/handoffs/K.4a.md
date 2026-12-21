# Step K.4a handoff: lake-sink, market-auditor and the lake browser (2026-12-21)

## What changed (archistrate/archistrate-workloads#10 + #161; branches `se3/K.4a-lake-sink-auditor`)
* K.4 split into K.4a/K.4b (owner); K.3b's draft PRs (#160, archistrate/archistrate-workloads#9) were merged first.
* **lake-sink:** trades → Parquet (zstd, `DECIMAL(18,4)`) at `raw/<topic>/date=/hour=/<p>-<first>-<last>.parquet`.
  Batches close on an offset count or a record-time window, cover up to the closing record − 1, and are committed
  only after the upload; poison → DLQ; cooperative-sticky, static membership, an upload queue that pauses (backpressure).
* **market-auditor:** `read_committed`, assign-only, from the day's first instrument record (`offsetsForTimes`);
  missing/duplicates/reordering, poison, bars, latency; `/report`, `/metrics`. Both have Lab panels; the console has
  a Lake page (coverage vs committed offsets, Parquet preview). `ex11-common`: `lake`, `plane`, `s3`, consumer
  specs/status. `deny.toml` allows ISC (owner). No platform change.
* Found (DESIGN §7.1/§7.2): `rd_kafka_offset_store` stores offset + 1 (a restart skipped a record); a static member
  blocks `DeleteGroups` for 45 s (cleanup retries); the Rust SDK ignores `AWS_CA_BUNDLE`; every ex11 process rewrote
  one CA file in place (likely K.3b's one-off auth failure); Argo CD's Role needed `podmonitors`; the auditor was
  OOMKilled replaying a busy day (bounded fetches: 87 → 42 MB).

## How it was verified
* Local: fmt/clippy/tests, deny, SPA build, lint, render; against a local Kafka + RustFS: `kill -9` → contiguous lake.
* Mac (images pinned in `9e4c5ad`, head `a459e1f`): fresh deploy 48 s → verify **106/106** in 6 min → teardown 85 s,
  zero leftovers; 143/143 Synced/Healthy, nothing pinned to a branch, no restarts. Kill -9 with 5,464 records in
  open batches: no gap, overlap or committed offset outside the lake; auditor clean. Pause: lag 1,361 → 2,581 in
  20 s with commits frozen; resume drained.

## Open issues
* verify.sh flaked on the harness, now fixed: kind's VM clock is ~5 s behind the workstation (audit checks read by
  offset now), and connections to the Mac's gateway sometimes stall (10 s connect timeout, reads retried).
* The RustFS console listing is a browser check for the owner (`rustfs-viewers` list; `rustfs-admins` read).

## Next action
Merge both K.4a PRs; then K.4b in a new session, reusing `ex11-common::plane`, bounded fetches, `store_offset(last)`.
