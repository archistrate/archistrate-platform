# Step E.4 handoff: `04-registry`, publish and discover (build and verify, 2026-12-23)

## What changed (branches `se3/E.4-registry` in both repos, rebased onto `main` with E.2 and E.3)
* **Platform (kind only):** agent namespace `ex-04-registry`, its kagent watch-list entry and Substrate grant; its atespace
  in policy `agentregistry-mcp-actors`. Docs: agentregistry README §5–§7, kagent README §3, AUTH.md.
* **Workloads:** `examples/04-registry` publishes example 02's `notes-mcp` and `notes-agent` (02 needn't run). `catalog-agent`
  finds them. It sources 02's `probe.sh`: if a later step moves that file, update `04-registry/lib.sh`.
* `_lib/registry.sh`: `/v0/apply` answers 200 even when an entry fails, so it now checks each entry. New `scripts/test.sh` in CI.
* **Commits of the verify session:** platform: this handoff and the §8 row. Workloads, all small:
  * `1ee6c41`: use 02's `probe_cleanup` directly, because E.3 taught it to delete the probe pod; the wrapper here was redundant.
  * `9662cfa`, README: the answer an actor really gets when it tries to publish (next section).
  * `c03a635`: silence a shellcheck false positive in `registry_test.sh` that only CI's version reports.
* The rebase conflicted only where E.3 added its own entries (§8, namespaces, watch list, grants, READMEs, AGENTS.md); both sides kept.

## How it was verified (Mac, arm64, Argo CD, the shared OpenAI model, a person's device-flow sign-in for deploy and teardown)
* **No `helm upgrade`.** Only `k8s-credential-provider` and `kagent-controller` were replaced; no other pod changed or restarted.
* **`verify.sh` 19/19** in 37 s. The agent named both entries and the URL; agentgateway logged its session's actor as the caller.
* **It can't publish:** the REST API answers 401. The body says `JWT token required`, but the gateway's log shows that the actor's
  token arrived and was refused (`token uses the unknown key`). Asked outright to publish, the agent declined; the catalog didn't change.
* **Interrupted `verify.sh`:** SIGTERM leaves nothing; after a SIGKILL, `probe_cleanup` and `teardown.sh` delete what is left.
* **`teardown.sh`:** zero leftovers. Also checked directly: no entries in the registry's database; no actors, templates, tags, Keycloak user
  or snapshots in RustFS; only the platform's objects in the namespace. A second teardown ran only in the build (it needs another sign-in).
* 159 apps, 158 Synced/Healthy (the paused root is OutOfSync until the merge).
* In the build, on a throwaway kind (amd64, scripted model): each of four controls removed, or the entries unpublished, fails its own checks.

## Next action
**Owner:** merge the platform PR, then turn the root's sync back on **right away**: the merge deletes the branch, and `kind-kagent-prereq`,
`kind-substrate-control-plane`, `kind-kagent-controller` and `kind-agentregistry-agentgateway` track it. Expect 159/159. Then merge the workloads PR.
`kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`
