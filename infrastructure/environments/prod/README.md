# prod environment (EKS) — deployment runbook

The `prod` environment is the **EKS/cloud** sibling of `kind`. It deploys the same
product set via the same ApplicationSet GitOps pipeline, but swaps kind's local
fakes for AWS-native, enterprise patterns. **kind is untouched** — this doc and
tree only concern prod (and, by extension, prod).

## What's here (parity with kind)

Every real kind product is present (kind-only test helpers `mock-oauth` and
`deprecated` are intentionally omitted):

```
environments/prod/
├── applicationsets/      prod-{shared-infra,cert-manager,postgres,keycloak,kafka,substrate,kagent,agentgateway,argo-workflows,opensearch,polaris,spark,clickhouse}.yaml
├── bootstrap/values.yaml Argo CD overlay (HA, Keycloak SSO, ECR image, *.example.com)
├── external-secrets/     ESO operator + shared AWS Secrets Manager ClusterSecretStore
├── cert-manager/         cert-manager + trust-manager + platform internal CA (HA)
├── postgres/             CloudNativePG operator (cluster-wide)
├── keycloak/             operator + dedicated CNPG DB + realm (two-project split)
├── kafka/                Strimzi operator + KRaft cluster (OAuth + in-cluster `internal` listener)
├── kagent/               kagent 1.0: controller + UI + oauth2-proxy + dedicated CNPG DB (+ db-setup Job) + Harness/WorkerPool
├── substrate/            Agent Substrate: control plane + atelet + pod-cert signer + bootstrap Job + CNPG DB; snapshots in S3 (Pod Identity)
├── agentgateway/         East/West AI gateway + Keycloak JWT policy + OpenAI LLM egress
├── argo-workflows/       Workflows + Events + dedicated CNPG archive DB
├── polaris/              Iceberg REST catalog (Polaris) + dedicated CNPG DB, bootstrap/config Jobs
├── spark/                Spark operator + History Server (SSO) + Spark Connect + Argo spark-submit
├── clickhouse/           ClickHouse operator (alpha), the shared cluster, backups to S3, Grafana organization
└── opensearch/           operator + shared cluster (3 managers + 3 data nodes) + Dashboards,
                          config Job, MCP server, Data Prepper, S3 snapshots
```

## How prod differs from kind

| Concern | kind | prod (EKS) |
| --- | --- | --- |
| Secrets backend | kubernetes-provider `SecretStore` over an in-cluster mock vault (seeded by scripts) | **AWS Secrets Manager** via a shared `aws-secrets-manager` **ClusterSecretStore** (EKS Pod Identity) |
| Storage | static local-path PVs pinned to workers | **gp3** EBS, dynamically provisioned (Retain for roots of trust) |
| Image registry | GHCR mirror (`ghcr.io/archistrate/images/...`) | **ECR** (`<account>.dkr.ecr.us-east-1.amazonaws.com/archistrate-prod/...`) |
| Image pull auth | kubelet `config.json` | node IAM role (`AmazonEC2ContainerRegistryReadOnly`) |
| Hostnames | `*.kind.archistrate.dev` (Cloudflare DNS only → LAN IP, or `/etc/hosts`) | `*.example.com` (Route53 + ACM/CA-signed TLS) |
| Argo CD OIDC | Let's Encrypt cert, verified | CA-signed cert, no skip-verify |
| Argo Workflows SSO | local dev client secret, Let's Encrypt cert verified | client secret from AWS SM via ESO, CA-signed cert |
| Argo Workflows artifacts | none | **S3** (`archistrate-prod-argo-workflows-artifacts`) via EKS Pod Identity |
| OpenSearch placement | one node per kind worker | dedicated tainted node group `opensearch` (Terraform), 3 dedicated cluster managers + 3 data nodes across 3 AZs, zone awareness |
| OpenSearch snapshots | none | **S3** (`archistrate-prod-opensearch-snapshots`) via EKS Pod Identity + SM policy (every 6h, 30d) |
| ClickHouse backups | **S3** stand-in (RustFS), daily | **S3** (`archistrate-prod-clickhouse-backups`, versioned) via EKS Pod Identity, daily, 5 weekly chains |
| ClickHouse → lake | static key of RustFS user `clickhouse-lake`; Iceberg with credentials vended by Polaris | role `archistrate-prod-clickhouse-lake`, assumed by the servers; Iceberg the same |
| OpenSearch ServiceAccount-JWT issuer | in-cluster API server (+ anonymous JWKS binding) | the public **EKS OIDC issuer** (placeholder id — see below) |
| Platform PKI (cert-manager) | 1 replica each | 2 replicas + PDBs |

