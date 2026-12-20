# Step E.1a handoff: kagent Agents in application namespaces (build, 2026-12-19)

## What changed (branch `se3/E.1a-kagent-app-namespaces`, one platform PR)
* [ADR 0008](../../adr/0008-kagent-agents-in-application-namespaces.md) **Accepted**, with a Verification section.
* kind: Namespace `ex-01-hello-agent` (label `platform.archistrate.dev/agent-namespace=true`) in kagent
  `prereq/namespaces.yaml` + `global.watchNamespaces`; Substrate `namespacePolicies` grant `{atespace:
  ex-01-hello-agent, allowedNamespaces: [kagent]}`; ModelConfig `kagent/shared-openai` (`allowedNamespaces: All`).
* Bootstrap: `examples` whitelist + `Harness`, `WorkerPool`; `kind` project destination `ex-*` (found in the build:
  the kagent chart's Roles in `ex-01-hello-agent` were "not permitted in project kind"). Helm `argocd` rev 5.
* Docs: kagent README §3, substrate README §5, PLAN E.1a/E.1b/§8. No dev/prod change (examples are kind only).

## How it was verified (Mac)
* Root `kind-applicationsets` paused; only `kind-kagent-{prereq,modelconfig,controller}` and
  `kind-substrate-control-plane` point at the branch (no DB app touched, so no CNPG reapply needed).
* Scratch SA + WorkerPool + Harness + Agent (`shared-openai`) in `ex-01-hello-agent`: Agent Ready. A throwaway
  Keycloak user in `kagent-users` only got the model's reply through `invoke-agent-as.sh` (user then deleted).
  Substrate made the pool's NetworkPolicy itself; nothing extra needed. 140/141 apps Synced/Healthy (the root is
  OutOfSync only because it is paused).

## Open issues
* Scratch leftovers in atespace `ex-01-hello-agent`: actor template `e1a-scratch-agent-c6ff79c28bf7`, its golden tag
  and one suspended session actor. A session pins them; its owner is deleted, so they expire via
  `sessions.idleTtl` (3 days, ~2026-12-23). Check with `kubectl ate get actor-template|tag|actor -A`.
* E.1b must delete the user's sessions before teardown (PLAN E.1b). Workloads `examples/README.md` still describes
  the fallback; E.1b's `prereq/` adds only the Argo CD Role (the platform owns the namespace).

## Next action
Owner reviews and merges the PR. Then re-enable the root:
`kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`
and confirm 141/141 Synced/Healthy (the 4 apps return to `main`). Then start E.1b in a new session.
