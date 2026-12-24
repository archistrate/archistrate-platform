# Step E.5 handoff: `05-edge-exposure`, an MCP server and an agent on the edge gateway (build and verify, 2026-12-23)

## What changed (branches `se3/E.5-edge-exposure` in both repos; `main` with E.6 merged in)
* **Platform (kind only):** agent namespace `ex-05-edge-exposure`, watch-list entry, Substrate grant. New `kagent/manifests/edge-agents.yaml`
  (element `kind-kagent-edge-agents`): ReferenceGrants in `keycloak` and `agentgateway`, and the route agentgateway → controller for this one
  Agent. `GatewayExtension` and `TrafficPolicy` in the `examples` AppProject. Hostname `ex-05-edge` (`lib-hosts.sh`, fallback certificate).
* **Workloads:** `examples/05-edge-exposure`. MCP: kgateway → `edge-mcp` (read-only: kgateway can't tell tools apart). Agent: kgateway →
  agentgateway → controller. Device-flow client with its own audience; alice has only the edge role, bob only `kagent-user`.
* **Commits of the verify session.** Platform: the merge `4c9bee1`; `36ba1e6`, **the one fix**: the policy in `edge-agents.yaml` now syncs before
  its route, which otherwise could admit any realm user for a moment; this handoff and the §8 row. Workloads: `f00e91c` (merge), `a08d01c` (README output).

## How it was verified (Mac, arm64, Argo CD, real certificate, real model; clients on the workstation)
* **`helm upgrade argocd`** (revision 9) added only the two kinds; no Argo CD pod was replaced. Only `k8s-credential-provider` and
  `kagent-controller` were replaced, once each. The existing hostnames answer as before.
* **Cycle:** deploy 49 s, `verify.sh` **22/22** in 40 s, deploy, 22/22, teardown 47 s, zero leftovers, and a no-op the second time. No permanent diff. 160 apps.
* **Never open:** ~10,000 requests during both deploys and the teardown, without a token and as bob: only 404, 401 and 403. Policies exist 2 s before
  the routes; on teardown the routes are gone before Argo CD deletes a policy.
* **No way around:** from all four nodes, two namespaces, by Service and by pod IP, the server and the controller don't answer.
* **Tunnel:** its configuration has one hostname (`github-webhooks`), the rest is 404; Cloudflare refuses `ex-05-edge`.
* **Regressions:** `01-hello-agent` 10/10; example 11's console sign-in (viewer, admin, nobody 403, wrong password), zero leftovers.

## For the merge of E.7a (keep both sides)
* kagent `prereq/namespaces.yaml` and `values.yaml`, `substrate-values.yaml`, `kind-kagent.yaml`, `bootstrap/values.yaml`, AUTH.md, IDENTITIES.md,
  kagent README, PLAN.md §8. Workloads: `_lib/keycloak.sh`, `_lib/oidc.sh`, `AGENTS.md`, `examples/README.md`.
* **Any `helm upgrade argocd` from a branch without E.5 removes the two kinds again**: merge `main` first.

## Next action
**Owner:** merge the platform PR, then turn the root's sync back on **right away**: the merge deletes the branch, and `kind-kagent-prereq`,
`kind-kagent-controller`, `kind-kagent-edge-agents` and `kind-substrate-control-plane` track it. Expect 160/160. Then the workloads PR.
`kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`
