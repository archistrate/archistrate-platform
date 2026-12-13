# AWS / EKS setup TODOs

Personal checklist for standing up `dev` / `prod` on AWS. The step-by-step runbook
is [environments/dev/README.md](../environments/dev/README.md); this file tracks
what is still **placeholder, unverified, or not built yet**.

## 1. AWS prerequisites (one-time, before any `terraform apply`)

### Accounts and identity

- [ ] AWS Organizations with separate **dev** and **prod** member accounts (management account
      holds billing only; no workloads).
- [ ] Root user of every account: MFA on, no access keys, contact/security emails set.
- [ ] Enable **IAM Identity Center** (Amazon Managed Grafana `AWS_SSO` auth needs it only if
      `enable_managed_grafana = true`; the default in-cluster Grafana signs in with Keycloak).
- [ ] Identity Center groups + permission sets: e.g. `PlatformAdmin`, `ReadOnly` (and, only with
      AMG, Grafana groups whose IDs go in `grafana_role_group_ids`; the in-cluster Grafana uses the
      Keycloak groups `grafana-admins` / `grafana-editors` / `grafana-viewers`).
- [ ] Human access via `aws configure sso` (no long-lived IAM user keys).
- [ ] Check org **SCPs** do not block the region or services used (EKS, EC2, IAM, ECR, S3, KMS,
      APS/Prometheus, Grafana, SNS, Secrets Manager, CloudWatch Logs).

### Cluster access (EKS access entries)

- [ ] Whoever runs the first `apply` becomes the only cluster admin
      (`bootstrap_cluster_creator_admin_permissions` defaults to true). If CI applies, humans
      can't `kubectl` in. Add `aws_eks_access_entry` + `AmazonEKSClusterAdminPolicy` association
      for the Identity Center `PlatformAdmin` role (and the CI role) in `modules/eks`.

### CI/CD (GitHub → AWS)

- [ ] IAM OIDC identity provider for `token.actions.githubusercontent.com` in each account.
- [ ] Terraform CI role trusting that provider (scoped to this repo + `main`/environments); set repo
      variable `AWS_TERRAFORM_ROLE_ARN`. It needs rights for EKS, EC2/VPC, IAM, ECR, S3, KMS, APS,
      Grafana, SNS, Logs, DynamoDB (state lock) and `sso:*` read/association calls used by AMG.
- [ ] Separate image-mirror CI role with ECR push to `archistrate-<env>/*` (for mirroring into ECR).
- [ ] GitHub Environments `dev` / `prod` with required reviewers (gates `terraform-apply.yml`).
- [ ] If the repo is private: an Argo CD repository credential (GitHub App or deploy key) stored in
      Secrets Manager, not Git.

### Terraform state and tooling

- [ ] Remote state: `terraform apply` in `global/remote-state`, uncomment `backend "s3"` in
      `environments/<env>/backend.tf`, `terraform init -migrate-state`.
- [ ] Commit a multi-platform provider lock file
      (`terraform providers lock -platform=linux_amd64 -platform=darwin_arm64`) and un-ignore it.
- [ ] Local tools: AWS CLI v2, Terraform (>= 1.6; upgrade the local 1.9.8), kubectl (within one minor
      of the cluster), helm, yq.

### Service quotas (request increases early — approval can take days)

- [ ] **EC2 On-Demand Standard vCPUs**: new accounts are often low. Need ≥ 24 (dev max 6× m6i.large)
      and ≥ 36 (prod max 9× m6i.xlarge), plus headroom for rolling node upgrades. The quota covers
      the memory-optimised OpenSearch group too (R family is "Standard"): + 6 vCPU dev (3× r6i.large),
      + 12–24 vCPU prod (3–6× r6i.xlarge).
- [ ] Confirm `r6i.large` / `r6i.xlarge` are offered in **all three AZs** of the region (the
      `opensearch` node group must have a node per AZ; EBS volumes are AZ-bound).
- [ ] **Elastic IPs** (default 5/region): dev uses 1 NAT EIP, prod 3.
- [ ] VPCs per region (5), NAT gateways per AZ (5) — fine unless other stacks share the account.
- [ ] AMP managed scrapers (10/region/account) — fine for one cluster per account (only with
      `enable_managed_prometheus = true`).

### DNS and TLS

- [ ] Register or choose the domain; create the Route53 public hosted zone(s) (e.g. `dev.<domain>`
      delegated from `<domain>`) and update NS records at the registrar.
- [ ] ACM certificates (DNS-validated) or a cert-manager ClusterIssuer for the gateway hostnames.

### Billing and governance

- [ ] AWS Budgets + Cost Anomaly Detection alerts per account (see cost notes below).
- [ ] Activate the `Project` / `Environment` **cost allocation tags** in the Billing console (tags
      are applied by Terraform but not reportable until activated).
