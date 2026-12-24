# Step E.6 handoff: `06-egress-and-secrets`, Substrate egress control (build and verify, 2026-12-23)

## What changed (branches `se3/E.6-egress-and-secrets` in both repos, with `main` including E.4 merged in; E.6 goes before E.5)
* **Platform (kind only):** agent namespace `ex-06-egress-and-secrets` and its watch-list entry. Its Substrate grant also covers its own
  namespace, and a new Role lets the credential provider read Secret `dummyjson-token` there, nothing else. kagent README §3 has the recipe.
* **Workloads:** `examples/06-egress-and-secrets`: `EgressPolicy`, Agent, probe actors, unit tests. No image: the Agent uses kagent's `bash`.
* **The site:** dummyjson.com, as its published test user `averya` (token: 7 days). A grant covers every path: never use a site that echoes headers.
* **Commits of the verify session.** Platform: the merge `6ba7167`; this handoff and the §8 row. Workloads: the merge `8cdb390`, and three fixes:
  * `e7687fe`: the scan missed a token at the end of a file without a newline (it ran into the next file). New test. Only arm64's file order showed it.
  * `3706406`: Ctrl-C left a temporary directory in `/tmp` (no token in it).
  * `cec3d9a`: `verify.sh` now also searches the agent's answers for the token.

## How it was verified (Mac, arm64, Argo CD, the shared OpenAI model, dummyjson.com)
* **No `helm upgrade`.** Only `k8s-credential-provider` and `kagent-controller` were replaced; no other pod changed or restarted.
* **Cycle:** deploy 22 s, `verify.sh` **29/29** in under 2 min, teardown 77 s, zero leftovers, and a no-op the second time. The first verify was 27/28 (`e7687fe`).
* **The model** ran both long commands unchanged and named Avery Scott; no prompt changed.
* **Also checked without the scripts:** the token's claims match the site's public record, before any request carried it; it's not in kagent's
  database (tool output included) or the controller's log; the provider may `get` that one Secret, and not list or write any.
* **Ctrl-C, twice** (with the probe Secret present; with an actor in the second atespace): exit 130, everything gone in about 2 s.
* **After teardown:** only the platform's objects in the namespace; no actors, templates, tags, Keycloak user or snapshots in RustFS.
* 159 apps, 158 Synced/Healthy (the paused root is OutOfSync until the merge). In the build, four controls broken on purpose each failed their own check.

## Shared files, for the merges of E.5 and E.7a (keep both sides)
* Platform: kagent `prereq/namespaces.yaml` and `values.yaml`, `substrate-values.yaml`, `credential-provider-rbac-kagent.yaml`, kagent README §3,
  substrate README §4.2, `IDENTITIES.md` §7.4, `PLAN.md` §8. Workloads: `examples/README.md` only.

## Next action
**Owner:** merge the platform PR, then turn the root's sync back on **right away**: the merge deletes the branch, and `kind-kagent-prereq`,
`kind-kagent-substrate-credential-provider`, `kind-substrate-control-plane` and `kind-kagent-controller` track it. Expect 159/159. Then the workloads PR.
`kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`
