# Step E.8 handoff: `08-approval-gate`, a person between an agent and an action (build 2026-12-23, verify 2026-12-24)

## What changed (branches `se3/E.8-approval-gate` in both repos, rebased onto `main` with E.7b)
* **Platform (kind only), [ADR 0011](../../adr/0011-approval-gates-for-application-workflows.md):** `argo-workflows/manifests/approval-gates.yaml` (Application
  `kind-argo-workflows-approval-gates`): namespace `ex-08-approval-gate-workflows`, approver SSO account, two admission policies, quota.
  Agent namespace `ex-08-approval-gate`. `WorkflowTemplate` in the `examples` AppProject.
* **Workloads:** agent → agentgateway → `approval-mcp` (Rust, one tool) → workflow notify / approval (30 min) / publish; ntfy inside the example.
* **Fixes of the verify session:** one, in workloads: the route `approval-mcp-actors` syncs after its policy (wave 2). The image is the build's.

## How it was verified (Mac, arm64, Argo CD, real Keycloak, kagent 1.0.0, Substrate and model)
* **`helm upgrade argocd`** (revision 11) added only `WorkflowTemplate`; no Argo CD pod was replaced. Both policies refuse in the gate's namespace only.
* **Cycle:** deploy 46 s, `verify.sh` **52/52** in 31 min (with the full 30 minutes), teardown 60 s, zero leftovers, a no-op when repeated. 162 apps.
* **The owner in a browser:** two requests ended as `reject` and published nothing; the third was approved, and its notice names the approver.
  `platform-admin` still signs in to Argo Workflows.
* **Never open:** the policy existed 2 s before its route, and went after it.
* **Nothing else moved:** only `k8s-credential-provider` and `kagent-controller` were replaced, once each; the autoscaler added a third argo-server.
  The other agentgateway routes and the sign-in redirect answered the same in 188 rounds. `02-mcp-actor-jwt` 20/20, `spark-platform-smoke` succeeded.
* Argo's archive has the finished requests, for 5 days. One still waiting at teardown is deleted and not archived.

## Open issues
* **Approvers overlook the choice.** The form starts with `reject` and doesn't ask for a choice; the owner sent it unchanged twice. It fails safe. A neutral
  first value (`choose`) would show that a choice is needed, but changes ADR 0011 decision 4: the owner decides.
* **"The same request" means the same words.** The model sometimes adds a period or copies an instruction into the text. That is a new request, which again needs a person.
* **`02-mcp-actor-jwt` and `03-per-user-tools` have the same sync-wave gap** (route and policy both in wave 1): for a moment, any user of the realm could pass. Not fixed here.
* Any `helm upgrade argocd` from a branch without E.8 removes `WorkflowTemplate` again.

## Next action
**Owner:** merge the platform PR, then turn the root's sync back on **right away** (four apps track the branch). Expect 162/162. Then the workloads PR.
`kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`
