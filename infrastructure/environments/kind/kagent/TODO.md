# kagent — status (kind)

kagent **1.0.0** is a GitOps product on the app-of-applicationsets path
(`applicationsets/kind-kagent.yaml`). Design, components, sync waves, database,
SSO and the 0.9 → 1.0 migration notes live in
[platforms/kagent/README.md](../../../../platforms/kagent/README.md); the Agent
Substrate runtime it depends on is the separate `substrate` tier
([platforms/substrate/README.md](../../../../platforms/substrate/README.md)).

Quick reference:

- `kagent-system`: controller (substrate client via pod certificate), UI,
  oauth2-proxy, kagent-tools, CNPG `kagent-db` + the `kagent-db-setup` hook Job.
- `kagent`: Harness `kagent`, WorkerPool `kagent-default` (worker pods),
  ModelConfig, RemoteMCPServers, prompts, tier-owned Agents.
- Seed the local vault (OpenAI key, OIDC client/cookie secrets, DB login
  passwords): `OPENAI_API_KEY=... scripts/bootstrap/deploy-kagent.sh kind`
  (run automatically by `scripts/argocd/deploy-applicationsets.sh`).
- UI: `https://kagent.kind.archistrate.dev` (`127.0.0.1 kagent.kind.archistrate.dev` in `/etc/hosts`).

## Follow-ups

- [x] Per-agent MCP identity: the shared `kagent` client proxy
      (`agentgateway-egress`) is retired; the opensearch RemoteMCPServers use
      `spec.actorJwt` (substrate actor JWTs) on agentgateway `/mcp/actors/*`.
      Per-agent *authorization* is tracked in
      [platforms/substrate/TODO.md](../../../../platforms/substrate/TODO.md).
- [ ] Re-add observability tooling removed in 1.0 (grafana-mcp is now
      `contrib/tools/mcp-grafana` upstream) as a tier-owned RemoteMCPServer.
- [ ] Adopt upstream controller-side JWT validation when kagent ships it.
- [x] Harness images on kind come from the GHCR mirror (`config.harnessImages`);
      the three packages must be **public** (atelet pulls anonymously) — see
      [platforms/substrate/TODO.md](../../../../platforms/substrate/TODO.md).
