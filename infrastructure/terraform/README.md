# Terraform — EKS platform provisioning (dev / prod)

Canonical, enterprise-style Terraform that provisions the **AWS substrate** the
GitOps tree (Argo CD + ApplicationSets) is deployed onto. Terraform owns
everything Argo CD **cannot** create for itself: the VPC, the EKS cluster and
node groups, the baseline managed addons, the ECR mirror repositories, the
**EKS Pod Identity** IAM roles that in-cluster workloads assume, and the alert
SNS topic (plus, optionally, the **AWS-managed observability stack** — AMP +
AMG — which is off by default in favour of the in-cluster `monitoring` tier).

> **Division of responsibility.** Terraform = cloud substrate (VPC, EKS, IAM,
> ECR, the alert SNS topic, optional AMP/AMG). Argo CD = everything *inside* the cluster (operators, workloads, CRs),
> delivered by the static ApplicationSets under
> [`environments/<env>/applicationsets/`](../environments). The handover point is
> the bootstrap chart ([`infrastructure/bootstrap`](../bootstrap)), installed by
> `scripts/bootstrap/deploy-argo-cd.sh` once the cluster exists.
>
> **kind is unaffected.** This tree is only for cloud environments (dev/prod on
> EKS). kind keeps its existing local flow (`kind/scripts/*`).
>
> Outstanding setup work and placeholders are tracked in [TODO.md](TODO.md).

## Layout

```
infrastructure/terraform/
├── modules/
│   ├── vpc/                 # VPC, public/private subnets, IGW, NAT, EKS subnet tags
│   ├── eks/                 # control plane, node groups, IRSA OIDC provider, node role
│   ├── eks-addons/          # pod-identity-agent, vpc-cni, coredns, kube-proxy, ebs-csi,
│   │                        # metrics-server, kube-state-metrics, prometheus-node-exporter
│   ├── ecr/                 # one private repo per mirrored image (<prefix>/<name>)
│   ├── observability/       # alert SNS topic (+ optional AMP workspace/scraper/alerting, Amazon Managed Grafana)
│   ├── pod-identity-role/   # reusable: IAM role + EKS Pod Identity association
│   └── platform/            # composition: wires all of the above + workload-identity roles
├── environments/
│   ├── dev/                 # thin root: locals (dev config) + module "platform" + backend
│   └── prod/                # same shape, production-sized inputs
└── global/
    └── remote-state/        # S3 state bucket + DynamoDB lock table (run once)
```

Each env root is deliberately **thin**: all environment config lives in its
`locals` block, so dev and prod stay structurally identical and only their inputs
differ.

## Workload identity — EKS Pod Identity (primary), IRSA (fallback)

