# 0008. Run kagent Agents in application namespaces

* **Status:** Accepted (verified on the kind cluster, Step E.1a build)
* **Date:** 2026-12-19
* **Roadmap step:** E.1a (pulls the kagent part of 1.4b forward)

## Context
Step E.1 deploys the first agent example, `01-hello-agent`, through Argo CD into its own `ex-01-hello-agent`
namespace. The E.0 spike found that kagent can run Agents only in `kagent`. The owner decided (2026-12-19) that
kagent must watch application namespaces, rather than examples putting Agents in `kagent` with an `ex-` prefix.
Facts checked against kagent 1.0.0 (chart `infrastructure/charts/kagent`, kagent `docs/architecture`) and the live
cluster:

* **Watch scope.** `global.watchNamespaces` drives both the controller's watch list and one set of Roles per listed
  namespace. The chart renders those Roles *into* each namespace, so a listed namespace must exist before the kagent
  tier syncs. There is no wildcard and no label selector. An empty list means cluster-wide: ClusterRoles that include
  **create/update on Secrets** (`rbac/management-role.yaml`) in every namespace.
* **Namespace-local references.** Agent → Harness and Harness → WorkerPool are `LocalObjectReference`s, so each
  application namespace needs its own Harness and WorkerPool. The WorkerPool runs one gVisor worker pod. Measured
  idle: 1m CPU and 15 MiB.
* **Cross-namespace models are supported.** A ModelConfig with `spec.allowedNamespaces` (`Same` | `All` | `Selector`)
  can be referenced as `{name, namespace}` from other watched namespaces. Credentials stay in the ModelConfig's
  namespace, and Substrate's egress gateway injects them. The actor's atespace still needs an explicit
  `credentialProvider.namespacePolicies` grant to that namespace (Substrate values, no wildcard).
* **Atespace = namespace.** The kagent controller is a Substrate bootstrap owner and creates atespaces itself. An
  Agent compiles to an actor template plus a golden-snapshot tag in that atespace. Sessions create actors.
* `EgressPolicy` and `RemoteMCPServer` Secret references are namespace-local, so a cross-namespace model grant
  doesn't let an example's own objects reach other Secrets in `kagent`.

Options considered:

1. **Cluster-wide watch** (empty list). No per-namespace edits, but the controller could write Secrets everywhere,
   including the platform namespaces. Rejected.
2. **Agents in `kagent` with an `ex-` prefix** (the E.0 fallback). No platform change, but Argo CD can't own the
   Agent under the `ex-*` project, or else the project must allow writes to `kagent`, where it can't stop an
   example from overwriting platform Agents or Secrets. Rejected by the owner.
3. **Upstream label-selector watch.** The right end state, but it's a kagent feature (upstream issue). Not a fork.
4. **Explicit, platform-owned application namespaces (chosen).**

## Decision
An **agent namespace** is an application namespace that kagent watches. On kind, until 1.4b generates them from
tenant grants:

1. **The platform owns agent namespaces.** The kagent tier's `prereq/namespaces.yaml` creates each one, labelled
   `platform.archistrate.dev/agent-namespace=true`, so the chart can render kagent's Roles in it. One list in the
   kind kagent values (`global.watchNamespaces`) names them, and a matching `credentialProvider.namespacePolicies`
   entry in the Substrate values (`atespace: <ns>`, `allowedNamespaces: [kagent]`) goes with it. The examples
   catalog registers its agent examples there **once, as a batch**: `ex-01-hello-agent` now, and the others when they
   are built. A new list entry is the only platform edit an agent namespace needs. The kagent chart renders its
   Roles into the namespace through the privileged `kind` AppProject, so that project lists `ex-*` as a destination
   (once; its only source is this repo).
2. **Shared models live in `kagent`.** A platform ModelConfig `kagent/shared-openai` (the existing `kagent-openai`
   key, `allowedNamespaces.from: All`) is referenced as `{name: shared-openai, namespace: kagent}`. `All` is bounded
   by the watch list. The key never leaves `kagent`, and Phase 3 replaces this with agentgateway-routed models.
3. **The application owns its runtime.** The Harness (snapshot location `gs://ate-snapshots/<namespace>/`),
   WorkerPool, worker ServiceAccount, Agents and any local ModelConfigs are synced by the application's own Argo CD
   Application. The `examples` AppProject whitelist gains `api.kagent.dev/Harness` and `ate.dev/WorkerPool`. Worker
   pods exist only while the application is deployed.