- [ ] Org-level CloudTrail, GuardDuty (incl. EKS protection), AWS Config, and S3 account-level
      Block Public Access.
- [ ] Prod: consider a Business support plan.

### External accounts / secrets

- [ ] OpenAI API key (kagent) and any other third-party credentials, to be stored in
      Secrets Manager (`archistrate-<env>/kagent`).
- [ ] On-call destination (PagerDuty / Slack workspace for AWS Chatbot / email list) for the alert SNS topic.

## 2. Terraform inputs to fix before first `apply`

- [x] **`kubernetes_version`** in both env roots → `1.34` (the Apache Spark K8s Operator
      chart requires >= 1.34; 1.31 was past standard support — extended-support rate
      ~6× control-plane price). Clusters are not applied yet, so no stepped upgrade is
      needed; on a LIVE cluster EKS upgrades one minor at a time (1.31 → 1.32 → 1.33 → 1.34).
- [ ] Prod `public_access_cidrs = ["0.0.0.0/0"]` → admin/VPN CIDRs (or private-only endpoint).
- [ ] AWS Load Balancer Controller IAM policy (`modules/platform/main.tf`) → pinned upstream
      `iam_policy.json` for the chart version.
- [ ] ExternalDNS policy → scope `route53:ChangeResourceRecordSets` to the real hosted zone ARN.
- [ ] `grafana_role_group_ids` in each env root → Identity Center group IDs (ADMIN/EDITOR/VIEWER).
- [ ] Region (`us-east-1`) and CIDRs confirmed per env.

## 3. After `terraform apply`

- [ ] `aws eks update-kubeconfig --name archistrate-<env> --region us-east-1`
- [ ] Add-ons healthy: `aws eks list-addons --cluster-name archistrate-<env>`; `kubectl top nodes` works.
- [ ] Monitoring: Grafana login at `https://grafana.<domain>` (Keycloak), Prometheus targets up, a test
      alert reaches the SNS topic (Alertmanager Pod Identity). (With AMP on: `aws amp describe-scraper`.)
- [ ] Verify scrape targets in Grafana: `count by (job) (up)` — confirm `kube-state-metrics` (port 8080)
      and `node-exporter` (port 9100) jobs are `1`; fix ports in
      `modules/observability/templates/scrape-config.yaml.tftpl` if not.
- [ ] Grafana: add AMP workspace as a data source (AWS Data Sources → Amazon Managed Service for
      Prometheus); import Kubernetes dashboards (e.g. kube-prometheus mixin / Grafana.com 15757-15762).
- [ ] Subscribe on-call (PagerDuty / Slack via AWS Chatbot / email) to the `alerts_sns_topic_arn` output.
- [ ] Check AMP ingestion after 24h (CloudWatch `AWS/Usage` → `IngestionRate`) and trim series (see cost notes).

## 4. In-cluster prerequisites not yet delivered (IAM roles exist, workloads do not)

- [ ] Mirror images into ECR (`scripts/staging/mirror-images.sh` needs an ECR target).
- [ ] kgateway + Gateway API CRDs (EKS analog of `kind/scripts/deploy-kgateway.sh`).
- [ ] AWS Load Balancer Controller (SA `kube-system/aws-load-balancer-controller`).
- [ ] ExternalDNS (SA `external-dns/external-dns`) — or the EKS `external-dns` community add-on.
- [ ] Cluster Autoscaler (SA `kube-system/cluster-autoscaler`) — or replace with Karpenter.
- [ ] cert-manager / ACM certificates for the gateway TLS listeners.
- [ ] AWS Secrets Manager entries `archistrate-<env>/{keycloak,kafka,kagent,agentgateway,argo-workflows,opensearch}`
      (`opensearch`: `admin-password`, `kibanaserver-password`, `dashboards-oidc-client-secret`,
      `dashboards-cookie-password`, `llm-gateway-api-key`, `data-prepper-oidc-client-secret` — see
      environments/<env>/opensearch/manifests/external-secrets.yaml).
- [x] OpenSearch (phase 3) Terraform: `modules/eks` `node_groups[*].taints` + `ami_type` (pinned
      `AL2023_x86_64_STANDARD`, whose `/etc/sysctl.conf` already sets `vm.max_map_count=524288` — no
      launch-template user data needed); dedicated `opensearch` node group in both env roots
      (label `workload=opensearch`, taint `dedicated=opensearch:NO_SCHEDULE`); S3 bucket
      `<prefix>-opensearch-snapshots` (SSE-S3, BucketOwnerEnforced, TLS-only policy, public access
      blocked, abort-incomplete-MPU lifecycle) + `pod-identity-role` for SA `opensearch/opensearch`;
      ECR repos `opensearch`, `opensearch-dashboards`, `opensearch-operator`, `opensearch-mcp-server`,
      `busybox`, `python`, `data-prepper`, `cert-manager-{controller,webhook,cainjector,startupapicheck,acmesolver}`,
      `trust-manager`; outputs `cluster_oidc_issuer_url`, `opensearch_snapshots_bucket`.
