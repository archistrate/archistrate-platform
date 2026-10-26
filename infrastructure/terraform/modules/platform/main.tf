# ===========================================================================
# platform — the full per-environment EKS platform composition.
#
# Thin env roots (environments/<env>) call this one module with env-specific
# values, so dev and prod stay in lockstep structurally and only their inputs
# differ. It builds: VPC -> EKS -> baseline addons -> ECR repos -> the
# workload-identity IAM roles (EKS Pod Identity) that GitOps workloads assume
# (External Secrets, EBS CSI, AWS Load Balancer Controller, Cluster Autoscaler,
# ExternalDNS, Argo Workflows artifacts, OpenSearch snapshots, Spark, Spark
# History Server, Polaris) + the Argo Workflows artifact, OpenSearch snapshot
# and Spark/Polaris lakehouse buckets + observability (AMP
# workspace/scraper/alerting + Amazon Managed Grafana).
# ===========================================================================

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition

  # Must match artifactRepository.s3.bucket in
  # environments/<env>/argo-workflows/argo-workflows-values.yaml.
  argo_workflows_artifacts_bucket = "${var.name_prefix}-argo-workflows-artifacts"
  argo_workflows_namespace        = "argo-workflows-system"

  # Must match general.snapshotRepositories[platform-s3].settings.bucket in
  # environments/<env>/opensearch/cluster-values.yaml; the SA is the
  # opensearch-cluster chart's serviceAccount.name.
  opensearch_snapshots_bucket = "${var.name_prefix}-opensearch-snapshots"
  opensearch_namespace        = "opensearch"
  opensearch_service_account  = "opensearch"

  # Spark + Polaris lakehouse. The bucket name must match the s3a:// / s3://
  # locations in environments/<env>/spark/manifests/argo-workflows/defaults.json,
  # spark/history-server.yaml, spark/manifests/spark-connect/server.yaml and
  # polaris/manifests/config/files/polaris.json. SA names: `spark` (the operator
  # chart's workloadResources.serviceAccount — drivers AND executors),
  # `spark-history-server` (history-server.yaml), `polaris` (polaris chart
  # serviceAccount.name).
  spark_lakehouse_bucket        = "${var.name_prefix}-spark-lakehouse"
  spark_namespace               = "spark"
  spark_service_account         = "spark"
  spark_history_service_account = "spark-history-server"
  polaris_namespace             = "polaris"
  polaris_service_account       = "polaris"
  # Deterministic names break the role <-> trust-policy cycle between the
  # Polaris pod role and the catalog role it assumes.
  polaris_pod_role_name     = "${var.name_prefix}-polaris"
  polaris_catalog_role_name = "${var.name_prefix}-polaris-lakehouse-catalog"
}

# --- Networking -------------------------------------------------------------
module "vpc" {
  source = "../vpc"

  name                 = var.name_prefix
  cluster_name         = var.name_prefix
  cidr                 = var.vpc_cidr
  azs                  = var.azs
  private_subnet_cidrs = var.private_subnet_cidrs
  public_subnet_cidrs  = var.public_subnet_cidrs
  single_nat_gateway   = var.single_nat_gateway
  tags                 = var.tags
}

# --- EKS control plane + node groups ----------------------------------------
module "eks" {
  source = "../eks"

  cluster_name           = var.name_prefix
  kubernetes_version     = var.kubernetes_version
  subnet_ids             = module.vpc.private_subnet_ids
  endpoint_public_access = var.endpoint_public_access
  public_access_cidrs    = var.public_access_cidrs
  node_groups            = var.node_groups
  tags                   = var.tags
}

# --- Baseline managed addons (incl. Pod Identity agent + EBS CSI) -----------
module "eks_addons" {
  source = "../eks-addons"

  cluster_name = module.eks.cluster_name
  tags         = var.tags
}

# --- ECR mirror repositories ------------------------------------------------
module "ecr" {
  source = "../ecr"

  prefix               = var.name_prefix
  repository_names     = var.ecr_repositories
  image_tag_mutability = var.ecr_image_tag_mutability
  force_delete         = var.ecr_force_delete
  tags                 = var.tags
}

# --- Observability: AMP (managed scraper + alerting) + Amazon Managed Grafana --
module "observability" {
  source = "../observability"