4. **Teardown** deletes the application's sessions first (kagent `SessionService.DeleteSession`, as the session's
   owner), then its objects. kagent's runtime-revision GC deletes an actor template and its golden tag only when no
   Agent and no session (`runtime_instance`) references the revision. A session left behind keeps its suspended
   actor, template and tag until `config.sessions.idleTtl` (3 days on kind) expires it. The namespace and the
   empty atespace remain, because they are platform-owned.
5. **dev/prod** use the same mechanism per environment. Examples never run there (E.9), and tenant namespaces get
   it from the tenant chart (1.4b).

6. **A machine that starts an Agent gets a platform-owned route to that one Agent** (added in Step E.7a, 2026-12-23).
   kagent lets every accepted caller start every Agent, and the `kagent-user` role admits to all of them. So a machine
   doesn't get that role. The platform adds an HTTPRoute for the Agent's A2A path in `kagent-system`, with a policy
   that admits one Keycloak client and limits its rate (`kagent/manifests/agent-callers.yaml`). Rejected: a
   ReferenceGrant to `kagent-controller`, because the application could then route to every Agent; and a bearer token
   in the Sensor, because it expires after minutes.
   **A schedule is such a machine too** (Step E.7b, 2026-12-23): the application raises an event on a schedule, and the
   same client calls the same route. Rejected: kagent's `ScheduledRunService` (checked in the source of 1.0.0). Its
   schedules are database rows outside Git. Creating one takes `kagent-user`. The controller starts the runs itself, so
   the route's rate limit doesn't apply, and it doesn't check the creator's rights again when a schedule fires.

## Consequences
* Agent examples get real Argo CD ownership of their Agents in `ex-*`. E.9's done-when check ("no admin-only steps
  beyond creating the namespace") already matches, because the platform creates the namespace.
* Each agent namespace costs one idle worker pod while deployed, and a platform edit in three places (namespace,
  watch list, Substrate grant) until 1.4b. A missing namespace fails the kagent tier's sync, so the namespace and
  the watch entry ship in one change.
* The kagent tier has a sync-order dependency: namespaces before the chart. The prereq wave already provides it.
* Every agent namespace may use the shared OpenAI key. Budgets per actor come with agentgateway (Phase 3).
* The chart also renders `kagent-tools-cluster-admin-role` (all verbs on namespaced kinds) into every watched
  namespace, as it already does in `kagent`, so the bundled tools MCP server can act inside agent namespaces.
* kagent 1.0's user authorizer is `NoopAuthorizer`: any SSO user with `kagent-user` can invoke any Agent in any
  watched namespace. Restricting that is Pattern B in `platforms/kagent/README.md`.

## Verification (Step E.1a build, 2026-12-19, Mac kind cluster)
A scratch ServiceAccount, WorkerPool, Harness and Agent (`modelConfig: {name: shared-openai, namespace: kagent}`)
were applied by hand in `ex-01-hello-agent` and then deleted.
* The Agent became Ready (refs resolved, golden snapshot under `gs://ate-snapshots/ex-01-hello-agent/`).
* A throwaway Keycloak user in `kagent-users` only invoked it through `scripts/kagent/invoke-agent-as.sh` and got
  the model's reply (`TASK_STATE_COMPLETED`), so the shared key was injected across namespaces.
* No extra NetworkPolicy: Substrate generates the pool's ingress policy (`substrate-<pool>`, from
  `atenet-router` only), and `atenet-egress` admits worker pods from any namespace.
* Deleting the objects removed the worker pod, WorkerPool policy and Harness. The actor template, golden tag and
  suspended session actor stayed (decision 4): the session was still live.
* Found during the build: the `kind` AppProject refused the chart's Roles in `ex-01-hello-agent` until it listed
  `ex-*` (decision 1).

## References
* kagent chart: `infrastructure/charts/kagent/templates/_helpers.tpl` (`kagent.watchNamespaces`), `rbac/`
* kagent docs: `docs/architecture/cross-namespace-references.md`, `credential-injection.md`
* kind: `infrastructure/environments/kind/kagent/` (values, `manifests/prereq`, `manifests/runtime`),
  `infrastructure/environments/kind/substrate/substrate-values.yaml` (`credentialProvider`)
* Roadmap: Steps E.1a, E.1b and 1.4b in [PLAN.md](../roadmap/PLAN.md)
