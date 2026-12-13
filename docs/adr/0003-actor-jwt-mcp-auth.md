# 0003. Agents call MCP tools with per-actor JWTs

* **Status:** Accepted (retroactive)
* **Date:** recorded 2026-12-13
* **Roadmap step:** 0.5

## Context
kagent agents run as actors on Agent Substrate, in gVisor sandboxes. They call MCP servers (OpenSearch RAG, Agent
Registry, …) that in turn call data services. The tool calls need an identity, and the usual choices are all weak:
* A **shared service account or API key** for all agents: every agent gets the union of all access, the secret lives
  in the sandbox, and audit logs can't tell agents apart.
* **One Keycloak client per agent**: needs a secret per agent, plus bootstrap and rotation for each one.

Substrate already gives every actor a workload identity and can mint short-lived tokens for it. kagent can bind a
`RemoteMCPServer` to that identity (`spec.actorJwt`).

## Decision
Agents call MCP tools **as themselves**, using Substrate-minted **Actor JWTs**, and no agent holds a credential:
* Each actor-identity `RemoteMCPServer` sets `actorJwt` (audience = the resource, short expiry). Substrate's egress
  gateway injects and refreshes `Authorization: Bearer <actor JWT>`. The runtime only ever sees a placeholder.
* agentgateway validates the token on a dedicated `/mcp/actors/<server>` route (issuer `idp.ate-system.svc`,
  audience, and a CEL check that `sub` is in the expected atespace). It then **passes the same token through**.
* The MCP server holds no credentials of its own. It forwards the token, and the data service (e.g. OpenSearch) maps
  `actor/<atespace>/*` to a role and authorizes the call.
* The trust boundary is the **atespace** (= the agents' namespace). Each request still carries a distinct per-actor
  subject for audit.
* Per-**user** access uses a different route: Keycloak token passthrough (Pattern A) or separate agents per audience
  (Pattern B), as described in IDENTITIES.md §7.6.

## Consequences
* There are no agent secrets to store, rotate or leak, and every tool call is attributable to one actor.
* Authorization is enforced at three layers: the gateway route, the MCP tool policy, and the data service's role
  mapping. The data layer is the strongest.
* Authorization is per atespace for now, not per agent. Per-agent authorization is a follow-up
  ([platforms/substrate/TODO.md](../../platforms/substrate/TODO.md)).
* kagent requires identical `actorJwt` settings for all servers on one origin per Agent. Servers with different
  audiences go on separate Agents, or every server gets all the audiences.
* An actor-identity agent has the same access whoever calls it. It must only do what every `kagent-user` may do.
* MCP servers must not let callers redirect the forwarded token (e.g. `OPENSEARCH_DYNAMIC_CONNECTION=false`).

## References
* [infrastructure/AUTH.md §4.5](../../infrastructure/AUTH.md#45-kagent--mcp-tools--per-agent-actor-jwt--token-passthrough): the flow, settings and files.
* [infrastructure/IDENTITIES.md §7](../../infrastructure/IDENTITIES.md#7-agents-kagent-and-agent-substrate): end-to-end authn/authz, tool- and data-level rules, per-user patterns.
* [platforms/substrate/README.md](../../platforms/substrate/README.md).
