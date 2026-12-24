# Step E.7a handoff: `07-ambient-agent`, an agent that an event wakes (build and verify, 2026-12-23)

## What changed (branches `se3/E.7-ambient-agent` in both repos; `main` with E.3 to E.6 merged in)
* **Platform (kind only):** agent namespace, watch list, Substrate grant; Kafka listener peer and CA reader; `EventBus`, `EventSource`,
  `Sensor` in the `examples` AppProject; **new** `kagent/manifests/agent-callers.yaml` (Application `kind-kagent-agent-callers`): a route to
  one Agent for one Keycloak client, 4 calls/min and 20/h (ADR 0008 decision 6). `sessions-as.sh` accepts `AGENT_USER_TOKEN`.
* **Workloads:** Argo Events pipeline → `waker` (Rust) → agentgateway → `triage-agent`; the waker writes the dead letters.
* **Commits of the verify session.** Platform: `82c9838` (merge); `b8e5177`, the route in `agent-callers.yaml` syncs after its policy; this
  handoff with the §8 row and a line in the argo-workflows README. Workloads: `56fae0e` (merge); `eac55de`, **the one fix**.
* **For E.7b and E.8, stacked on this branch: `waker/` did not change**, nor its image. `eac55de` touches 07's `lib.sh` (one variable) and
  `teardown.sh` (the consumer group, after the client secrets).

## How it was verified (Mac, arm64, Argo CD, real Keycloak, kagent 1.0.0 and model)
* **`helm upgrade argocd`** (revision 10) added only the three kinds; no Argo CD pod was replaced.
* **Cycle, twice:** deploy 37 and 31 s, `verify.sh` **19/19**, teardown 26 and 70 s, zero leftovers, a no-op when repeated. No permanent diff. 161 apps.
* **kagent:** two events in three records gave two sessions; the duplicate got the first run's task. The waker's token has no role or group.
* **Never open:** the policy existed 2 s before its route.
* **Nothing else moved:** no broker restarted; only `k8s-credential-provider` and `kagent-controller` were replaced, once each. The other
  agentgateway routes answered the same in ~400 rounds of calls without a token. `01-hello-agent` 10/10.
* **Found and fixed:** teardown left the empty consumer group `ex07.alerts` to the brokers' 10-minute sweep. Now it deletes it and checks.

## Open issues
* Argo CD has a health check for `EventBus` only: the Application stays Healthy with a broken `EventSource` or `Sensor`. `verify.sh` checks both.
* The "meets the limit" check can fail when the route's minute rolls over just before the event (it didn't here). E.7b's branch fixes it.

## Next action
**Owner:** merge the platform PR, then turn the root's sync back on **right away** (five apps track the branch). Expect 161/161. Then the workloads PR, then E.7b.
`kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`