- [ ] OpenSearch on the first EKS run: confirm `repository-s3` picks up the Pod Identity credentials
      (`POST _snapshot/platform-s3/_verify`; fallback IRSA — see platforms/opensearch/README.md §7),
      paste `terraform output cluster_oidc_issuer_url` into
      `environments/<env>/opensearch/manifests/security/securityconfig.yaml`, push the platform-BUILT
      `opensearch` / `opensearch-mcp-server` images (not the upstream tags) to ECR.
- [ ] Cluster Autoscaler + the multi-AZ `opensearch` node group: scaling a single ASG across AZs can
      pick the wrong AZ for an AZ-bound EBS volume. Keep `min_size` = 3 (one node per AZ) or split the
      group per AZ (`balance-similar-node-groups`) before enabling scale-up for it.
- [ ] Argo CD OIDC client secret seeded into `argocd-secret`, then `scripts/bootstrap/deploy-argo-cd.sh <env>`.

## 5. GitOps placeholders (`infrastructure/environments/{dev,prod}`)

- [ ] ECR account id `111122223333` → real account id (22 files in dev, same in prod).
- [ ] EKS OIDC issuer id `EXAMPLED539D4633E53DE1B71EXAMPLE` → `terraform output cluster_oidc_issuer_url`
      in `environments/<env>/opensearch/manifests/security/securityconfig.yaml`.
- [ ] OpenSearch node metrics: not scraped yet. The in-cluster Prometheus now exists (monitoring
      tier); what remains is a ServiceMonitor with a client cert (platforms/opensearch §7).
- [ ] `*.dev.example.com` / `*.example.com` hostnames → real domain.
- [ ] Seed AWS SM `archistrate-<env>/monitoring` (`grafana-oidc-client-secret`, `grafana-admin-password`)
      and route `grafana.<domain>` (gateway cert + Route53).
- [ ] Argo Workflows / Argo Events `ServiceMonitor`s are **off** in dev/prod (and kind). Turning one
      on (`controller.metrics.serviceMonitor.enabled` in `argo-events-values.yaml`,
      `controller.serviceMonitor.enabled` in `argo-workflows-values.yaml`) **requires Prometheus**:
      the Prometheus Operator CRDs (`monitoring.coreos.com`) must exist or the Argo CD sync fails
      ("failed to discover server resources for group version monitoring.coreos.com/v1"). The
      monitoring tier now installs them in every env, so these can be flipped on (add
      `release: kube-prometheus-stack` to their labels).

## 6. Terraform still to build

Already present: VPC (`modules/vpc`), EKS (incl. node-group taints), ECR (`modules/ecr`), Pod
Identity roles, S3 buckets for Argo Workflows artifacts and OpenSearch snapshots, AMP/AMG.

- [ ] **Route53** hosted zone(s) + **ACM** certificates (DNS-validated) for the gateway hostnames.
- [ ] **S3** buckets: CloudNativePG backups (Barman → S3 + Pod Identity role), Velero cluster backups,
      access logs. Add versioning + lifecycle rules to the Argo Workflows artifact bucket.
- [ ] **ECS** — decide the use case (if this meant **ECR**, it already exists in `modules/ecr`).
- [ ] **VPC endpoints** (S3 gateway, ECR api/dkr, STS, Secrets Manager, APS) — cuts NAT data cost.
- [ ] **KMS** CMK for EKS secrets envelope encryption (`encryption_config` on the cluster).
- [ ] EKS control-plane logging (`enabled_cluster_log_types`) → CloudWatch.
- [ ] Optional: Karpenter (node provisioning), WAF on the public ALB/NLB.
- [ ] Optional: Grafana dashboards/data sources as code via the `grafana` Terraform provider.
- [ ] Optional: expose `scrape_interval` through `modules/platform` (e.g. `60s` in dev to halve AMP cost).

## Cost notes (approximate, us-east-1 — verify on the AWS pricing pages)

| Item | Pricing model | Rough monthly |
| --- | --- | --- |
| EKS control plane | $0.10/hr (standard support), ~$0.60/hr (extended support) | ~$73 (or ~$438 extended) |
| metrics-server, kube-state-metrics, node-exporter | free add-ons; use node CPU/memory only | ~$0 |
| AMP ingestion | ~$0.90 per 10M samples (first 2B), ~$0.35 per 10M after | **largest observability cost** |
| AMP storage / query | ~$0.03/GB-month; ~$0.10 per 1B samples queried | small |
| AMP managed scraper | ~$0.04/collector-hour + per-sample collection fee | ~$30+ |
| Amazon Managed Grafana | ~$9 per active editor/admin, ~$5 per active viewer, per month | users × rate |
| KMS key, SNS, CloudWatch logs | $1/key; pennies | ~$1–5 |

