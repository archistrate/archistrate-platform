# Step K.6a handoff: the experiments inside the example's scope (build + verify, 2026-12-22)

## What changed (workloads `se3/K.6a-experiments`; platform: this plan and handoff only)
* **Build** (to `557ba5e`): 29 scripts next to G6 on a shared `framework.sh`, `run-all.sh`, `LAB.md`, the missing levers.
* **Verify** (`668dd1f` … `7b57897`; DESIGN §11.1 "Found in the verify (K.6a)"):
  * **the bars stream died every 5 minutes** and resumed from its checkpoint: Iceberg renewed its Polaris token by token
    exchange, which Keycloak refuses. The console sets `token-exchange-enabled=false`;
  * **faults that weren't:** kindnet's NetworkPolicy never cuts established connections, and a forced pod delete still sends
    SIGTERM. Now `ex11_cut` (blackhole route from an ephemeral container) and `ex11_kill_pod` (cut, then delete), in
    `verify.sh` too. NetworkPolicy `lab-isolated` is gone;
  * the console showed no size or rate for topics with a hyphen;
  * checks that measured the wrong thing: S2, G5, B6, O3; and a race since K.4b: the lag sampler overwrote the answers the
    script was reading (a flaky G6).

## How it was verified (Mac)
* **All 30 experiments held on the cluster**; 17 of them again after a clean redeploy. S2, S3 and G6 also ran on the final images,
  the others on earlier images of this branch and before the race fix. First runs ever of R2, B5, S1–S3, R1's Spark half and A2.
* Final commit `7b57897`: fresh deploy 57 s → `verify.sh` **153/153** (20 min) → teardown 109 s, zero leftovers, 143/143
  Synced/Healthy. Run `verify.sh` before the experiments: it expects no bars yet.
* LAB.md quotes 11 groups of runs. E.g. crash with static membership 3 s, without 28 s; D4, 3 crashes per mode: 290
  duplicates idempotent, 0 transactional; S1: 66 trades missing = 66 dropped.

## Open issues
* **Platform Spark** (Spark Connect `server.yaml`, Argo Workflows `defaults.json`) sets `token-refresh-enabled` without
  `token-exchange-enabled=false`: probably the same failure in jobs over 5 minutes. Not tested; needs a platform PR.
* **K.6b:** deleting a broker pod is probably a clean (controlled) shutdown, not a dead leader. D1 and O4 need a real crash.
* LAB.md's explanations are drafts from the evidence, for the owner to check. The results files are gitignored.

## Next action
Owner: open, review and merge the K.6a PRs from `se3/K.6a-experiments` (workloads, then platform). Then K.6b (build session), with nothing else using Kafka.
