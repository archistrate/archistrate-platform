# Step K.4b handoff: lab consumers, runs, the timeline and G6 (build + verify, 2026-12-21)
## What changed (archistrate/archistrate-workloads#12, branches `se3/K.4b-lab-consumers`; no platform change)
* **Build** (`98d7edf`, pins `e4d77d9`): `lab-consumer` ×8 (a supervisor's child worker, so a crash is a real exit
  137; commit `auto`/`before`/`after`/`transactional`, classic or KIP-848, static membership); BFF instances, runs,
  timeline + evidence, brokers; SPA panels with a G6 walkthrough; `experiments/lib.sh` + `G6.sh`.
* **Verify** (`9b5b3d2` … `e4558dd`, DESIGN §11.1): verify.sh read a G6 run's evidence after its topic was deleted;
  Mac-gateway stalls broke a PATCH, a DELETE and a sign-in (now retried only when curl sent nothing; a sign-in always);
  G6.sh leaves the Lab idle for sweeps, and its summary has `protocol` and an outage-aware `reassignment_s`;
  `MALLOC_ARENA_MAX=2`: a never-crashed worker reached 75 Mi of 96 Mi over 15 runs, now ~26 Mi (peak 36).

## How it was verified (Mac, images `e4d77d9`)
* Deploy 58 s → verify **118/118** at `e4558dd` → teardown 90 s, zero leftovers, 143/143 Synced/Healthy; no restarts.
* `G6.sh`, 100,000 events, seed 42, zero gaps in every run (duplicates / moved by the action / longest reassignment):

  | variant | classic (cooperative-sticky) | consumer (KIP-848) |
  |---|---|---|
  | stop | 0 / 1,3,5 / 2.9 s | 0 / 3,4,5 / 0.5 s |
  | crash | 294 / none, back to -1 / 44.3 s | 1,612 / 4 / 62.3 s |
  | pause | 0 / none / – | 0 / none / – |
  | static | 171 / none / – (12.6 s in verify.sh's run) | 145 / none / 49.7 s (`UNRELEASED_INSTANCE_ID` until the session expired) |
* **G6 from the Lab area** (browser): Publish N events → preset g6 → start -0/-1 → stop -1 at 30 s → start at 60 s.
  Timeline evidence: 100,000 offsets, 0 duplicates, 0 gaps; stop moved 1,3,5 in 2.9 s, the restart 0,1,2 in 2.5 s.

## Open issues
* KIP-848 crash → reassignment took 62 s against a 45 s session; the VM clock steps on resync (14 s), so K.6a measures it.
* KRaft quorum churn on the Mac (epoch 363; 3 controller moves in 5 min) and one SASL `Authentication failure` in a
  `lab` Job (K.3b saw one too): check both before K.6b stops brokers. Results `.md` are gitignored (LAB.md quotes them).

## Next action
Owner: review and merge archistrate/archistrate-workloads#12 and #163. Then K.5a in a new session.