AMP ingestion estimate: active series × samples/min × 43,200 min. At 30s scrape, 100k series ≈ 8.6B
samples/month ≈ **~$400/month per env**. Biggest levers: drop unused high-cardinality metrics
(apiserver histogram buckets, cAdvisor per-container series) via `metric_relabel_configs`, and a 60s
interval in dev. If dev cost matters more than parity, an in-cluster Prometheus/Grafana via Argo CD
costs only node CPU/memory + EBS.

### Option 2: Drop Managed Prometheus entirely (saves ~$430+/mo per env)

- [x] Decide: keep AMP, or switch to self-managed — **self-managed in dev and prod** (Terraform
      `enable_managed_prometheus = false` in both env roots; set it back to `true` to restore AMP).

For a small cluster tracking 100k metrics, paying ~$400/month just for ingestion is highly
inefficient. AMP can be eliminated entirely
([cubeapm review](https://cubeapm.com/blog/amazon-managed-service-prometheus-pricing-review/)).

- **Architecture:** a fully self-managed, open-source **Prometheus Operator** stack
  (`kube-prometheus-stack`) inside EKS. Store metrics on Amazon EBS volumes, or add open-source
  long-term storage — **VictoriaMetrics** or **Thanos** — backed by a cheap S3 bucket
  ([VictoriaMetrics](https://victoriametrics.com/blog/managed-prometheus-pricing/),
  [cubeapm](https://cubeapm.com/blog/amazon-managed-service-prometheus-pricing-review/)).
- **Cost impact:** ingestion fee drops from **$400+ to $0**. Trade-off: a few dollars of EBS/S3, node
  CPU/memory for Prometheus (plan several GiB RAM per ~100k active series), and operating it yourself
  (upgrades, HA, retention, backups).
- **Implementation in this repo:**
  - [x] Deliver `kube-prometheus-stack` (+ Grafana, Alertmanager) as a GitOps product via Argo CD —
        the `monitoring` tier ([platforms/monitoring](../../platforms/monitoring/README.md)).
  - [x] metrics-server stays an EKS add-on; the kube-state-metrics / node-exporter add-ons are only
        installed with AMP (`eks-addons` `install_prometheus_exporters`) — the chart ships its own.
  - [x] Gate `module "observability"`: `enable_managed_prometheus` / `enable_managed_grafana`
        (the SNS alert topic + KMS key always stay; Alertmanager publishes via Pod Identity).
  - [ ] If Thanos/VictoriaMetrics: Terraform an S3 bucket + Pod Identity role for the sidecar/store.
  - [x] Grafana SSO via the existing Keycloak (OIDC client `grafana` owned by the product).
  - [ ] Bonus: `ServiceMonitor`/`PodMonitor` CRs (Strimzi, CNPG, Argo) work again — flip the
        Argo Workflows/Events `serviceMonitor.enabled` values on (see section 5). Spark and Polaris
        monitors already ship in every env.

#### Grafana: Amazon Managed Grafana vs self-managed

**Which is standard:** AMG is the usual choice for AWS-native teams that use IAM Identity Center.
With Keycloak as your identity provider and Prometheus in the cluster, the usual pattern is
self-managed Grafana deployed through GitOps. That gives the same SSO, role mapping and
dashboards-as-code in kind, dev and prod. The cost is that you run it yourself: upgrades, plus
database backups through CloudNativePG to S3.

Why that applies here:

- **Auth fit:** AMG supports only `AWS_SSO` (IAM Identity Center) and `SAML`
  (`grafana_authentication_providers` in `modules/observability`), not OIDC. Keycloak would be a
  separate SAML integration that exists only in dev/prod, while every other platform UI uses
  Keycloak OIDC.
- **Cost:** AMG bills per active user, per workspace, per month (see the cost table above), with a
  one-editor minimum per workspace. Self-managed Grafana OSS has no licence fee; it costs node
  CPU/memory plus a small CloudNativePG database.
- **Reachability:** with Prometheus in the cluster, AMG would also need a VPC connection to query it.

- [x] Decision: self-managed Grafana (Keycloak OIDC, own CloudNativePG database) in every env; the
      AMG workspace is gated off (`enable_managed_grafana = false` in both env roots).
- [ ] CloudNativePG backups (Barman Cloud → S3 + Pod Identity) for `grafana-db`, together with the
      other CNPG clusters (section 6).
