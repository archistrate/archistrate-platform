# Step K.6b handoff: brokers that fail, and the Cruise Control switch (build + verify, 2026-12-22)

## What changed (branches `se3/K.6b-cruise-control` here, `se3/K.6b-broker-failures` in workloads; pushed, not merged)
* **P9, platform:** kustomize component `cluster/components/cruise-control`, `ignoreApplicationDifferences` in `kind-kafka`,
  `scripts/kafka/cruise-control.sh on|off|status` (it starts the sync itself: RollingSync doesn't, argo-cd#30556), `kafka-cli.sh`.
* **Workloads:** D1, D2, O1, O2, O4 on `experiments/brokers.sh`, `restore-brokers.sh [--check]`, `ex11-lab probe`. LAB.md quotes
  the runs. All need `EX11_DISRUPTIVE=1`.
* **Fixed in the verify** (DESIGN §11.1 "Found in the verify (K.6b)"):
  * **what ends the outage after a crash:** acks=all is blocked on every partition until the broker is fenced **or** its
    restarted process follows again, before it is registered. The build said "until the session times out";
  * the probe ended outages too early; D1 needed Kafka during its own fault (504 on a marker, script stopped and restored);
    O2's load sample was too short; `run-all.sh` counted the closing cluster check as an experiment.

## How it was verified (Mac)
* `kind-kafka` on the branch: the operator restarted once, the brokers didn't. Switch on and off: about 2 minutes each.
* Clean deploy 73 s → `verify.sh` **154/154** (20 min) → `run-all.sh brokers` **5/5 held** (24 min) → teardown 112 s, zero
  leftovers. D2 `--second cut` held once, earlier. Only LAB.md and a curve's empty samples changed after that pass.
* E.g. crash: its partition back after 7.8 s, the others at acks=all after 4.3 s; D1: 1,683 of 18,000 confirmed acks=1 records gone.
* `kind-kafka` back on `main`, auto-sync on: `restore-brokers.sh --check` clean, switch off, **145/145** Synced/Healthy.
* `data-prepper` (restarted before the runs) had its members back after every experiment and logged no failed
  authentication. Its topic is empty, so this shows membership, not processing.

## Open issues
* Why Data Prepper got stuck on 2026-12-20 is unknown. Broker crashes and rolls didn't reproduce it. No alert would show it.
* On a branch, `run-all.sh brokers` ends non-zero: `kind-applicationsets` is OutOfSync by design (UPGRADING §E).
* K.6a's open platform Spark token issue is untouched.

## Next action
Owner: open, review and merge the PRs, platform first (O2 needs its scripts). The merge restarts the Strimzi operator once,
not the brokers. Then K.7a, which needs C.3.
