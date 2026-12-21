# Step K.2a handoff: console BFF, auth, Cluster pages; image cache; P8 (2026-12-20)

## What changed (merged as #155 + archistrate/archistrate-workloads#6; branches `se3/K.2-kafka-*`)
* **Owner decisions:** K.2 split into K.2a/K.2b; images stay release builds on every branch, release profile without LTO.
* **Platform (P8):** Kafka CR `metricsConfig: strimziMetricsReporter` (allow-list) + `kafkaExporter` (mirrored image);
  `products/kafka/monitoring` (3 Strimzi dashboards, PodMonitor chart) as wave-2 elements `kind-kafka-monitoring`,
  `kind-kafka-podmonitors`; `prometheus-from-app-namespaces` admits the console pod (ADR 0010 monitoring row).
* **Workloads:** `crates/kafka-console` (Rust BFF: RS256/iss/exp/azp re-validation, viewer/admin roles; Kafka +
  Prometheus + Strimzi CR reads) and `console/` (React/TS SPA, npm license gate, CI job `ui`); oauth2-proxy, HTTPRoute
  `kafka-lab`, NetworkPolicies, sign-in client, `prereq/console-rbac.yaml`, users viewer/admin/nobody, `_lib/oidc.sh`;
  image cache (cargo-chef + GHA cache, `plan.sh --warm` on `main`; ADR 0002 decision 9).

## How it was verified
* Local: fmt/clippy/tests, cargo-deny, npm licenses, shellcheck/yamllint, kubeconform, `validate-helm.sh kind`.
* CI images: cold 7–8.5 min/arch; warm rebuild 1.6–2.5 min/arch (`cargo chef cook` CACHED).
* Mac (root paused; `kind-kafka-operator`, `-cluster`, `-monitoring`, `-podmonitors`, `kind-monitoring-networking` on
  the branch): brokers rolled once, 4/4 scrapes up, dashboards loaded; 142/142 apps Synced/Healthy besides the paused
  root. Example: deploy 58 s → verify 34/34 → teardown 35 s, zero leftovers, idempotent. Browser check as the viewer.

## Open issues
* Found: reporter labels sanitize topic `.`→`_` (BFF maps names); KRaft metadata's controller id is random (UI shows
  the quorum leader); quorum epoch went 144→147 during the session (re-elections on the shared Mac; watch in K.6).
* Strimzi's OAuth dashboard is left out (JMX-only metrics). The workstation→Mac API needed the SSH tunnel again.

## Next action
Done after the merge (2026-12-20): root re-enabled; 143/143 Synced/Healthy on `main` `f137791`, no branch pins, brokers
not rolled again. The example, redeployed from workloads `main` `9f7f2f8`, verifies 34/34 and stays up at
`https://kafka-lab.kind.archistrate.dev` (tear it down with `examples/11-kafka-markets/teardown.sh`). Workloads `main`
warmed the build cache (4 cache-only builds, nothing pushed). Next: K.2b in a new session.