  name_prefix                      = var.name_prefix
  region                           = var.region
  cluster_name                     = module.eks.cluster_name
  cluster_arn                      = module.eks.cluster_arn
  scraper_subnet_ids               = module.vpc.private_subnet_ids
  scraper_security_group_ids       = [module.eks.cluster_security_group_id]
  log_retention_days               = var.observability_log_retention_days
  grafana_authentication_providers = var.grafana_authentication_providers
  grafana_role_group_ids           = var.grafana_role_group_ids
  tags                             = var.tags

  depends_on = [module.eks_addons]
}

# ===========================================================================
# Workload-identity IAM roles (EKS Pod Identity)
# ===========================================================================

# --- External Secrets Operator -> AWS Secrets Manager (devenv-dev/*) ---------
data "aws_iam_policy_document" "external_secrets" {
  statement {
    sid       = "ReadEnvSecrets"
    effect    = "Allow"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = ["arn:${local.partition}:secretsmanager:${var.region}:${local.account_id}:secret:${var.secrets_manager_prefix}/*"]
  }
  statement {
    sid       = "ListSecrets"
    effect    = "Allow"
    actions   = ["secretsmanager:ListSecrets"]
    resources = ["*"]
  }
}

module "external_secrets_role" {
  source = "../pod-identity-role"

  cluster_name    = module.eks.cluster_name
  role_name       = "${var.name_prefix}-external-secrets"
  namespace       = "external-secrets"
  service_account = "external-secrets"
  policy_json     = data.aws_iam_policy_document.external_secrets.json
  tags            = var.tags

  depends_on = [module.eks_addons]
}

# --- EBS CSI driver controller ----------------------------------------------
module "ebs_csi_role" {
  source = "../pod-identity-role"

  cluster_name        = module.eks.cluster_name
  role_name           = "${var.name_prefix}-ebs-csi"
  namespace           = "kube-system"
  service_account     = "ebs-csi-controller-sa"
  managed_policy_arns = ["arn:${local.partition}:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"]
  tags                = var.tags

  depends_on = [module.eks_addons]
}

# --- AWS Load Balancer Controller -------------------------------------------
# NOTE: this is a REPRESENTATIVE subset of the controller's IAM permissions.
# Before a real deployment, replace it with the pinned official policy JSON from
# the aws-load-balancer-controller release that matches the installed chart
# (kubernetes-sigs/aws-load-balancer-controller/.../iam_policy.json).
data "aws_iam_policy_document" "aws_lb_controller" {
  statement {
    effect = "Allow"
    actions = [
      "elasticloadbalancing:*",
      "ec2:Describe*",
      "ec2:CreateSecurityGroup",
      "ec2:CreateTags",
      "ec2:DeleteTags",
      "ec2:AuthorizeSecurityGroupIngress",
      "ec2:RevokeSecurityGroupIngress",
      "ec2:DeleteSecurityGroup",
      "acm:ListCertificates",
      "acm:DescribeCertificate",
      "wafv2:GetWebACL",
      "wafv2:GetWebACLForResource",
      "wafv2:AssociateWebACL",
      "wafv2:DisassociateWebACL",
      "shield:GetSubscriptionState",
      "shield:DescribeProtection",
      "shield:CreateProtection",
      "shield:DeleteProtection",
    ]
    resources = ["*"]
  }
  statement {
    effect    = "Allow"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "iam:AWSServiceName"
      values   = ["elasticloadbalancing.amazonaws.com"]
    }
  }
}

module "aws_lb_controller_role" {
  source = "../pod-identity-role"

  cluster_name    = module.eks.cluster_name
  role_name       = "${var.name_prefix}-aws-lb-controller"
  namespace       = "kube-system"
  service_account = "aws-load-balancer-controller"
  policy_json     = data.aws_iam_policy_document.aws_lb_controller.json
  tags            = var.tags

  depends_on = [module.eks_addons]
}

# --- Cluster Autoscaler ------------------------------------------------------
data "aws_iam_policy_document" "cluster_autoscaler" {
  statement {
    effect = "Allow"
    actions = [
      "autoscaling:DescribeAutoScalingGroups",
      "autoscaling:DescribeAutoScalingInstances",
      "autoscaling:DescribeLaunchConfigurations",
      "autoscaling:DescribeScalingActivities",
      "autoscaling:DescribeTags",
      "ec2:DescribeInstanceTypes",
      "ec2:DescribeLaunchTemplateVersions",
      "ec2:DescribeImages",
      "ec2:GetInstanceTypesFromInstanceRequirements",
      "eks:DescribeNodegroup",
    ]
    resources = ["*"]
  }
  statement {
    effect = "Allow"
    actions = [
      "autoscaling:SetDesiredCapacity",
      "autoscaling:TerminateInstanceInAutoScalingGroup",
    ]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "autoscaling:ResourceTag/k8s.io/cluster-autoscaler/${var.name_prefix}"
      values   = ["owned"]
    }
  }
}

