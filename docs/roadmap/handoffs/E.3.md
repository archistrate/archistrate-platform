# Step E.3 handoff: `03-per-user-tools`, user token passthrough (build and verify, 2026-12-23)

## What changed (branches `se3/E.3-per-user-tools` in both repos, rebased onto `main` with E.2)
* **Platform (kind only):** agent namespace `ex-03-per-user-tools` (no `substrate-ca-bundle`: the route takes Keycloak
  tokens), its kagent watch-list entry, its Substrate grant. Docs: IDENTITIES.md §7.6, kagent README §3.
* **Workloads:** `examples/03-per-user-tools`: `team-notes` (rmcp; `whoami`, `list_notes`, `add_note`), a route policy and
  tool rules on `jwt.groups`, a passthrough Agent, users alice (reader) and bob (no role). New helpers in `_lib/keycloak.sh`.
* **Finding:** a new realm role must also be mapped into client scope `microprofile-jwt`, or it never reaches
  `jwt.groups` and everyone gets 403. `deploy.sh` does it with kcadm.
* **Commits of the verify session (for E.4's rebase):**
  * platform: only this handoff and the §8 row. The rebase had one conflict, in §8: `main`'s E.2 row, this branch's E.3 and E.4 – E.9 rows.
  * workloads `5e3f239`, the only fix: `probe_cleanup` of `02-mcp-actor-jwt` also deletes `probe-pod`. It touches `probe.sh` and
    `teardown.sh`. The rebase had no conflicts, and E.3 itself needed no fixes.
## How it was verified (Mac, arm64, Argo CD, the shared OpenAI model)
* **No `helm upgrade`.** Only `k8s-credential-provider` and `kagent-controller` were replaced; no other pod changed or restarted.
* **Cycle:** deploy 43 s, `verify.sh` **22/22** in 38 s, again 22/22 after a second deploy; teardown 94 s, then a no-op.
* **Through the model:** alice's answer quotes the pod and her user name; bob's says he has no access, and his calls got only 403.
* **Without the model or the scripts' requests** (plain `curl` with each token): alice 200, her write 400; bob 403, also with alice's
  MCP session, forged user headers and a trailing slash. agentgateway logged only 403 for bob, and only alice's calls reached the server.
* **After teardown,** also checked directly: only the platform's objects in the namespace; no actors, templates, tags, users, groups, roles,
  scope mappings or snapshots in RustFS.
* **The `probe-pod` fix:** the old cleanup left the pod after a SIGKILL; now `teardown.sh` and Ctrl-C delete it. Example 02: 20/20.
* `01-hello-agent` (shared Keycloak helpers): 10/10, zero leftovers. 159 apps, 158 Synced/Healthy (the paused root is OutOfSync).
* In the build, on a throwaway kind (amd64) with a real Keycloak and a scripted model: each control removed on its own (route rule, tool
  rules, user headers, NetworkPolicy, scope mapping) fails its own checks; teardown also recovers from a lost password Secret.

## Next action
**Owner:** merge the platform PR, then turn the root's sync back on **right away**: the merge deletes the branch, and `kind-kagent-prereq`,
`kind-kagent-controller` and `kind-substrate-control-plane` track it. Expect 159/159. Then merge the workloads PR and rebase E.4.
`kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`