In-cluster controllers get AWS permissions via **EKS Pod Identity** (GA 2023,
AWS's recommended mechanism over IRSA): the `pod-identity-role` module creates an
IAM role trusting `pods.eks.amazonaws.com` and an
`aws_eks_pod_identity_association` binding `(cluster, namespace, serviceAccount)
→ role`. The Pod Identity Agent addon injects credentials, so the workload's AWS
SDK default chain resolves them — **no OIDC trust juggling, no role-ARN SA
annotation**. The cluster OIDC provider is still created (`enable_irsa`) so IRSA
remains a drop-in fallback.

Roles provisioned by `modules/platform`:

| Workload | Namespace / ServiceAccount | Grants |
| --- | --- | --- |
| External Secrets Operator | `external-secrets` / `external-secrets` | `secretsmanager:GetSecretValue` on `<prefix>/*` |
| EBS CSI driver | `kube-system` / `ebs-csi-controller-sa` | `AmazonEBSCSIDriverPolicy` (gp3 dynamic PVs) |
| AWS Load Balancer Controller | `kube-system` / `aws-load-balancer-controller` | ELB/EC2 (⚠ representative subset — see note) |
| Cluster Autoscaler | `kube-system` / `cluster-autoscaler` | ASG describe/scale on this cluster |
| ExternalDNS | `external-dns` / `external-dns` | Route53 record changes |
| Argo Workflows (workflow pods) | `argo-workflows-system` / `argo-workflows` | S3 read/write/delete on `<prefix>-argo-workflows-artifacts` |
| Argo Workflows server | `argo-workflows-system` / `argo-workflows-server` | S3 read on `<prefix>-argo-workflows-artifacts` |
| OpenSearch nodes (`repository-s3`) | `opensearch` / `opensearch` | S3 list/read/write/delete + multipart on `<prefix>-opensearch-snapshots` |
| ClickHouse servers | `clickhouse` / `clickhouse` | S3 list/read/write/delete + multipart on `<prefix>-clickhouse-backups`; `sts:AssumeRole` on `<prefix>-clickhouse-lake`, which reads `delta/` of `<prefix>-spark-lakehouse` |
| ClickHouse backup CronJob | `clickhouse` / `clickhouse-backup` | S3 list/read/write/delete on `<prefix>-clickhouse-backups` |

`modules/platform` also creates the Argo Workflows artifact bucket
`<prefix>-argo-workflows-artifacts` (SSE-S3, public access blocked; output
`argo_workflows_artifacts_bucket`). Its name must match
`artifactRepository.s3.bucket` in `environments/<env>/argo-workflows/argo-workflows-values.yaml`.

Likewise the OpenSearch snapshot bucket `<prefix>-opensearch-snapshots` (SSE-S3,
`BucketOwnerEnforced`, TLS-only bucket policy, public access blocked, incomplete
multipart uploads aborted after 7 days; no versioning — the snapshot-management
policy owns retention; output `opensearch_snapshots_bucket`). Its name must match
`general.snapshotRepositories[platform-s3].settings.bucket` in
`environments/<env>/opensearch/cluster-values.yaml`; `opensearch_snapshots_force_destroy`
is `true` in dev only.

The ClickHouse backup bucket `<prefix>-clickhouse-backups` has the same settings, plus
versioning: overwritten and deleted objects stay for 14 days, and neither role may delete
a version. The CronJob `clickhouse-backup` owns retention (output
`clickhouse_backups_bucket`). Its name must match both files in
`environments/<env>/clickhouse/manifests/backups/`.

## Node groups — general + dedicated OpenSearch

`node_groups` (env-root `locals`) feed `modules/eks`. Each group may set
`ami_type` (default `AL2023_x86_64_STANDARD` — the EKS AL2023 AMI ships
`vm.max_map_count=524288`, which OpenSearch requires ≥ 262144), `labels` and
`taints` (`NO_SCHEDULE` | `NO_EXECUTE` | `PREFER_NO_SCHEDULE`, validated).

| Group | dev | prod | Label / taint | Runs |
| --- | --- | --- | --- | --- |
| `general` | 3–6× m6i.large | 3–9× m6i.xlarge | `workload=general` | everything else |
| `opensearch` | 3× r6i.large | 3–6× r6i.xlarge | `workload=opensearch` / `dedicated=opensearch:NoSchedule` | OpenSearch cluster managers + data nodes only (they tolerate the taint and select the label) |

The managed node group spans the 3 private subnets, so with 3 nodes there is one
per AZ — matching the pods' zone spread and OpenSearch's `zone` allocation
awareness. The cluster OIDC issuer (output `cluster_oidc_issuer_url`) is also
OpenSearch's trusted issuer for ServiceAccount JWTs.

> ⚠ The AWS Load Balancer Controller policy in `modules/platform/main.tf` is a
> **representative subset**. Before a real deployment replace it with the pinned
> official `iam_policy.json` from the `aws-load-balancer-controller` release that
> matches the installed chart version.

This is how dev/prod replace kind's local fakes: ESO reads **AWS Secrets
Manager** (not a kubernetes-provider mock vault), storage is **gp3 EBS** (not
local-path), and images come from **ECR** (not the GHCR mirror).

## Observability — metrics-server, Prometheus, Grafana

**Current default (dev and prod): in-cluster, GitOps.** Prometheus,
Alertmanager and Grafana run IN the cluster as the `monitoring` tier
(kube-prometheus-stack, Grafana behind Keycloak SSO with a CloudNativePG
database — [platforms/monitoring](../../platforms/monitoring/README.md)), the
same as kind. Terraform keeps only what must live in AWS. Both env roots set
`enable_managed_prometheus = false` and `enable_managed_grafana = false`; the
reasoning (auth fit, cost, parity) is in
[TODO.md "Grafana: Amazon Managed Grafana vs self-managed"](TODO.md#grafana-amazon-managed-grafana-vs-self-managed).

| Concern | Implementation | Module |
| --- | --- | --- |
| Metrics API (`kubectl top`, HPA/VPA) | EKS community add-on `metrics-server` (always) | `eks-addons` |
| Object-state / node exporters | kube-prometheus-stack's own kube-state-metrics + node-exporter (the EKS add-ons are only installed with AMP: `install_prometheus_exporters`) | GitOps / `eks-addons` |
| Prometheus storage + query, collection | in-cluster Prometheus (HA pair, gp3), `ServiceMonitor`/`PodMonitor` | GitOps `monitoring` tier |
| Alerting | kube-prometheus-stack rules → in-cluster Alertmanager → KMS-encrypted **SNS** topic `<prefix>-alerts` (SigV4 via Pod Identity role `<prefix>-alertmanager`) | GitOps + `observability` (topic, key) + `platform` (role) |
| Dashboards | in-cluster Grafana, Keycloak OIDC | GitOps `monitoring` tier |
| Distributed tracing | in-cluster **Jaeger v2** (GitOps `jaeger` tier) storing in the in-cluster OpenSearch over mTLS — no AWS API, so **no IAM / Pod Identity**; Terraform only adds the `jaeger` ECR repository. AWS X-Ray / ADOT are not used (they would split traces from the OpenSearch + Prometheus stack and need per-service IAM) — [platforms/jaeger](../../platforms/jaeger/README.md) | GitOps `jaeger` tier + `ecr` |

**Optional managed mode** (`enable_managed_prometheus` /
`enable_managed_grafana = true`, the `observability` module's own defaults):

| Concern | Implementation | Module |
| --- | --- | --- |
| Object-state / node exporters | EKS community add-ons `kube-state-metrics`, `prometheus-node-exporter` | `eks-addons` |
| Prometheus storage + query | **Amazon Managed Service for Prometheus** workspace (HA, 150-day retention, logs to CloudWatch) | `observability` |
| Collection | **AMP managed scraper** (agentless, in-VPC) — apiserver, kcm, scheduler, kubelet, cAdvisor, KSM, node-exporter, annotated pods | `observability` |
| Alerting | AMP rule group (`rules/kubernetes-baseline.yaml`) → AMP Alertmanager → the same SNS topic | `observability` |
| Dashboards | **Amazon Managed Grafana** (customer-managed IAM role: AMP query scoped to the workspace, CloudWatch read, SNS publish) | `observability` |

Notes (managed mode):

- **Scraper access** is granted by an EKS access entry that AMP creates itself
  (cluster auth mode `API_AND_CONFIG_MAP`). The scraper needs the private API
  endpoint (enabled) and uses the cluster security group + private subnets.
- **App metrics:** a workload opts in with pod annotations
  `prometheus.io/scrape: "true"`, `prometheus.io/port`, `prometheus.io/path`.
  `ServiceMonitor`/`PodMonitor` CRs are **not** read by the managed scraper.
  Scrape jobs live in `modules/observability/templates/scrape-config.yaml.tftpl`.
- **Grafana sign-in** is IAM Identity Center (`AWS_SSO`) or `SAML` — AMG has no
  OIDC. Map Identity Center group IDs to `ADMIN`/`EDITOR`/`VIEWER` in
  `grafana_role_group_ids` in each env root.

Both modes:

- **Alert delivery:** subscribe on-call tooling (PagerDuty, Slack via AWS Chatbot,
  email) to the `alerts_sns_topic_arn` output; the `severity` message attribute
  supports per-subscription filter policies.
- **Env differences:** AMP log retention dev 30 days / prod 365 days (managed
  mode); in-cluster retention dev 15d / prod 30d (monitoring tier values).
- **Outputs:** `terraform output observability` (AMP endpoint and Grafana URL —
  null when disabled — and the SNS topic); `workload_identity_role_arns.alertmanager`.

## Remote state

State is **local by default** so every root `init`/`plan`/`validate` works
offline with no AWS credentials (and before the bucket exists). To switch to the
shared S3 backend:

```bash
# 1. Create the bucket + lock table ONCE (uses local state itself):
cd infrastructure/terraform/global/remote-state
terraform init && terraform apply

# 2. Uncomment the `backend "s3"` block in environments/<env>/backend.tf
# 3. Migrate:
cd ../../environments/dev
terraform init -migrate-state
```

> Provider lock files (`.terraform.lock.hcl`) are gitignored in this scaffold.
> For reproducible CI, generate a multi-platform lock
> (`terraform providers lock -platform=linux_amd64 -platform=darwin_arm64`) and
> commit it once the stack is real.

## Order of operations (standing up an environment)

```
1. terraform (global/remote-state)   # once per account — state bucket + lock
2. terraform (environments/<env>)    # VPC + EKS + addons + ECR + Pod Identity roles + alert topic
3. aws eks update-kubeconfig ...      # point kubectl at the new cluster
4. (mirror images into ECR; install kgateway + Gateway API CRDs out-of-band)
5. create AWS Secrets Manager secrets  <prefix>/{keycloak,kafka,kagent,agentgateway}
6. scripts/bootstrap/deploy-argo-cd.sh <env>   # Argo CD + hand over to GitOps
7. Argo CD reconciles the ApplicationSets -> the whole platform
```

See [`environments/dev/README.md`](../environments/dev/README.md) for the dev
runbook, including the exact Secrets Manager entries ESO expects.

## CI/CD

Mirrors the existing `helm-validate` pattern, under
[`.github/workflows`](../../.github/workflows):

| Workflow | Trigger | Needs AWS creds? |
| --- | --- | --- |
| `terraform-validate.yml` | PR / push to `terraform/**` | No — `fmt -check` + `validate` (`init -backend=false`) |
| `terraform-plan.yml` | PR to `terraform/**` | Yes — OIDC role assume + `plan` |
| `terraform-apply.yml` | push to `main` on `terraform/**` | Yes — OIDC + `apply`, Environment-gated |

`plan`/`apply` assume an AWS role via **GitHub OIDC** (no static keys) and are
**gated on the repo variable `AWS_TERRAFORM_ROLE_ARN`** — they stay inert until
that role is created and the variable is set, so nothing runs against AWS before
the account is ready. Configure the `dev`/`prod` GitHub **Environments** with
required reviewers before enabling `apply`.

## Local commands

```bash
terraform fmt -recursive infrastructure/terraform
cd infrastructure/terraform/environments/dev
terraform init -backend=false   # offline, no creds
terraform validate
# with creds + backend configured:
terraform plan
```