Because ESO uses one **ClusterSecretStore**, prod drops all the per-namespace
`SecretStore`/`ServiceAccount`/reader-`Role` plumbing kind needs — each
`ExternalSecret` references the cluster store directly.

## Prerequisites (before `deploy-argo-cd.sh prod`)

1. **Provision the substrate** (see [`terraform/README.md`](../../terraform/README.md)):
   ```bash
   cd infrastructure/terraform/environments/prod
   terraform init && terraform apply
   aws eks update-kubeconfig --name archistrate-prod --region us-east-1
   ```
2. **Mirror images into ECR** — push every tag the prod values reference into the
   ECR repos Terraform created (`archistrate-prod/<image>`). (A dev/prod analog of
   `scripts/staging/mirror-images.sh`; wire an ECR target before go-live.)
   Also mirror Agent Substrate's sandbox assets (gVisor) into the S3 assets
   bucket — `scripts/staging/mirror-substrate-assets.sh prod` — before the
   substrate tier syncs (atelet has no internet fallback for `s3://` assets).
3. **Install kgateway + the Kubernetes Gateway API CRDs** out-of-band (the prod
   analog of `kind/scripts/deploy-kgateway.sh`), plus the AWS Load Balancer
   Controller / ExternalDNS so the `archistrate-gateway` gets a real LB + DNS.
