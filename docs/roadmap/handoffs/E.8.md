# Step E.8 handoff: `08-approval-gate`, a person between an agent and an action (build 2026-12-23, verify 2026-12-24)

## What changed (branches `se3/E.8-approval-gate` in both repos, rebased onto `main` with E.7b)
* **Platform (kind only), [ADR 0011](../../adr/0011-approval-gates-for-application-workflows.md):** `argo-workflows/manifests/approval-gates.yaml` (Application
  `kind-argo-workflows-approval-gates`): namespace `ex-08-approval-gate-workflows`, approver SSO account, two admission policies, quota.
  Agent namespace `ex-08-approval-gate`. `WorkflowTemplate` in the `examples` AppProject.
* **Workloads:** agent → agentgateway → `approval-mcp` (Rust, one tool) → workflow notify / approval (30 min) / publish; ntfy inside the example.
* **Fix of the verify session:** the route `approval-mcp-actors` syncs after its policy (wave 2). Merged as #187 and archistrate/archistrate-workloads#26.
* **Then the form** (`se3/E.8-approval-form`; platform docs only): the owner sent the preselected `reject` twice, unread. Now the field is
  `approve-or-reject` and starts with `choose`. New image; `verify.sh` **53/53**, one check more; the owner approved with the new form.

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
* **Argo's form has no buttons.** Sent on `choose`, the request ends unpublished and the agent must ask again. The hub's page (5.3) gets two buttons.
* **"The same request" means the same words.** The model sometimes adds a period or copies an instruction into the text. That is a new request, which again needs a person.
* **`02-mcp-actor-jwt` and `03-per-user-tools` have the same sync-wave gap** (route and policy both in wave 1): for a moment, any user of the realm could pass. Not fixed here.
* **After a merge, refresh the root app until it shows the new commit, then turn its sync on.** After #187 it first synced the old `main` it had cached,
  and deleted the new gate app and its namespace for some seconds. They were empty; an app with data would lose it.

## Next action
None. E.9 is next in Phase E.
