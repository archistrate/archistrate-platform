# kagent — status

kagent is onboarded as a GitOps product for **kind**. Argo CD reconciles it via
the **app-of-applicationsets** tree: the self-managed `kind-applicationsets`
root renders the static `applicationsets/kind-kagent.yaml` ApplicationSet, whose
`list` generator + `templatePatch` render the component Applications below (it is
NOT delivered by the legacy app-of-apps).

Components (from `applicationsets/kind-kagent.yaml`):

- `kind-kagent-prereq` (wave -2) — `kagent-system` + `kagent` namespaces and the
  Argo CD controller RBAC (`manifests/prereq/`). The RBAC grants the app
  controller full namespaced access in both, which also covers the
  CloudNativePG `Cluster` CR and its generated resources below.

**Namespace split** (control plane vs. workloads): `kagent-system` holds the
control-plane resources — controller, UI, kagent-tools, kmcp, the **database**,
and the **oauth2-proxy**; `kagent` is reserved for **workloads** — agents, MCP
servers, and the ModelConfig/prompt CRs they consume. Keeping the DB and
oauth2-proxy in `kagent-system` colocates them with the controller/UI that mount
their Secret/ConfigMap (cross-namespace mounts are not possible).
- `kind-kagent-crds` (wave 0) — kagent.dev + kmcp/substrate CRDs.
- `kind-kagent-storage` (wave 0) — `kagent-local-path` StorageClass + PV
  (host dir `<LOCAL_MOUNT>/kagent` → node `/opt/kagent-data` via
  `kind/kind-config.yaml` extraMounts).
- `kind-kagent-secrets` / `-modelconfig` / `-builtin-prompts` / pull secrets
  (wave 0) — ESO wiring for `kagent-openai`, ModelConfig, prompts, GHCR pull
  secrets.
- `kind-kagent-db` (wave 1) — dedicated **CloudNativePG** cluster `kagent-db`
  (`db-cluster-values.yaml`), **2 HA replicas** (1 primary + 1 reader) in the
  `kagent-system` namespace, using the shared CNPG operator (from `kind-postgres`).
  CNPG generates the `kagent-db-app` Secret (username/password/**uri**).
- `kind-kagent-controller` (wave 2) — controller, UI, kmcp, kagent-tools,
  oauth2-proxy (wave 2 so it starts only after the DB is Healthy). Images come
  from the GHCR mirror tracked in `infrastructure/images/kagent/images.yaml`.
- `kind-kagent-networking` (wave 2) — `kagent-route` HTTPRoute (in `kagent-system`)
  exposing the bundled oauth2-proxy (SSO) at `https://kagent.local` via kgateway.

## Database (external CloudNativePG, not bundled)

The chart's dev-only **bundled** PostgreSQL is **disabled** in `values.yaml`
(`database.postgres.bundled.enabled: false`, section retained for reference).
The controller instead points at the `kagent-db` CNPG cluster: it reads the
connection URI from the CNPG-generated `kagent-db-app` Secret, mounted read-only
at `/etc/kagent/db/uri` via `controller.volumes`/`volumeMounts`, and consumed
through `database.postgres.urlFile` (`POSTGRES_DATABASE_URL_FILE`).

## SSO (Keycloak OIDC via bundled oauth2-proxy)

The bundled `oauth2-proxy` subchart is enabled in `values.yaml` and fronts the
UI, authenticating against the shared Keycloak `platform` realm (issuer
`https://iam.local/realms/platform`, same as Argo CD). The controller runs in
`trusted-proxy` mode and trusts the JWT oauth2-proxy sets on the Authorization
header. kagent **owns its own** confidential `kagent` client: a
`KeycloakOIDCClient` CR delivered by the kagent tier
(`manifests/keycloak-client.yaml`, wave 0, into the `keycloak` namespace) — not
embedded in the keycloak realm import. Its secret must match
`oauth2-proxy.config.clientSecret`.

Reach the UI at `https://kagent.local` — add `127.0.0.1  kagent.local` to
`/etc/hosts`. The OIDC client secret and oauth2-proxy cookie secret are
generated once into the kagent vault (`kagent-local-vault`) and materialised by
ESO into both `kagent-oauth2-proxy` (kagent-system) and `kagent-oidc-client`
(keycloak) — one source of truth, no secrets in Git. Point the SecretStore at a
real vault for dev/prod.

Bootstrap prerequisites (namespace, Argo CD RBAC, pull secret) are applied by
`scripts/bootstrap/deploy-kagent.sh` (invoked from `kind/scripts/deploy-kind.sh`).
For kind, export `OPENAI_API_KEY` before running the bootstrap script; it seeds
the local backing Secret (and generates the OIDC client/cookie secrets), and the
wave-0 ExternalSecrets materialize `kagent-openai`, `kagent-oauth2-proxy`, and
`kagent-oidc-client`.

## Follow-ups (optional)

- [ ] Onboard dev/prod: populate `environments/{dev,prod}/kagent/values.yaml`
      (currently placeholders) and add `{dev,prod}-kagent-*.yaml` ApplicationSets
      + AppProject destinations, then mirror images for those environments.
- [x] Enable the optional demo tools (grafana-mcp, querydoc, argo-rollouts-agent)
      and mirror their images — all three are `enabled: true` in kind values;
      grafana-mcp/querydoc images are mirrored (`images/kagent/images.yaml`) with
      pull secrets, and argo-rollouts-agent runs on the mirrored `golang-adk`.
- [x] Harden the kagent DB with a dedicated static Retain StorageClass + PVs
      (mirror keycloak's `manifests/storage.yaml`) so it survives `kind delete`
      — `manifests/storage.yaml` ships the `kagent-db-local-path` Retain
      StorageClass + two static PVs pinned to worker2/worker3 (wired via the
      `kind-kagent-storage` ApplicationSet component and `/opt/kagent-db-data`
      bind-mounts in `kind-config.yaml`).
- [ ] Point the ESO SecretStore at a real vault (Azure Key Vault / AWS SM) for
      dev/prod; the mock `kagent-local-vault` is local-only.

### Permissions note
If kagent pods hit permission errors on `/opt/kagent-data`, uncomment the
`chmod -R 777` block in `kind/scripts/deploy-kind.sh` (local dev only).