4. **Create the AWS Secrets Manager secrets** ESO reads (JSON documents). These
   are the prod replacement for kind's mock vault — **never commit their values**:

   | Secret name | JSON keys |
   | --- | --- |
   | `archistrate-prod/keycloak` | `db-username`, `db-password`, `db-superuser-username`, `db-superuser-password`, `admin-username`, `admin-password`, `operator-client-id`, `operator-client-secret` |
   | `archistrate-prod/kafka` | `client-secret` |
   | `archistrate-prod/kagent` | `OPENAI_API_KEY` (also injected by agentgateway's OpenAI LLM egress), `oidc-client-secret` (the `kagent` UI SSO client), `oidc-cookie-secret`, `KAGENT_DB_OWNER_PASSWORD` + `KAGENT_DB_READWRITE_PASSWORD` (kagent 1.0 DB logins; `openssl rand -hex 32`) |
   | `archistrate-prod/substrate` | `SUBSTRATE_DB_OWNER_PASSWORD`, `SUBSTRATE_DB_READWRITE_PASSWORD` (`openssl rand -hex 32`; hex keeps the connection URLs valid). Substrate's CA pools / JWT keys are generated in-cluster, and its S3 bucket uses Pod Identity — nothing else to store |
   | `archistrate-prod/agentgateway` | `client-secret`, `ui-oidc-client-secret` (UI SSO — feeds both the `agentgateway-ui` Keycloak client and the oauth2-proxy), `ui-cookie-secret` (16/24/32 bytes) |
   | `archistrate-prod/argo-workflows` | `oidc-client-secret` (Argo Workflows UI SSO — feeds both the Keycloak client and `argo-server-sso`), `webhook-token` (bearer token for the public Argo Events webhook) |
   | `archistrate-prod/opensearch` | `admin-password`, `kibanaserver-password` (security-plugin policy: upper, lower, digit, special, ≥ 8), `dashboards-oidc-client-secret`, `dashboards-cookie-password` (≥ 32 chars), `llm-gateway-api-key` (OpenSearch → agentgateway LLM egress), `data-prepper-oidc-client-secret` (Data Prepper's Kafka SASL/PLAIN password = its Keycloak client secret) |
   | `archistrate-prod/polaris` | `root-client-secret` (Polaris root principal, realm POLARIS), `token-broker-private.pem` + `token-broker-public.pem` (RSA pair signing Polaris tokens — PEM with newlines; generate with `openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048`) |
   | `archistrate-prod/spark` | `spark-oidc-client-secret` (Keycloak `spark` client = Polaris credential + Kafka SASL password), `spark-history-oidc-client-secret`, `spark-history-cookie-secret` (16/24/32 bytes) |
   | `archistrate-prod/jaeger` | `oidc-client-secret` (Keycloak `jaeger` client — feeds both the client and `jaeger-oauth2-proxy`), `cookie-secret` (oauth2-proxy, 16/24/32 bytes) |
   | `archistrate-prod/agentregistry` | `oidc-client-secret` (Keycloak `agentregistry` client — feeds both the client and `agentregistry-oauth2-proxy`), `cookie-secret` (oauth2-proxy, 16/24/32 bytes) |

   Example:
   ```bash
   aws secretsmanager create-secret --name archistrate-prod/kagent \
     --secret-string '{"OPENAI_API_KEY":"sk-...","oidc-client-secret":"...","oidc-cookie-secret":"..."}'
   ```
5. **Argo CD OIDC client secret** — seed `oidc.keycloak.clientSecret` into
   `argocd-secret` at bootstrap (from `archistrate-prod/keycloak` or a dedicated entry),
   matching the `argocd` client in `keycloak/manifests/realm-import.yaml`. The
   placeholder in `bootstrap/values.yaml` must be replaced for real SSO.
6. **Argo Workflows SSO + artifacts.** The UI logs in via the product-owned
   `argo-workflows` Keycloak client (`argo-workflows/manifests/keycloak-client.yaml`)
   at `https://workflows.example.com/argo-workflows`; admins need the
   `argo-workflows-admin` realm role (group `argo-workflows-admins`, created by
   the realm import — add it by hand if the realm already existed, see
   [platforms/argo-workflows/README.md](../../../platforms/argo-workflows/README.md#sso-keycloak-oidc)).
   Artifacts go to the S3 bucket `archistrate-prod-argo-workflows-artifacts`, created
   by Terraform together with the Pod Identity roles for the `argo-workflows`
   (read/write) and `argo-workflows-server` (read) ServiceAccounts.
7. **OpenSearch on EKS.** Terraform creates the dedicated `opensearch` node group
   (label `workload=opensearch`, taint `dedicated=opensearch:NoSchedule`, AL2023 ⇒
   `vm.max_map_count=524288`), the snapshot bucket `archistrate-prod-opensearch-snapshots`
   and its Pod Identity role for `opensearch/opensearch`. Replace the EKS OIDC
   placeholder `EXAMPLED539D4633E53DE1B71EXAMPLE` in
   `opensearch/manifests/security/securityconfig.yaml` with
   `terraform output cluster_oidc_issuer_url`. kagent agents reach the
   OpenSearch MCP routes with their own Substrate Actor JWTs (no Keycloak
   service-account grant). Tier sync order doesn't matter: OpenSearch fetches
   substrate's keys lazily through agentgateway.
   Details:
   [platforms/opensearch/README.md §11](../../../platforms/opensearch/README.md#11-deploy-dev--prod-on-eks).
8. **Argo Events webhook security.** `https://events.example.com/trigger` is
   publicly reachable; the `webhook` EventSource rejects requests without
   `Authorization: Bearer <webhook-token>`. Generate a strong random token
   (`openssl rand -hex 32`), store it only in `archistrate-prod/argo-workflows`, share
   it only with callers that must trigger workflows, and rotate it if leaked.
   Without the key the EventSource stays unhealthy and networking never syncs. See
   [platforms/argo-workflows/README.md](../../../platforms/argo-workflows/README.md#webhook-eventsource--security).

## Deploy

```bash
scripts/bootstrap/deploy-argo-cd.sh prod
```

This installs Argo CD via the bootstrap chart (overlay
`environments/prod/bootstrap/values.yaml`) and hands over to the static
ApplicationSets. From there it is pure GitOps — `git push` + sync. Toggle a
product with `applicationSets.include` in the bootstrap overlay; branch-test with
`ARGOCD_TARGET_REVISION=<branch>` exactly as on kind (see
[`UPGRADING.md`](../../UPGRADING.md)).

## Still placeholder (wire before go-live)

- **Agent Substrate / kagent 1.0**: the bucket names (TBD,
  [platforms/substrate/TODO.md](../../../platforms/substrate/TODO.md)) — assets
  `archistrate-prod-substrate-assets` in `substrate/substrate-values.yaml`
  (`gvisorAssets.baseURL`) ← Terraform output `substrate_assets_bucket`, and the
  snapshot bucket `archistrate-prod-substrate-snapshots` in `substrate/substrate-values.yaml` (`ateApi.snapshotLocation`) and
  `kagent/manifests/runtime/harness.yaml` (`snapshotPolicy.location`) ← Terraform
  output `substrate_snapshots_bucket` (Pod Identity roles `substrate_api` /
  `substrate_atelet` are associated automatically). The cluster must run
  Kubernetes **>= 1.37** (Terraform `kubernetes_version`; upgrade one minor at a
  time). The substrate tier must be Healthy before kagent's controller starts.
  After the first sync of the Keycloak clients run
  `scripts/bootstrap/sync-keycloak-realm.sh prod` (enables the `substrate`
  device grant), then grant operators substrate access as the break-glass
  `ate-system/substrate-admin` (platforms/substrate/README.md §4).

- **Spark/Polaris**: `storageConfigInfo.roleArn` in `polaris/manifests/config/files/polaris.json`
  ← Terraform output `polaris_catalog_role_arn`; bucket `archistrate-prod-spark-lakehouse`
  in `spark/manifests/argo-workflows/defaults.json`, `history-server.yaml`,
  `spark-connect/server.yaml` and `polaris.json` ← output `spark_lakehouse_bucket`.
  After the first sync of the Keycloak clients run
  `scripts/bootstrap/sync-keycloak-realm.sh prod` (grants `spark` its Polaris role,
  enables the `spark-connect` device grant). Their dashboards and monitors ship
  with each tier (wave-4 `monitoring` elements) into the in-cluster Grafana.

- **Monitoring** ([platforms/monitoring](../../../platforms/monitoring/README.md)):
  seed AWS SM `archistrate-prod/monitoring` (`grafana-oidc-client-secret`,
  `grafana-admin-password`), route `grafana.example.com`, and keep Terraform
  `enable_managed_prometheus` / `enable_managed_grafana` = `false` (the
  in-cluster stack replaces AMP/AMG; Alertmanager publishes to the SNS topic via
  the `archistrate-prod-alertmanager` Pod Identity role). After the first sync of
  the Keycloak client run `scripts/bootstrap/sync-keycloak-realm.sh prod` on an
  existing realm (grafana-* roles/groups).

- **Jaeger** ([platforms/jaeger](../../../platforms/jaeger/README.md)): seed AWS
  SM `archistrate-prod/jaeger`, route `jaeger.example.com` (listener certificate +
  Route53), mirror `jaeger:2.23.0` into ECR (Terraform creates the repo), and
  keep `prod-opensearch.yaml` + `prod-cert-manager.yaml` in the include list (traces
  are stored in the shared OpenSearch with mTLS identities; the collector exits
  if OpenSearch is unreachable). Run `scripts/bootstrap/sync-keycloak-realm.sh
  prod` on an existing realm (`jaeger-viewer` / `jaeger-users`). Sampling is 10%
  at the trace roots (kgateway, agentgateway, substrate); retention 14 days (ISM
  `platform-jaeger-retention`).

- **Agent Registry** ([platforms/agentregistry](../../../platforms/agentregistry/README.md)):
  seed AWS SM `archistrate-prod/agentregistry`, route `agentregistry.example.com`
  (listener certificate + Route53), mirror `agentregistry-server:v0.4.0` into
  ECR (Terraform creates the repo), and keep `prod-agentgateway.yaml` in the
  include list (the UI's `/v0` API calls are served through agentgateway). Run
  `scripts/bootstrap/sync-keycloak-realm.sh prod` on an existing realm
  (`agentregistry-user`/`-publisher`, `agentregistry-users`/`-admins`, and the
  `agentregistry-cli` device grant). No backups are configured for
  `agentregistry-db` yet (same as the other dev/prod CNPG databases).

- `*.example.com` → your real domain; the ECR account id `111122223333` →
  your account; `us-east-1` → your region (also `s3.client.default.region` in
  `opensearch/cluster-values.yaml`).
- The EKS OIDC issuer id in `opensearch/manifests/security/securityconfig.yaml`.
- **OpenSearch metrics are not scraped**: its REST port needs authentication; the
  in-cluster Prometheus exists now, a client-cert ServiceMonitor is still to do
  (see [platforms/opensearch/README.md §2](../../../platforms/opensearch/README.md)).
  cert-manager's metrics are scraped by the monitoring tier's ServiceMonitor.
- AWS LB Controller IAM policy → the pinned upstream `iam_policy.json`.
- ESO secret values, ACM/CA certificates, Route53 hosted zone.
- **Argo Workflows / Argo Events `ServiceMonitor`s are off** (`controller.metrics.serviceMonitor.enabled`
  in `argo-workflows/argo-events-values.yaml`; `controller.serviceMonitor.enabled` in
  `argo-workflows-values.yaml`). The Prometheus Operator CRDs now come from the monitoring
  tier, so they can be turned on (label them `release: kube-prometheus-stack`). See
  [terraform/TODO.md](../../terraform/TODO.md).