module "cluster_autoscaler_role" {
  source = "../pod-identity-role"

  cluster_name    = module.eks.cluster_name
  role_name       = "${var.name_prefix}-cluster-autoscaler"
  namespace       = "kube-system"
  service_account = "cluster-autoscaler"
  policy_json     = data.aws_iam_policy_document.cluster_autoscaler.json
  tags            = var.tags

  depends_on = [module.eks_addons]
}

# --- ExternalDNS -> Route53 --------------------------------------------------
data "aws_iam_policy_document" "external_dns" {
  statement {
    effect    = "Allow"
    actions   = ["route53:ChangeResourceRecordSets"]
    resources = ["arn:${local.partition}:route53:::hostedzone/*"]
  }
  statement {
    effect = "Allow"
    actions = [
      "route53:ListHostedZones",
      "route53:ListResourceRecordSets",
      "route53:ListTagsForResource",
    ]
    resources = ["*"]
  }
}

module "external_dns_role" {
  source = "../pod-identity-role"

  cluster_name    = module.eks.cluster_name
  role_name       = "${var.name_prefix}-external-dns"
  namespace       = "external-dns"
  service_account = "external-dns"
  policy_json     = data.aws_iam_policy_document.external_dns.json
  tags            = var.tags

  depends_on = [module.eks_addons]
}

# --- Argo Workflows artifact repository (S3) ---------------------------------
resource "aws_s3_bucket" "argo_workflows_artifacts" {
  bucket = local.argo_workflows_artifacts_bucket
  tags   = var.tags
}

