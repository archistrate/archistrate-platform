# Step E.7b handoff: `07-ambient-agent`, a weekly schedule (build 2026-12-23, verify 2026-12-24)

**Owner decision:** an Argo Events calendar in front of the waker, not kagent's `ScheduledRunService` (why: ADR 0008 decision 6, example README).

## What changed (branches `se3/E.7b-scheduled-agent` in both repos, rebased onto `main` with E.7a)
* **Workloads:** `manifests/schedule.yaml` (Mondays 06:00 UTC), a second Sensor trigger, and the waker takes the slot as the event's id: one slot, one
  run. Same Keycloak client, route and limit as E.7a. The Sensor's `wake` trigger now needs `conditions: alert`; without it, it waits for all dependencies.
* **`verify.sh`** runs a copy, `schedule-now`, that ticks every 15 s as one fixed slot. **`teardown.sh`** stops the schedule first.
* **A check of E.7a repaired:** "an event that meets the limit" failed when the route's minute rolled over just before the event (about 1 in 7).
* **Platform:** docs only, no new grant.
* **Commits of the verify session:** this handoff with the §8 row. **No fixes**; the waker image is the one the build pinned.

## How it was verified (Mac, arm64, Argo CD, real Keycloak, kagent 1.0.0 and model)
* Offline: lint, render, shell tests, image pins, 19 Rust tests; `validate-helm.sh kind dev prod`.
* **Cycle:** deploy 22 s, `verify.sh` **23/23** in 3 min 10 s (E.7a's 19 and 4 new), teardown 46 s, zero leftovers, a no-op when repeated.
  Afterwards the example's, Keycloak's and Kafka's objects and the kagent and Kafka pods were the same as before the deploy. 161/161 apps.
* **One slot, one run:** two ticks (different Argo ids) had the same message id and task, and kagent had one more session. The answer was useful.
* **Argo CD:** `schedule` Synced, next tick Monday 2026-12-28 06:00 UTC. It left a `schedule-now` alone through a hard refresh and a sync with prune.
* **Ctrl-C** (from a terminal) after the first tick: `verify.sh` ended after 1 s, and `schedule-now` and its pod were gone.
* **Teardown order,** with a `schedule-now` left behind on purpose: auto-sync off, both schedules, 1.3 s later the events, then the rest.

## Open issues
* Not proven: a real Monday tick. It needs the example deployed and the Mac awake; a tick that falls into a sleep is late or skipped.
* PLAN §1.14 and §1.17 still name kagent's scheduled runs for ambient agents: for a planning session.
* `verify.sh` fits twice into an hour (the route's 20 calls); an interrupted run counts too.

## Next action
**Owner:** merge the platform PR, then the workloads PR. Nothing to switch back: no platform app tracks the branch. Then E.8.
