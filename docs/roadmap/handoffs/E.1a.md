# Step E.1a handoff: kagent Agents in application namespaces (design, 2026-12-19)

## What changed
* The owner chose "kagent watches application namespaces" over the E.0 fallback (Agents in `kagent` with an `ex-`
  prefix). That's 1.4b's kagent work, so E.1 was split (§0 rule 6): **E.1a** is the ADR plus the platform enabler
  (M · R), and **E.1b** is the `01-hello-agent` example (M · E).
* [ADR 0008](../../adr/0008-kagent-agents-in-application-namespaces.md) is **Proposed**, and PLAN Phase E, 1.4b, §7
  and §8 are updated. Branch `se3/E.1a-kagent-app-namespaces`, not committed. No cluster or workloads changes.
* E.1b owner choices: OpenAI; a throwaway Keycloak user created by `deploy.sh`, with a documented manual option to
  create your own users and groups for demos.

## Facts established (kagent 1.0.0, live Mac cluster)
* `global.watchNamespaces` has no wildcard or selector. Empty means ClusterRoles with Secret create/update
  everywhere, so it was rejected. The chart renders Roles into each listed namespace, so the namespace must exist first.
* Agent → Harness → WorkerPool are local references. An idle gVisor worker costs 1m CPU and 15 MiB.
* A ModelConfig `allowedNamespaces` enables cross-namespace models. Substrate also needs a `namespacePolicies` grant
  per atespace (kind Substrate values).
* The kagent controller is a Substrate bootstrap owner and creates atespaces. An Agent becomes an actor template
  plus a golden tag in atespace = namespace. With no session running there are no actors (`kubectl ate get actors -A`
  is empty). Inspect with `kubectl -n ate-system create token substrate-admin --audience api.ate-system.svc`, then
  `kubectl ate --token-file <f> get actor-template|tag|actor -A`.
* Argo CD's controller already has Agent, ModelConfig and Secret rights in `kagent`.

## Open issues (to verify in the E.1a build)
* Does kagent's runtime authorizer let a `kagent-users` caller start an Agent outside `kagent`?
* Do worker pods outside `kagent` need a NetworkPolicy?
* The workloads `examples/README.md` still describes the fallback. Change it in E.1b.

## Next action
The owner approves or amends ADR 0008. Then, in a new session: "Execute Step E.1a (build)". That means the platform
PR with the namespace, watch entry, Substrate grant and `shared-openai`, plus the AppProject whitelist and
`helm upgrade argocd`. Then the scratch-Agent check on the Mac, after which the ADR is set to Accepted.