resource "aws_s3_bucket_server_side_encryption_configuration" "argo_workflows_artifacts" {
  bucket = aws_s3_bucket.argo_workflows_artifacts.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "argo_workflows_artifacts" {
  bucket                  = aws_s3_bucket.argo_workflows_artifacts.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Workflow pods (executor/wait + artifact GC) write, read and delete artifacts.
data "aws_iam_policy_document" "argo_workflows_artifacts_rw" {
  statement {
    effect    = "Allow"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = [aws_s3_bucket.argo_workflows_artifacts.arn]
  }
  statement {
    effect    = "Allow"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.argo_workflows_artifacts.arn}/*"]
  }
}

# argo-server only reads artifacts/archived logs for the UI.
data "aws_iam_policy_document" "argo_workflows_artifacts_ro" {
  statement {
    effect    = "Allow"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = [aws_s3_bucket.argo_workflows_artifacts.arn]
  }
  statement {
    effect    = "Allow"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.argo_workflows_artifacts.arn}/*"]
  }
}

# SA names come from the argo-workflows chart values (workflow.serviceAccount.name
# and the chart's <release>-server SA).
module "argo_workflows_workflow_role" {
  source = "../pod-identity-role"

  cluster_name    = module.eks.cluster_name
  role_name       = "${var.name_prefix}-argo-workflows-workflow"
  namespace       = local.argo_workflows_namespace
  service_account = "argo-workflows"
  policy_json     = data.aws_iam_policy_document.argo_workflows_artifacts_rw.json
  tags            = var.tags

  depends_on = [module.eks_addons]
}

module "argo_workflows_server_role" {
  source = "../pod-identity-role"

  cluster_name    = module.eks.cluster_name
  role_name       = "${var.name_prefix}-argo-workflows-server"
  namespace       = local.argo_workflows_namespace
  service_account = "argo-workflows-server"
  policy_json     = data.aws_iam_policy_document.argo_workflows_artifacts_ro.json
  tags            = var.tags

  depends_on = [module.eks_addons]
}

# --- OpenSearch snapshot repository (S3) --------------------------------------
# Target of the operator-registered repository `platform-s3` and the
# snapshot-management policy applied by the opensearch-config Job. No bucket
# versioning: snapshot blobs are incremental and their lifecycle is owned by the
# SM policy's deletion schedule (versioning would only keep deleted blobs).
resource "aws_s3_bucket" "opensearch_snapshots" {
  bucket        = local.opensearch_snapshots_bucket
  force_destroy = var.opensearch_snapshots_force_destroy
  tags          = var.tags
}

resource "aws_s3_bucket_ownership_controls" "opensearch_snapshots" {
  bucket = aws_s3_bucket.opensearch_snapshots.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "opensearch_snapshots" {
  bucket = aws_s3_bucket.opensearch_snapshots.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "opensearch_snapshots" {
  bucket                  = aws_s3_bucket.opensearch_snapshots.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "opensearch_snapshots" {
  bucket = aws_s3_bucket.opensearch_snapshots.id
  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

data "aws_iam_policy_document" "opensearch_snapshots_bucket" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]
    resources = [
      aws_s3_bucket.opensearch_snapshots.arn,
      "${aws_s3_bucket.opensearch_snapshots.arn}/*",
    ]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "opensearch_snapshots" {
  bucket = aws_s3_bucket.opensearch_snapshots.id
  policy = data.aws_iam_policy_document.opensearch_snapshots_bucket.json

  depends_on = [aws_s3_bucket_public_access_block.opensearch_snapshots]
}

# repository-s3 permissions (OpenSearch docs "Register repository - Amazon S3"),
# scoped to this one bucket.
data "aws_iam_policy_document" "opensearch_snapshots" {
  statement {
    effect = "Allow"
    actions = [
      "s3:ListBucket",
      "s3:GetBucketLocation",
      "s3:ListBucketMultipartUploads",
      "s3:ListBucketVersions",
    ]
    resources = [aws_s3_bucket.opensearch_snapshots.arn]
  }
  statement {
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
      "s3:AbortMultipartUpload",
      "s3:ListMultipartUploadParts",
    ]
    resources = ["${aws_s3_bucket.opensearch_snapshots.arn}/*"]
  }
}

# Every OpenSearch node pod runs as opensearch/opensearch. repository-s3 falls
# back to the SDK ContainerCredentialsProvider when the Pod Identity agent's
# AWS_CONTAINER_CREDENTIALS_FULL_URI is set (no keystore keys, no IRSA settings).
# IRSA fallback (if the plugin cannot read the Pod Identity token on the first
# EKS run): see platforms/opensearch/README.md §7.
module "opensearch_snapshots_role" {
  source = "../pod-identity-role"

  cluster_name    = module.eks.cluster_name
  role_name       = "${var.name_prefix}-opensearch-snapshots"
  namespace       = local.opensearch_namespace
  service_account = local.opensearch_service_account
  policy_json     = data.aws_iam_policy_document.opensearch_snapshots.json
  tags            = var.tags

  depends_on = [module.eks_addons]
}

# --- Spark / Polaris lakehouse (S3) ---------------------------------------------
# One bucket per environment holds the lakehouse:
#   warehouse/      Iceberg tables (Polaris catalog `lakehouse`, s3://)
#   delta/          Delta tables (Polaris generic tables, s3a://)
#   spark-events/   Spark event logs (Spark History Server)
#   checkpoints/    structured-streaming checkpoints
# Versioning stays OFF: Iceberg/Delta keep their own snapshots/versions and
# expire them (table maintenance); S3 versions would only retain dead files.
resource "aws_s3_bucket" "spark_lakehouse" {
  bucket        = local.spark_lakehouse_bucket
  force_destroy = var.spark_lakehouse_force_destroy
  tags          = var.tags
}

resource "aws_s3_bucket_ownership_controls" "spark_lakehouse" {
  bucket = aws_s3_bucket.spark_lakehouse.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "spark_lakehouse" {
  bucket = aws_s3_bucket.spark_lakehouse.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "spark_lakehouse" {
  bucket                  = aws_s3_bucket.spark_lakehouse.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "spark_lakehouse" {
  bucket = aws_s3_bucket.spark_lakehouse.id
  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
  # Event logs are also pruned by the History Server cleaner; this is the
  # backstop for logs of apps it never saw.
  rule {
    id     = "expire-spark-event-logs"
    status = "Enabled"
    filter {
      prefix = "spark-events/"
    }
    expiration {
      days = var.spark_event_log_retention_days
    }
  }
}

data "aws_iam_policy_document" "spark_lakehouse_bucket" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]
    resources = [
      aws_s3_bucket.spark_lakehouse.arn,
      "${aws_s3_bucket.spark_lakehouse.arn}/*",
    ]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "spark_lakehouse" {
  bucket = aws_s3_bucket.spark_lakehouse.id
  policy = data.aws_iam_policy_document.spark_lakehouse_bucket.json

  depends_on = [aws_s3_bucket_public_access_block.spark_lakehouse]
}

# Read/write on the given key prefixes of the lakehouse bucket (S3A + Iceberg
# S3FileIO incl. multipart uploads).
data "aws_iam_policy_document" "spark_lakehouse_rw" {
  statement {
    effect    = "Allow"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation", "s3:ListBucketMultipartUploads"]
    resources = [aws_s3_bucket.spark_lakehouse.arn]
  }
  statement {
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
      "s3:AbortMultipartUpload",
      "s3:ListMultipartUploadParts",
    ]
    resources = ["${aws_s3_bucket.spark_lakehouse.arn}/*"]
  }
}

# Spark drivers AND executors (both run as spark/spark — platform defaults set
# spark.kubernetes.authenticate.executor.serviceAccountName). Delta tables,
# event logs and checkpoints use these credentials directly (S3A, AWS SDK v2
# default chain -> Pod Identity); Iceberg tables get short-lived, table-scoped
# credentials VENDED by Polaris instead.
module "spark_role" {
  source = "../pod-identity-role"

  cluster_name    = module.eks.cluster_name
  role_name       = "${var.name_prefix}-spark"
  namespace       = local.spark_namespace
  service_account = local.spark_service_account
  policy_json     = data.aws_iam_policy_document.spark_lakehouse_rw.json
  tags            = var.tags

  depends_on = [module.eks_addons]
}

# The History Server reads event logs and its cleaner deletes expired ones —
# scoped to the spark-events/ prefix only.
data "aws_iam_policy_document" "spark_history" {
  statement {
    effect    = "Allow"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = [aws_s3_bucket.spark_lakehouse.arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["spark-events", "spark-events/*"]
    }
  }
  statement {
    effect    = "Allow"
    actions   = ["s3:GetObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.spark_lakehouse.arn}/spark-events/*"]
  }
}

module "spark_history_role" {
  source = "../pod-identity-role"

  cluster_name    = module.eks.cluster_name
  role_name       = "${var.name_prefix}-spark-history"
  namespace       = local.spark_namespace
  service_account = local.spark_history_service_account
  policy_json     = data.aws_iam_policy_document.spark_history.json
  tags            = var.tags

  depends_on = [module.eks_addons]
}

# --- Polaris catalog storage access (credential vending) ------------------------
# Polaris writes Iceberg metadata and VENDS down-scoped temporary credentials
# to engines by assuming this role (catalog storageConfigInfo.roleArn in
# polaris/manifests/config/files/polaris.json) with an inline session policy
# restricted to one table's location. Only the Polaris pod role may assume it.
data "aws_iam_policy_document" "polaris_catalog_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "AWS"
      identifiers = ["arn:${local.partition}:iam::${local.account_id}:root"]
    }
    condition {
      test     = "ArnEquals"
      variable = "aws:PrincipalArn"
      values   = ["arn:${local.partition}:iam::${local.account_id}:role/${local.polaris_pod_role_name}"]
    }
  }
}

resource "aws_iam_role" "polaris_catalog" {
  name               = local.polaris_catalog_role_name
  assume_role_policy = data.aws_iam_policy_document.polaris_catalog_trust.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "polaris_catalog" {
  name   = "lakehouse-rw"
  role   = aws_iam_role.polaris_catalog.id
  policy = data.aws_iam_policy_document.spark_lakehouse_rw.json
}

data "aws_iam_policy_document" "polaris_pod" {
  statement {
    effect    = "Allow"
    actions   = ["sts:AssumeRole", "sts:TagSession"]
    resources = ["arn:${local.partition}:iam::${local.account_id}:role/${local.polaris_catalog_role_name}"]
  }
}

module "polaris_role" {
  source = "../pod-identity-role"

  cluster_name    = module.eks.cluster_name
  role_name       = local.polaris_pod_role_name
  namespace       = local.polaris_namespace
  service_account = local.polaris_service_account
  policy_json     = data.aws_iam_policy_document.polaris_pod.json
  tags            = var.tags

  depends_on = [module.eks_addons]
}
