# Step K.0 handoff: `11-kafka-markets` design (approved 2026-12-20, refined the same day)

## What changed (branches `se3/K.0-kafka-markets-design`; merged as #152 + archistrate/archistrate-workloads#3)
* **Workloads `examples/11-kafka-markets/DESIGN.md` (Approved):** configurable universe (★ 100), speed (★ 10×) and
  rate; console areas **Cluster** and **Lab** (§5.1); D54/D55; measured budget; platform PRs P1–P9; 35 experiments;
  owner decisions (§12). A header table maps each K step to its sections.
* **Refinement (owner):**
  * break the system on purpose: bounded N-event runs (§3.1), 8 individually controlled **lab consumers** (§7.5), the
    timeline topic `ex11.lab.events.v1`, fault levers and evidence (§11.1);
  * the owner's six themes mapped to experiments, with G6 ("stop one of two consumers") built in K.4;
  * **`ch-sink`** (§7.6) as K.7's third path: simulation → Kafka → consumer → ClickHouse.
* **Workloads ADRs 0002** (images) **and 0003** (Kafka clients and event contracts): Accepted.
* **Platform PLAN:** Phase K anchors, budget, K.1/K.3–K.7 aligned; D54/D55 confirmed; §8 K.0 done. The
  data-plane-grants ADR is **0010**, because C.0 reserves 0009.

## How it was verified
* Read the context pack and the files each prerequisite names. Checked upstream: librdkafka docs, `rdkafka` 0.40,
  Strimzi 1.1 CRD, arm64 runners.
* **Mac, read-only:** one VM of 14 CPUs / 39.1 GiB for 4 nodes; 29.5 GiB working set; Kafka at 27 MiB per broker
  (899 GB free); PodMonitors need `release: kube-prometheus-stack`; Polaris doesn't admit the namespace (→ P7).
* **zstd on disk:** ~414 B per record in one-record batches down to ~61 B in batches of 16, hence `linger.ms` 500.
* Markdown tables checked.

## Open issues
* P9 (the Cruise Control switch) has to be proven under RollingSync. The network-isolation lever (§11.1) has to be
  checked against kind's network-policy implementation in K.6.

## Next action
Start K.1 in a new session: the platform PR (P1–P7 + ADR 0010), then `market-sim` (including bounded runs), the
harness and the image pipeline.
