# Monitoring platform (Prometheus, Alertmanager, Grafana)

The platform's metrics, alerting and dashboards: **kube-prometheus-stack**
(Prometheus Operator, Prometheus, Alertmanager, Grafana, kube-state-metrics,
node-exporter) delivered as the `<env>-monitoring` ApplicationSet from the
vendored upstream chart (`93.4.0`). Grafana is published at
`https://grafana.<host>` behind **Keycloak SSO** and keeps its state in an
**app-owned CloudNativePG database**. The same tier runs on kind, dev and prod;
on EKS it replaces Amazon Managed Prometheus (AMP) and Amazon Managed Grafana
(AMG).

> TL;DR of the decisions:
> - **One chart, two releases**: `prometheus-operator` (operator + CRDs +
>   admission webhook) in `monitoring-system`, `kube-prometheus-stack`
>   (everything else) in `monitoring` — the repo's `<product>-system` /
>   `<product>` namespace convention.
> - **Grafana SSO = native OIDC** (`auth.generic_oauth`), not oauth2-proxy:
>   Grafana speaks OIDC itself and maps Keycloak realm roles to its own roles
>   (`grafana-admin` → GrafanaAdmin, `grafana-editor` → Editor,
>   `grafana-viewer` → Viewer; no role → login denied), the same pattern as
>   Argo Workflows and OpenSearch Dashboards ([AUTH.md §3.8](../../infrastructure/AUTH.md#38-native-oidc-with-realm-roles--grafana)).
> - **Grafana is stateless**: users, dashboards, folders, alert rules/state and
>   sessions live in PostgreSQL (`grafana-db`, TLS `verify-full`). One replica
>   today; scaling out is a values change (unified alerting HA is already
>   configured).
> - **Self-managed instead of AMP/AMG in dev/prod**: same SSO, roles and
>   dashboards-as-code everywhere; AMG cannot do OIDC and bills per user. See
>   [terraform/TODO.md "Grafana: Amazon Managed Grafana vs self-managed"](../../infrastructure/terraform/TODO.md#grafana-amazon-managed-grafana-vs-self-managed).

## 1. Architecture

| Wave | Element | What |
| --- | --- | --- |
| -2 | prereq | namespaces `monitoring-system` + `monitoring`, Argo CD RBAC, storage (kind: `grafana-db` local PV; EKS: gp3 StorageClasses) |
| 0 | prometheus-operator | operator + 10 `monitoring.coreos.com` CRDs + PrometheusRule/AlertmanagerConfig admission webhook (TLS from cert-manager `platform-internal-ca`, CA injected — no certgen Jobs) |
| 0 | secrets | ExternalSecrets `grafana-oidc-client`, `grafana-admin-credentials` |
| 0 | keycloak-client | `KeycloakOIDCClient` `grafana` (STANDARD) + its secret, in `keycloak` |
| 0 | grafana-db | `cloudnative-pg-cluster` chart → Cluster `grafana-db` (1 instance, `hostssl` only) |
| 1 | kube-prometheus-stack | Prometheus, Alertmanager, Grafana, exporters, default rules + dashboards |
| 2 | servicemonitors | `ServiceMonitor` for tiers that sync before monitoring and so cannot ship their own (cert-manager) |
| 2 | networking | `HTTPRoute` `grafana.<host>` (+ http→https) and NetworkPolicies |

Cross-tier prerequisites: `postgres` (CNPG operator), `shared-infra` (ESO),
`cert-manager` (`platform-internal-ca`), `keycloak` (realm `platform`).

**Consumers.** Other tiers ship their own monitors and dashboards and depend on
this tier's CRDs: they carry `release: kube-prometheus-stack` (the Prometheus
selectors) and their NetworkPolicies admit scrapes from the `monitoring`
namespace. Today: Spark PodMonitors + dashboards, the Polaris ServiceMonitor +
dashboard, the Jaeger ServiceMonitors (Jaeger self-metrics + span RED metrics
`traces_span_metrics_*`) + `PrometheusRule` `jaeger` (all envs). The jaeger
tier also ships NetworkPolicy `prometheus-from-jaeger-query` into `monitoring`
so jaeger-query's Monitor tab can read Prometheus :9090 — the only non-`monitoring`
client of Prometheus ([platforms/jaeger](../jaeger/README.md)). Tiers that sync *before* monitoring (cert-manager) are
scraped by monitors this tier owns (`manifests/servicemonitors.yaml`).

**The tier is optional.** No other tier depends on it: their monitors render
only when the `monitoring.coreos.com` CRDs exist (the Polaris chart and the
`products/spark/monitoring/podmonitors` chart check
`.Capabilities.APIVersions`, which Argo CD fills from the cluster), and their
dashboard ConfigMaps are inert without Grafana. See §2 "Switching modes". The release name must therefore stay
`kube-prometheus-stack`.

### Grafana

| | Setting | Where |
| --- | --- | --- |
| Login | `auth.generic_oauth` (Keycloak, PKCE, `auto_login`), scopes `openid profile email microprofile-jwt` | `environments/<env>/monitoring/stack-values.yaml` |
| Roles | `role_attribute_path` on the `groups` claim (realm roles), `role_attribute_strict: true`, `allow_assign_grafana_admin: true`; re-synced on every login | same |
| Organizations | `org_mapping`: `grafana-*` → Main Org., `clickhouse-*` → organization `ClickHouse`, which the clickhouse tier's Job creates together with its data source ([platforms/clickhouse §11](../clickhouse/README.md#11-grafana)) | same |
| Plugins | the ClickHouse data source, copied in by an init container from a platform-built image. The first line to check when Grafana doesn't start after an upgrade: `plugin.json` states the Grafana versions it supports | same, [images/clickhouse](../../infrastructure/images/clickhouse/images.yaml) |
| Logout | `signout_redirect_url` → Keycloak end-session with `id_token_hint` (single sign-out) | same |
| Database | `postgres` on `grafana-db-rw.monitoring.svc`, `ssl_mode: verify-full` with the CNPG CA (`grafana-db-ca`, only `ca.crt` mounted); user/password from CNPG's `grafana-db-app` | same + `db-cluster-values.yaml` |
| Dashboards | sidecar loads ConfigMaps labelled `grafana_dashboard: "1"` from **all** namespaces | chart default (`searchNamespace: ALL`) |
| HA | `headlessService: true` + `unified_alerting.ha_peers` (gossip :9094). The first join at startup logs "failed to join cluster" until the pod is Ready, then settles | same |
| Break-glass | local `admin` (`grafana-admin-credentials`), form at `/login?disableAutoLogin=true`; basic auth on the API | ESO |

### Environment differences

| | kind | dev / prod |
| --- | --- | --- |
| Images | GHCR mirror | ECR mirror (`archistrate-<env>/...`) |
| Prometheus | 1 replica, 7d, emptyDir | HA pair (2 replicas, hard anti-affinity), gp3 PVCs (dev 15d/50Gi, prod 30d/100Gi), `cluster` external label |
| Alertmanager | 1 replica, default (null) receiver | 2 / 3 replicas, gp3, routes to the KMS-encrypted SNS topic `archistrate-<env>-alerts` (SigV4 via EKS Pod Identity role `archistrate-<env>-alertmanager`) |
| Grafana DB | 1 instance, local PV on `archistrate-worker` | 1 instance, gp3 (raise `instances` + `enablePDB` for HA) |
| Keycloak TLS | verified (Let's Encrypt gateway cert) | verified (CA-signed) |
| Secrets | `monitoring-local-vault` (seeded by `scripts/bootstrap/deploy-monitoring.sh`) | AWS SM `archistrate-<env>/monitoring` |
| Not scraped | etcd, controller-manager, scheduler, kube-proxy (bound to 127.0.0.1 on kind; EKS control plane is managed) | same |

Terraform (`enable_managed_prometheus = false`, `enable_managed_grafana =
false` in both env roots) removes the AMP workspace/scraper/rules, the AMG
workspace and the EKS kube-state-metrics / node-exporter add-ons (the chart
ships its own). The SNS topic and its KMS key stay.

## 2. Operations

- **Grant access**: add the user to `grafana-admins`, `grafana-editors` or
  `grafana-viewers` in Keycloak (kind: `platform-admin` is in
  `grafana-admins`). The role applies at the next login.
- **Add a dashboard**: commit the JSON as a ConfigMap labelled
  `grafana_dashboard: "1"` in the owning tier (e.g.
  `infrastructure/products/spark/monitoring`). UI-created dashboards live in
  `grafana-db` — on kind they do not survive a cluster recreate.
- **Scrape a workload**: ship a `ServiceMonitor`/`PodMonitor` with
  `release: kube-prometheus-stack` from the workload's tier, and admit the
  `monitoring` namespace in its NetworkPolicy.
- **Scale Grafana out**: raise `grafana.replicas` (state is in PostgreSQL;
  alerting HA gossip is already configured). Raise `grafana-db`
  `cluster.instances` (+ `enablePDB: true`) for database HA.
- **Prometheus / Alertmanager UIs** are not published (no SSO of their own):
  query through Grafana, or `kubectl -n monitoring port-forward
  svc/kube-prometheus-stack-prometheus 9090` / `svc/kube-prometheus-stack-alertmanager 9093`.
- **Break-glass**: kind `kubectl -n monitoring get secret monitoring-local-vault
  -o jsonpath='{.data.grafana-admin-password}' | base64 -d`; dev/prod AWS SM
  `archistrate-<env>/monitoring` key `grafana-admin-password`.
- **Fallback without Argo CD** (kind only): `kind/scripts/deploy-prometheus.sh`
  installs upstream defaults (no SSO, port-forward). Never run it next to this
  tier — same release name and namespace.
- **Upgrades**: bump `registry.yaml` + re-vendor, update
  `images/monitoring/images.yaml` and every env's values together, and review
  the CRD diff ([UPGRADING.md](../../infrastructure/UPGRADING.md)).

### Switching modes

| Mode | GitOps (`environments/<env>/bootstrap/values.yaml`) | Terraform (dev/prod env root) |
| --- | --- | --- |
| **In-cluster** (default) | `<env>-monitoring.yaml` in `applicationSets.include` | `enable_managed_prometheus = false`, `enable_managed_grafana = false` |
| **No monitoring** | remove `<env>-monitoring.yaml` from `include` (or add it to `exclude`) | both `false` |
| **AMP + AMG** (dev/prod, the previous setup) | remove `<env>-monitoring.yaml` from `include` | both `true` |

- **Turning the tier off** deletes its Applications, and Argo CD's cascading
  finalizer removes everything they own — Prometheus, Alertmanager, Grafana,
  `grafana-db` (its PV/EBS volume is `Retain`, so the data stays until you
  delete it) **and the `monitoring.coreos.com` CRDs**, which removes every
  ServiceMonitor/PodMonitor in the cluster. The Spark and Polaris charts then
  re-render without their monitors on the next refresh (Argo CD's API list no
  longer has the kinds), so those apps return to Synced/Healthy. On kind,
  `deploy-kind-argocd.sh` no longer installs any Prometheus, so a kind cluster
  without the tier has no metrics.
- **Back to AMP/AMG** needs nothing else in Git: the `observability` module is
  intact (only gated), the EKS kube-state-metrics / node-exporter add-ons come
  back with `enable_managed_prometheus`, and the Spark/Polaris/cert-manager pods
  still carry the `prometheus.io/*` annotations the AMP scraper reads. Then
  import `infrastructure/products/{spark,polaris}/monitoring/dashboards/*.json`
  into AMG and map Identity Center groups in `grafana_role_group_ids` (AMG has
  no Keycloak OIDC). AMP's Alertmanager publishes to the same SNS topic.
- **Both at once** is possible (the switches are independent) but scrapes
  twice — only as a short migration overlap.
- Switching **away** from AMP/AMG destroys their workspaces (metrics history
  included) on the next `terraform apply`.

## 3. Deferred / gaps

- **Database backups**: `grafana-db` has no Barman Cloud backup yet — a
  platform-wide TODO for every CNPG cluster (terraform/TODO.md §6).
- **Long-term metrics** (Thanos / VictoriaMetrics on S3) not deployed; local
  retention only.
- **Not yet scraped**: OpenSearch (needs a client-cert ServiceMonitor, see
  [platforms/opensearch](../opensearch/README.md)), Argo Workflows/Events
  (`serviceMonitor.enabled` can now be flipped), CNPG clusters
  (`cluster.monitoring.enabled`), Strimzi.
- EKS control-plane metrics (kube-controller-manager / scheduler via the EKS
  metrics API) are not collected.
- The `KeycloakOIDCClient` CRD has no post-logout-redirect field; the landing
  page is listed in `redirectUris` (Keycloak's default `+` rule).

## 4. Layout

```
infrastructure/
  registry.yaml                          kube-prometheus-stack chart pin
  charts/kube-prometheus-stack/          vendored chart (+ grafana, kube-state-metrics,
                                         node-exporter, crds subcharts)
  images/monitoring/images.yaml          8 mirrored images
  products/spark/monitoring/podmonitors/ Spark PodMonitors chart (renders only with the CRDs)
  environments/<env>/monitoring/         operator-values.yaml, stack-values.yaml,
                                         db-cluster-values.yaml, manifests/
  environments/<env>/applicationsets/<env>-monitoring.yaml
  environments/<env>/keycloak/manifests/realm-import.yaml   grafana-* roles + groups
  terraform/modules/observability/       enable_managed_prometheus / enable_managed_grafana
  terraform/modules/platform/main.tf     alertmanager Pod Identity role
scripts/bootstrap/deploy-monitoring.sh   kind vault seeder (OIDC client secret, admin password, /etc/hosts)
```
