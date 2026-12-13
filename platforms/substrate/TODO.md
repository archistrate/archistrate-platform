# Agent Substrate — open items

Design and current state: [README.md](README.md). Items are ordered by when
they block: **go-live** items must be done before dev/prod run real agents.

## Decisions pending

- [ ] **S3 bucket names (go-live).** Placeholders today follow the platform
      pattern `archistrate-<env>-substrate-snapshots` and
      `archistrate-<env>-substrate-assets`. When the final names are chosen, change
      them together in:
  - `infrastructure/terraform/modules/platform/main.tf` (`local.substrate_snapshots_bucket`, `local.substrate_assets_bucket`)
  - `infrastructure/environments/<env>/substrate/substrate-values.yaml`
    (`ateApi.snapshotLocation`, `gvisorAssets.baseURL`)
  - `infrastructure/environments/<env>/kagent/manifests/runtime/harness.yaml`
    (`substrate.snapshotPolicy.location`)

  Then re-run `scripts/staging/mirror-substrate-assets.sh <env>`. Renaming a
  bucket that already holds snapshots needs a copy, and the actor/tag rows in
  `substrate-db` reference the old location.
- [ ] **Namespaces.** Keep upstream's `ate-system` /
      `podcertificate-controller-system` (current, see README §1.3) or rename
      to `substrate-system`? Renaming changes every SPIFFE ID, the API
      audience, and the actor JWT issuer pinned by agentgateway and OpenSearch.
      Recommendation: keep.

## High availability (go-live for prod)

- [ ] **atenet router, atenet egress gateway and ate-controller run 1
      replica.** The substrate 1.0.1 chart hard-codes this; ate-api-server and
      ate-idp-server already run 2. Options:
  1. Upstream issue/PR for `replicas` values (preferred).
  2. A chart patch `chart-patches/substrate/0003-*.patch`, but only after
     confirming each component supports multiple replicas. ate-controller is a
     controller (leader election?), and the router/egress keep per-connection
     state.

  Until then, a node loss interrupts actor ingress/egress until the pod is
  rescheduled. Add PodDisruptionBudgets once replicas > 1.

## Identity and authorization

- [ ] **Per-agent authorization.** Agents authenticate as themselves (actor
      JWT, `sub=actor/<atespace>/<actor>`), but agentgateway and OpenSearch
      authorize by **atespace** (`actor/kagent/*`). Actor names are
      per-session, not per Agent. Options:
  - one namespace (= atespace) per trust level of agents (no new code), or
  - an ext-authz step that calls kagent `AgentIdentityService/ResolveAgentIdentity`
    (add `kagent-agent-info` to the token audiences) and authorizes by Agent
    name/labels.
- [ ] **Per-user access (kagent side).** kagent 1.0.0 authorizes users with
      `NoopAuthorizer`, so every `kagent-user` can start every Agent.
      Options ([IDENTITIES.md §7.6](../../infrastructure/IDENTITIES.md#76-per-user-access-to-agents-and-tools-in-practice)):
  - [x] Pattern A (user token passthrough): done on kind, `kagent/opensearch-obo-agent`
    (tokenPassthrough to `/mcp/opensearch*`), tested with three users via
    `scripts/kagent/invoke-agent-as.sh`. Open: dev/prod rollout, and a
    `backend.mcp.authorization` tool policy if readers and writers need
    different tools;
  - [ ] True OBO: Keycloak token exchange (RFC 8693) to an `opensearch`
    audience at agentgateway, the MCP server or a kagent embedding program,
    then require that audience downstream
    ([IDENTITIES.md §7.6](../../infrastructure/IDENTITIES.md#user-token-passthrough-is-not-oauth-obo));
  - Pattern B: a custom kagent `Authorizer` (custom controller build) or one
    kagent installation per audience.
- [ ] **One actor token per origin.** All actorJwt RemoteMCPServers behind
      `agentgateway:8080` must share identical `actorJwt` settings. If a
      future MCP service needs a different audience, either give it a second
      audience in the shared list or a distinct origin (a dedicated Service
      name for agentgateway).
- [ ] **Actor JWTs cross the cluster network in cleartext** (agentgateway's
      in-cluster listener is HTTP on 8080, as for Keycloak tokens today).
      The same listener serves substrate's public key set to OpenSearch
      (`/substrate-idp/openid/v1/jwks`), so its integrity on that leg relies on
      the cluster network too, exactly as Keycloak's JWKS does today.
      Consider an HTTPS listener or a mesh for East/West traffic.
- [ ] **agentgateway listener ports accept any in-cluster source**
      (agentgateway tier, pre-existing). Its NetworkPolicy restricts only the
      admin/UI port. Consider an allow-list (`atenet-egress`, kagent, the
      products that call it).

## Operations

- [ ] **GHCR visibility (kind).** Make these mirror packages public after the
      first `mirror-images` CI run (GitHub UI; no API exists):
      `golang-adk`, `kagent-claude-harness`, `kagent-codex-harness`.
- [ ] **Asset mirror automation.** `mirror-substrate-assets.sh` is
      operator-run, like the ECR image mirror. Move both into a CI job once the
      AWS OIDC role (`AWS_TERRAFORM_ROLE_ARN` pattern) exists.
- [ ] **CA expiry.** CA pools are valid for one year with no automatic renewal
      (README §7). Add an alert, or a scheduled check of the bootstrap Job's
      pools.
- [ ] **Observability.** OTLP **traces** now go to the jaeger tier
      (`otel.traces`, [platforms/jaeger](../jaeger/README.md)); OTLP metrics and
      logs stay off (Jaeger stores traces only — an OpenTelemetry Collector
      gateway would be needed to route them). Add ServiceMonitors now that the
      monitoring tier exists.
- [ ] **Snapshot durability (EKS).** Enable S3 versioning or replication on the
      snapshot bucket if snapshots must outlive the cluster. Substrate deletes
      unreferenced snapshots itself.
- [ ] **microVM sandboxes** need KVM (bare-metal nodes) and the
      `ateworker-microvm` images/assets. Not enabled.
