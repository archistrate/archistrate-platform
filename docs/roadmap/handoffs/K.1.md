# Step K.1 handoff: generator, topics and the example harness (2026-12-20)

## What changed (branches `se3/K.1-*`; merged as #153 + archistrate/archistrate-workloads#4)
* **Platform:** P1–P7 for `ex-11-kafka-markets`; [ADR 0010](../../adr/0010-data-plane-grants-for-application-namespaces.md)
  Accepted. Found live: Argo CD needs a platform Role (`argocd-appcontroller-platform`, Spark prereq) to render the
  Spark chart's `spark` ServiceAccount there.
* **Workloads:** Rust workspace + `deny.toml`; `ex11-common`, `market-sim`, `ex11-lab`; 8 schemas, 30 fixtures; the
  harness and `_lib/kafka.sh`, `_lib/rustfs.sh`; the first image pipeline (`images.yaml`, `images.yml`,
  `scripts/images/`, CI `images` job, `cargo test`, `cargo deny`).
* **Owner decision:** `rate` is the wall rate at 10× (speed is pacing only). DESIGN §3.1/§3.3/§4.1 also record
  `event_id` with the entity, and the reader groups `assign`-only readers need `Describe` on.

## How it was verified
* **Local:** 20 Rust tests (GBM moments, correlation, determinism, restart replay, Java murmur2 vectors). On a
  throwaway Kafka 4.1, SIGKILL per delivery mode matched DESIGN §3.1 (idempotent: dups only from the last window;
  transactional: none; at-most-once: gaps); a bounded run wrote exactly 20,000; universe changes applied per day.
* **Mac (6 apps branch-pinned, root paused):** brokers did not roll; `helm upgrade argocd` rev 6 (only
  `additionalProjects`); realm sync 9 changes. Image built natively (amd64 6.5 min, arm64 8.7 min); unchanged inputs
  skip. deploy 34 s → verify **19/19** (4 negative) → a rolled `market-sim-0` resumed from its checkpoint → teardown
  36 s, **zero leftovers**, idempotent. Final run on `inputs-1ae9db8ab22a` with `EX11_UNIVERSE=120 EX11_SPEED=20`: 19/19.

## Open issues
* Root `kind-applicationsets` was paused on the branch; **resolved after the merge** (141/141 on `main`, 2026-12-20).
* The workstation → Mac link dropped TCP 6443 at times; an SSH tunnel to the API (`localhost:16443`) worked.
* Not yet in-cluster: the non-idempotent delivery modes and bounded runs (K.4 G6). Image builds have no layer cache.

## Next action
Owner merges the platform PR, then re-enables the root:
`kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`
(no DB app changed: no CNPG reapply). Merge the workloads PR once `ci-ok` is green; run `use-cluster.sh remote`
once (adds `kafka-lab` to hosts). Then K.2 in a new session.
