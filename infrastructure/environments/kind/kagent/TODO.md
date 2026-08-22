# kagent — status

kagent is now onboarded as a GitOps product for **kind**. Argo CD reconciles it
via the app-of-apps tree:

- `releases/kind-kagent.yaml` — product parent (rendered by the `kind` root).
- `releases/kind-kagent-crds.yaml` — kagent.dev + kmcp/substrate CRDs (wave 0).
- `releases/kind-kagent-storage.yaml` — `kagent-local-path` StorageClass + PV
  (wave 0); host dir `<LOCAL_MOUNT>/kagent` → node `/opt/kagent-data` via
  `kind/kind-config.yaml` extraMounts (created by `scripts/kind/deploy-kind.sh`).
- `releases/kind-kagent-controller.yaml` — controller, UI, kmcp, kagent-tools,
  bundled PostgreSQL (wave 1). Images come from the GHCR mirror tracked in
  `infrastructure/images/kagent/images.yaml`.

Bootstrap prerequisites (namespace, Argo CD RBAC, pull secret) are applied by
`scripts/bootstrap/deploy-kagent.sh` (invoked from `scripts/kind/deploy-kind.sh`).
For kind, export `OPENAI_API_KEY` before running the bootstrap script; it seeds
the local backing Secret, and the wave-0 ExternalSecret materializes
`kagent-openai` for the controller and Agent workloads.

## Follow-ups (optional)

- [ ] Onboard dev/prod: populate `environments/{dev,prod}/kagent/values.yaml`
      (currently placeholders) and add `{dev,prod}-kagent-*.yaml` releases +
      AppProject destinations, then mirror images for those environments.
- [ ] Enable the optional demo tools (grafana-mcp, querydoc, argo-rollouts-agent)
      and mirror their images if/when needed — disabled in kind values today.

### Permissions note
If kagent pods hit permission errors on `/opt/kagent-data`, uncomment the
`chmod -R 777` block in `scripts/kind/deploy-kind.sh` (local dev only).
