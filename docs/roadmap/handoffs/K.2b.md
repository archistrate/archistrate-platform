# Step K.2b handoff: console messages, live tail, consumer groups (2026-12-20)

## What changed (archistrate/archistrate-workloads#7 + this plan's PR; branches `se3/K.2b-*`; drafts, not merged)
* **Workloads only**: no platform change. The BFF's `console-bff` ACLs (Read on `ex11.` topics and groups) already sufficed.
* **BFF:** `/api/topics/{t}/messages` (newest, offset, time, key → its murmur2 partition, filter: substring or
  `/json/pointer=value` over ≤ 10k records in 10 s; per-record schema check; `read_committed` default);
  `/api/tail/{t}` SSE (`assign`, no group; buffer 1,000 drops oldest and counts; 3 per user, 15 min; ends on SIGTERM);
  `/api/groups[/{id}]` (classic + KIP-848: members, target assignment, assignor, coordinator, live lag per partition,
  30 min Kafka Exporter history); `/api/schemas/{n}` (compiled from Git); `/api/acls` (KafkaUser rules + super users).
* **`ex11-common::groups`:** ListConsumerGroups/DescribeConsumerGroups/ListConsumerGroupOffsets via `rdkafka-sys`;
  `ex11-lab list`/`cleanup` use it, so teardown sees consumer-protocol groups. **`ex11-lab consume`** for verify.
* **SPA:** Messages, Live tail, Groups (chart + sparklines), ACLs, Schema pages. **HTTPRoute:** `/api/tail/` 960 s.

## How it was verified
* Local: fmt/clippy/tests, cargo-deny, npm typecheck/build/licenses, lint, render + kubeconform; a local BFF against
  the live cluster (token via the console client's code flow) and a browser pass over every page.
* Mac (example on the branch, platform untouched): deploy 47 s → verify **54/54** (3 min 34 s) → teardown 45 s, zero
  leftovers, idempotent; fresh deploy + verify passed again. Browser through kgateway as the viewer: topic ACLs, a live
  KIP-848 group, a tail of 692 records in 5 s with 0 dropped. Console pod 30 Mi.

## Open issues
* Found in the build: Envoy's default 15 s route timeout would cut tails; librdkafka's 64 MiB default prefetch got a
  128 Mi Job OOM-killed (exit 137), so `consume` bounds `queued.max.messages.kbytes` (the BFF's consumers too).
* Each browse opens a short-lived consumer (0.4–0.6 s); pool it if K.3/K.4 make that slow. KRaft epoch is 199 (147
  in K.2a): re-elections continue on the shared Mac (K.6). The Mac's API again needed the SSH tunnel.

## Next action
The example runs from the branch (Argo CD app pinned to `se3/K.2b-kafka-console-observe`). After the owner merges #7
and this PR: on workloads `main`, run `examples/11-kafka-markets/deploy.sh` (re-pins the app to `main`), then
`verify.sh` (54/54), and mark K.2b merged in §8. Then K.3 in a new session.
