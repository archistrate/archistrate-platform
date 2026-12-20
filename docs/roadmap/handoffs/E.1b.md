# Step E.1b handoff: `01-hello-agent`, a declarative kagent Agent (build, 2026-12-20)

## What changed (branch `se3/E.1b-hello-agent` in both repos: platform #149, archistrate/archistrate-workloads#2)
* **Workloads** `examples/01-hello-agent/`: `manifests/` (SA `hello-agent-worker`, WorkerPool + Harness `hello-agent`,
  Agent `hello-agent` on `kagent/shared-openai`, sync waves 0/1/2); `prereq/` only Argo CD's Role (the platform owns
  the namespace); `deploy.sh` adds user `ex-01-hello-agent` (`kagent-users`, random password in labelled Secret
  `hello-agent-user`); `verify.sh` 8 positive + 2 negative checks; `teardown.sh` sessions → Application → prereqs →
  user, then waits for kagent's GC and runs the leftover check (incl. Keycloak user, Substrate objects, pods).
  New `_lib/substrate.sh` (read-only `kubectl ate` as `substrate-admin`, 20-min token in memory), `_lib/kagent.sh`;
  user helpers in `_lib/keycloak.sh`. Examples README drops the "Agents in `kagent`" fallback; AGENTS.md lib table.
* **Platform**: `scripts/kagent/sessions-as.sh <user> list|delete [<ns>/<agent>]` (controller `/mcp`
  `list_sessions`/`delete_session`, stateless, no initialize); sign-in + port-forward moved to
  `scripts/kagent/lib-kagent-user.sh`, shared with `invoke-agent-as.sh` (same CLI/output). kagent README §3; PLAN §8.

## How it was verified (Mac, workloads `fe2a095`)
* Lint + kind/dev/prod render + kubeconform; server-side dry run against the live CRDs.
* `deploy.sh` → Synced/Healthy; `verify.sh` all 10 checks passed (reply in 2 s; template, golden tag and session
  actor in atespace `ex-01-hello-agent`; 401 on A2A and `/mcp` without a token); `teardown.sh` → zero leftovers in
  15 s, confirmed by hand with `kubectl ate get`; a second `teardown.sh` is a clean no-op. 141/141 apps healthy.
* Finding: golden tags are named by uid and point at their template via `status.actorTemplateUid`; session actors
  via `actorTemplate.name`. `ex_ate_agent_objects` attributes by those references; teardown records template uids
  first so an orphaned tag still counts.

## Open issues
* E.1a scratch objects (`e1a-scratch-agent-c6ff79c28bf7`, its tag, one session actor) still expire ~2026-12-23.
* PLAN E.2/E.6/E.7 still say `deps: E.1` (read as E.1b).

## Next action
Owner merges #149, then archistrate/archistrate-workloads#2 (platform first: workloads scripts call `sessions-as.sh` from the platform clone).
Then start E.2 in a new session.
