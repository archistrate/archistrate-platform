# Terraform — EKS platform provisioning (dev / prod)

Canonical, enterprise-style Terraform that provisions the **AWS substrate** the
GitOps tree (Argo CD + ApplicationSets) is deployed onto. Terraform owns
everything Argo CD **cannot** create for itself: the VPC, the EKS cluster and
node groups, the baseline managed addons, the ECR mirror repositories, and the
**EKS Pod Identity** IAM roles that in-cluster workloads assume.

> **Division of responsibility.** Terraform = cloud substrate (VPC, EKS, IAM,
> ECR). Argo CD = everything *inside* the cluster (operators, workloads, CRs),
> delivered by the static ApplicationSets under
> [`environments/<env>/applicationsets/`](../environments). The handover point is
> the bootstrap chart ([`infrastructure/bootstrap`](../bootstrap)), installed by
> `scripts/bootstrap/deploy-argo-cd.sh` once the cluster exists.
>
> **kind is unaffected.** This tree is only for cloud environments (dev/prod on
> EKS). kind keeps its existing local flow (`kind/scripts/*`).

## Layout

```
infrastructure/terraform/
├── modules/
│   ├── vpc/                 # VPC, public/private subnets, IGW, NAT, EKS subnet tags
│   ├── eks/                 # control plane, node groups, IRSA OIDC provider, node role
│   ├── eks-addons/          # pod-identity-agent, vpc-cni, coredns, kube-proxy, ebs-csi
│   ├── ecr/                 # one private repo per mirrored image (<prefix>/<name>)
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

`modules/platform` also creates the Argo Workflows artifact bucket
`<prefix>-argo-workflows-artifacts` (SSE-S3, public access blocked; output
`argo_workflows_artifacts_bucket`). Its name must match
`artifactRepository.s3.bucket` in `environments/<env>/argo-workflows/argo-workflows-values.yaml`.

> ⚠ The AWS Load Balancer Controller policy in `modules/platform/main.tf` is a
> **representative subset**. Before a real deployment replace it with the pinned
> official `iam_policy.json` from the `aws-load-balancer-controller` release that
> matches the installed chart version.

This is how dev/prod replace kind's local fakes: ESO reads **AWS Secrets
Manager** (not a kubernetes-provider mock vault), storage is **gp3 EBS** (not
local-path), and images come from **ECR** (not the GHCR mirror).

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
2. terraform (environments/<env>)    # VPC + EKS + addons + ECR + Pod Identity roles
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
