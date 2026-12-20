# Step E.0 handoff: workloads repo, examples harness, `examples` AppProject (2026-12-19)

## What changed
* **Private `archistrate/archistrate-workloads`** (`~/repos/archistrate-workloads`): §3.2 layout, governance docs,
  ADR 0001 (**Apache-2.0** + DCO, owner decision; linked from ADR 0007). CI → `ci-ok`: shellcheck, yamllint,
  `scripts/render.sh kind dev prod` + kubeconform (a unit without all 3 overlays fails), cargo once `Cargo.toml`
  exists. Ruleset `main` (id 30018629); no merge commits; web sign-off required.
* `examples/_lib/`: `config.sh` (label domain, `ex_init`), `guard.sh` (allow-listed context **and** `kind://` nodes),
  `argocd.sh` (repo credential, Application apply/wait-for-commit/delete, `ex_app_expect_refused`), `keycloak.sh`
  (kcadm in the pod, realm roles, SA grants, realm sync), `registry.sh` (`/v0/apply` POST/DELETE), `leftovers.sh`.
* `examples/00-smoke`: ConfigMap via Application `ex-00-smoke`; verify = 3 positive + 4 negative (other namespace,
  ClusterRole, Role refused by the project; nothing created).
* Platform: kind `additionalProjects.examples` (workloads repo, `ex-*`, no cluster kinds, 16 kinds), AUTH.md, PLAN.

## Verified
* Workloads CI green on `main` (`1168f4c`). `helm upgrade argocd` with the live + branch values: diff = only
  `AppProject/examples` (rev 3); 141/141 apps still Synced/Healthy.
* Mac round-trip from `se3/E.0-smoke-fixes`: deploy (×3, idempotent), verify all pass, the leftover check lists all 5
  objects while deployed, teardown (×2) → zero leftovers.

## Open issues
* Merged: this branch as #145, the workloads fixes (tracking annotation, `/foreground` finalizer, wait for the
  commit) as archistrate-workloads#1. Round-trip re-run from workloads `main` `37a528b`: all checks, zero leftovers.
* Unexercised: `keycloak.sh` writes and `registry.sh` (first used in E.1–E.3).
* Secret `repo-archistrate-workloads` comes from `deploy.sh` (`ARGOCD_WORKLOADS_REPO_TOKEN`, else
  `ARGOCD_REPO_TOKEN`, which now covers both repos); after a rebuild, export one before the first `deploy.sh`.
  The `examples` project is imperative Helm, already applied (rev 3); a bootstrap from `main` now includes it.

## Next action
Start E.1 in a new session (Agent in `kagent` with an `ex-01-` prefix, per the spike).
