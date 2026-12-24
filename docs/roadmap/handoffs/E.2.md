# Step E.2 handoff: `02-mcp-actor-jwt`, a Rust MCP server behind agentgateway (build and verify, 2026-12-23)

## What changed (branches `se3/E.2-mcp-actor-jwt` in both repos; `main` with K.7b, C.4 and K.5c merged in)
* **Platform (kind only):** agent namespace `ex-02-mcp-actor-jwt`, also labelled for `substrate-ca-bundle`; its kagent
  watch-list entry; its Substrate grant. No AppProject change. Docs: kagent README, AUTH.md §4.5, IDENTITIES.md §7.4.
* **Workloads:** `examples/02-mcp-actor-jwt`: `notes-mcp` (rmcp; `list_notes`, `add_note`), route, policies, NetworkPolicy, Agent.
  `verify.sh` makes the negative checks from **probe actors** (raw Substrate actors), because the model never calls a tool it isn't
  offered. `notes-mcp` is its own Cargo workspace (workloads ADR 0002, decision 10); `scripts/rust.sh` checks all of them.
* **Commits of the verify session:** the two merges of `main` (platform `0cb6efa`, workloads `f7cc614`) and this handoff. No fixes
  were needed. The workloads merge had one conflict, in `ci.yml`: `main`'s cache key without `restore-keys`, over every `Cargo.lock`.

## How it was verified (Mac, arm64, Argo CD, the shared OpenAI model)
* **No `helm upgrade`:** a server-side dry run of the bootstrap chart equals the live release (revision 8).
* **Live tiers:** only `k8s-credential-provider` and `kagent-controller` were replaced; no other pod restarted.
* **Cycle:** deploy 44 s, `verify.sh` **20/20** in 42 s, again 20/20 after a second deploy; teardown 56 s, zero leftovers, and a no-op
  the second time. `01-hello-agent` as a regression: 10/10, zero leftovers.
* **Checked without the scripts:** the server itself lists `add_note` and `list_notes`; agentgateway logged the 400 for the write, and
  only `list_notes` calls reached the server; the pod's IP is unreachable from a pod in the namespace, which the gateway answers (401).
* **After teardown,** also checked directly: only the platform's objects in the namespace; no actors, templates, tags, Keycloak user,
  routes or snapshots in RustFS.
* 159 apps, 158 Synced/Healthy (the paused root is OutOfSync until the merge).
* In the build, on a throwaway kind (amd64): each control removed on its own fails its own checks.

## Next action
**Owner:** merge the platform PR, then turn the root's sync back on **right away**: the merge deletes the branch, and `kind-kagent-prereq`,
`kind-kagent-controller` and `kind-substrate-control-plane` track it. Expect 159/159. Then merge the workloads PR.
`kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`
