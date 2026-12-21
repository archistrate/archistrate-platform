# Step K.3b handoff: the console's Lab area (2026-12-21)

## What changed (archistrate/archistrate-workloads#9 + #160; branches `se3/K.3b-kafka-console-lab`)
* **BFF (`lab.rs`):** reads `ex11.lab.control.v1`/`state.v1` from the start (assign, no group) and tails them.
  `GET /api/lab` returns spec, desired (Git defaults ⊕ spec), each instance's status and heartbeat, presets and the
  platform's read-only switches. `PATCH` (merge patch), `POST …/presets/{name}` and `DELETE` (tombstone) write the next
  generation: `kafka-admin` only, audited (`lab-update`/`lab-preset`/`lab-reset`, target `lab/<component>`), checked
  against `control.v1.json` and by market-sim's own `Knobs::apply` (the crate is a library). Changing `universe`,
  `seed`, `delivery`, `partitioner` or `key_mode` needs the typed name `market-sim`. 503 until the topic is read.
* **SPA (`lab.tsx`):** status strip, a form built from `control.v1.json` (spec, applied value, Git default, when it
  applies), start/stop, presets (`default`, `small-fast`, `burst`), reset, Platform (read-only). Viewers: read-only.
* **Control-plane fixes (DESIGN §5.1/§6):** a tombstone carries its generation in header `ex11_generation`;
  market-sim applies a tombstone live (it was ignored until a restart) and reports the running day's
  `universe`/`seed` as `effective` (requested ones in `pending`); `control.v1.json` requires a non-idempotent
  `delivery` with `acks` 0/1. The BFF keeps generations above every `observed_generation`.

## How it was verified
* Local: fmt/clippy/tests (merge, confirmations, presets, generations across a tombstone), deny, npm, lint, render.
* Mac (branch): `main` baseline 71/71 first; final images: fresh deploy 43 s → verify **83/83** in 3 min 48 s
  (stop/start, rate + speed live, universe pending, restarts of market-sim and the BFF, presets, reset, restore, audit)
  → teardown, zero leftovers, idempotent. Browser pass: `small-fast` preset → universe 22 applied at the next
  simulated day (78 names delisted), pending until then.

## Open issues
* The first `deploy.sh` (fresh Keycloak clients) failed once with `Local: Authentication failure` writing the control
  record; a rerun passed. Same symptom as K.3a's first verify: likely a new client's first token. Retry or wait in
  `deploy.sh` if it recurs.
* The Mac's API server timed out from the workstation again (RTT ~110 ms): the work ran through the SSH tunnel.

## Next action
K.3b is closed in §8 by this PR (no platform change). The example is torn down; no Argo CD app is pinned to a branch
(143/143 Synced/Healthy). K.4 in a new session: it adds its components to `lab::components()` and panels to `lab.tsx`.
