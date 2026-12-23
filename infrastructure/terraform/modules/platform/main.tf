# ===========================================================================
# platform — the full per-environment EKS platform composition.
#
# Thin env roots (environments/<env>) call this one module with env-specific
# values, so dev and prod stay in lockstep structurally and only their inputs
# differ. It builds: VPC -> EKS -> baseline addons -> ECR repos -> the
# workload-identity IAM roles (EKS Pod Identity) that GitOps workloads assume
# (External Secrets, EBS CSI, AWS Load Balancer Controller, Cluster Autoscaler,
# ExternalDNS, Argo Workflows artifacts, OpenSearch snapshots, Spark, Spark
# History Server, Polaris, Agent Substrate) + the Argo Workflows artifact,
# OpenSearch snapshot, Agent Substrate snapshot and Spark/Polaris lakehouse buckets + observability (AMP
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

  # In-cluster Alertmanager (GitOps monitoring tier). Must match
  # alertmanager.serviceAccount.name in environments/<env>/monitoring/stack-values.yaml.
  monitoring_namespace         = "monitoring"
  alertmanager_service_account = "kube-prometheus-stack-alertmanager"

  # Must match general.snapshotRepositories[platform-s3].settings.bucket in
  # environments/<env>/opensearch/cluster-values.yaml; the SA is the
  # opensearch-cluster chart's serviceAccount.name.
  opensearch_snapshots_bucket = "${var.name_prefix}-opensearch-snapshots"
  clickhouse_backups_bucket   = "${var.name_prefix}-clickhouse-backups"
  clickhouse_server_role_name = "${var.name_prefix}-clickhouse-server"
  clickhouse_lake_role_name   = "${var.name_prefix}-clickhouse-lake"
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

  # Agent Substrate snapshot storage (suspended / checkpointed actor state).
  # The bucket name must match ateApi.snapshotLocation in
  # environments/<env>/substrate/substrate-values.yaml and the kagent Harness
  # snapshotPolicy.location (environments/<env>/kagent/manifests/runtime/
  # harness.yaml). SA names are the substrate charts' fixed ServiceAccounts:
  # ate-api-server (object-store control plugin: copy/delete whole snapshots)
  # and atelet (node plugin: upload/fetch snapshot files, pull actor images).
  substrate_snapshots_bucket = "${var.name_prefix}-substrate-snapshots"
  # Mirrored sandbox assets (gVisor release tarballs) the SandboxConfig points
  # at (substrate-values.yaml gvisorAssets.baseURL); filled by
  # scripts/staging/mirror-substrate-assets.sh. Separate from the snapshot
  # bucket: atelet refuses asset URLs under a snapshot location.
  substrate_assets_bucket = "${var.name_prefix}-substrate-assets"
  substrate_namespace     = "ate-system"
  # Actor images atelet pulls (via the node ecr-credential-provider): the kagent
  # harness runtimes (images/kagent/images.yaml).
  substrate_actor_image_repos = ["golang-adk", "kagent-claude-harness", "kagent-codex-harness"]
  polaris_service_account     = "polaris"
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
  # The AMP scraper needs the add-on exporters; kube-prometheus-stack ships its own.
  install_prometheus_exporters = var.enable_managed_prometheus
  tags                         = var.tags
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
# Both optional: with them off, the GitOps monitoring tier runs
# kube-prometheus-stack + Grafana (Keycloak SSO) in the cluster and its
# Alertmanager publishes to the same SNS topic (alertmanager role below).
module "observability" {
  source = "../observability"

  enable_managed_prometheus        = var.enable_managed_prometheus
  enable_managed_grafana           = var.enable_managed_grafana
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

# --- In-cluster Alertmanager -> alert SNS topic (KMS-encrypted) --------------
# Alertmanager's sns_configs sign with SigV4 using the AWS SDK default
# credential chain, which picks up the Pod Identity credentials.
data "aws_iam_policy_document" "alertmanager" {
  statement {
    sid       = "PublishAlerts"
    actions   = ["sns:Publish"]
    resources = [module.observability.alerts_sns_topic_arn]
  }
  statement {
    sid       = "EncryptAlerts"
    actions   = ["kms:GenerateDataKey*", "kms:Decrypt"]
    resources = [module.observability.alerts_kms_key_arn]
  }
}

module "alertmanager_role" {
  source = "../pod-identity-role"

  cluster_name    = module.eks.cluster_name
  role_name       = "${var.name_prefix}-alertmanager"
  namespace       = local.monitoring_namespace
  service_account = local.alertmanager_service_account
  policy_json     = data.aws_iam_policy_document.alertmanager.json
  tags            = var.tags

  depends_on = [module.eks_addons]
}

# --- External Secrets Operator -> AWS Secrets Manager (archistrate-dev/*) ---------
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

# --- ClickHouse backups (S3) ----------------------------------------------------
# Native ClickHouse backups. The CronJob clickhouse-backup expires whole backup
# chains; there is no expiry rule here, because it would delete a full backup before
# the differential ones that need it. Versioning keeps what a mistake (or a stolen
# identity) overwrote or deleted for 14 more days: neither role may delete a version.
resource "aws_s3_bucket" "clickhouse_backups" {
  bucket        = local.clickhouse_backups_bucket
  force_destroy = var.clickhouse_backups_force_destroy
  tags          = var.tags
}

resource "aws_s3_bucket_ownership_controls" "clickhouse_backups" {
  bucket = aws_s3_bucket.clickhouse_backups.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "clickhouse_backups" {
  bucket = aws_s3_bucket.clickhouse_backups.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "clickhouse_backups" {
  bucket                  = aws_s3_bucket.clickhouse_backups.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "clickhouse_backups" {
  bucket = aws_s3_bucket.clickhouse_backups.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "clickhouse_backups" {
  bucket = aws_s3_bucket.clickhouse_backups.id
  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
  rule {
    id     = "expire-noncurrent-versions"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 14
    }
    expiration {
      expired_object_delete_marker = true
    }
  }

  depends_on = [aws_s3_bucket_versioning.clickhouse_backups]
}

data "aws_iam_policy_document" "clickhouse_backups_bucket" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]
    resources = [
      aws_s3_bucket.clickhouse_backups.arn,
      "${aws_s3_bucket.clickhouse_backups.arn}/*",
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

resource "aws_s3_bucket_policy" "clickhouse_backups" {
  bucket = aws_s3_bucket.clickhouse_backups.id
  policy = data.aws_iam_policy_document.clickhouse_backups_bucket.json

  depends_on = [aws_s3_bucket_public_access_block.clickhouse_backups]
}

# The servers write and read the backups; they delete only their lock files.
data "aws_iam_policy_document" "clickhouse_backups" {
  statement {
    effect = "Allow"
    actions = [
      "s3:ListBucket",
      "s3:GetBucketLocation",
      "s3:ListBucketMultipartUploads",
    ]
    resources = [aws_s3_bucket.clickhouse_backups.arn]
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
    resources = ["${aws_s3_bucket.clickhouse_backups.arn}/*"]
  }
}

# Lake access: the servers assume a read-only role (named collection `lake`,
# clickhouse/manifests/lake/external-secrets.yaml). ClickHouse refuses their own
# identity in a user's query. Only delta/: Iceberg tables are read through Polaris,
# which vends credentials for one table at a time.
data "aws_iam_policy_document" "clickhouse_server" {
  source_policy_documents = [data.aws_iam_policy_document.clickhouse_backups.json]
  statement {
    effect    = "Allow"
    actions   = ["sts:AssumeRole", "sts:TagSession"]
    resources = ["arn:${local.partition}:iam::${local.account_id}:role/${local.clickhouse_lake_role_name}"]
  }
}

data "aws_iam_policy_document" "clickhouse_lake_trust" {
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
      values   = ["arn:${local.partition}:iam::${local.account_id}:role/${local.clickhouse_server_role_name}"]
    }
  }
}

data "aws_iam_policy_document" "clickhouse_lake" {
  statement {
    effect    = "Allow"
    actions   = ["s3:GetBucketLocation"]
    resources = [aws_s3_bucket.spark_lakehouse.arn]
  }
  statement {
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.spark_lakehouse.arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["delta/*"]
    }
  }
  statement {
    effect    = "Allow"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.spark_lakehouse.arn}/delta/*"]
  }
}

resource "aws_iam_role" "clickhouse_lake" {
  name               = local.clickhouse_lake_role_name
  assume_role_policy = data.aws_iam_policy_document.clickhouse_lake_trust.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "clickhouse_lake" {
  name   = "lakehouse-delta-ro"
  role   = aws_iam_role.clickhouse_lake.id
  policy = data.aws_iam_policy_document.clickhouse_lake.json
}

# The CronJob lists the backups, writes a manifest for each, and deletes old ones.
data "aws_iam_policy_document" "clickhouse_backup_job" {
  statement {
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.clickhouse_backups.arn]
  }
  statement {
    effect    = "Allow"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.clickhouse_backups.arn}/*"]
  }
}

# ServiceAccount `clickhouse` (podTemplate.serviceAccountName in cluster-values.yaml).
module "clickhouse_server_role" {
  source = "../pod-identity-role"

  cluster_name    = module.eks.cluster_name
  role_name       = local.clickhouse_server_role_name
  namespace       = "clickhouse"
  service_account = "clickhouse"
  policy_json     = data.aws_iam_policy_document.clickhouse_server.json
  tags            = var.tags

  depends_on = [module.eks_addons]
}

module "clickhouse_backup_job_role" {
  source = "../pod-identity-role"

  cluster_name    = module.eks.cluster_name
  role_name       = "${var.name_prefix}-clickhouse-backup"
  namespace       = "clickhouse"
  service_account = "clickhouse-backup"
  policy_json     = data.aws_iam_policy_document.clickhouse_backup_job.json
  tags            = var.tags

  depends_on = [module.eks_addons]
}

# --- Agent Substrate snapshot storage (S3) -------------------------------------
# Substrate stores every external actor/tag snapshot under
# <location>/atespaces/<atespace>/{actors,tags}/... (tenant prefixes such as
# kagent/ under one bucket). Snapshot lifecycle (tag copies, deletes of
# snapshots nothing references) is owned by ate-api-server, so no expiry rule;
# no versioning (deleted snapshots must really go).
resource "aws_s3_bucket" "substrate_snapshots" {
  bucket        = local.substrate_snapshots_bucket
  force_destroy = var.substrate_snapshots_force_destroy
  tags          = var.tags
}

resource "aws_s3_bucket_ownership_controls" "substrate_snapshots" {
  bucket = aws_s3_bucket.substrate_snapshots.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "substrate_snapshots" {
  bucket = aws_s3_bucket.substrate_snapshots.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "substrate_snapshots" {
  bucket                  = aws_s3_bucket.substrate_snapshots.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "substrate_snapshots" {
  bucket = aws_s3_bucket.substrate_snapshots.id
  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 2
    }
  }
}

data "aws_iam_policy_document" "substrate_snapshots_bucket" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]
    resources = [
      aws_s3_bucket.substrate_snapshots.arn,
      "${aws_s3_bucket.substrate_snapshots.arn}/*",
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

resource "aws_s3_bucket_policy" "substrate_snapshots" {
  bucket = aws_s3_bucket.substrate_snapshots.id
  policy = data.aws_iam_policy_document.substrate_snapshots_bucket.json

  depends_on = [aws_s3_bucket_public_access_block.substrate_snapshots]
}

# --- Agent Substrate sandbox assets (S3) ------------------------------------
# Read-only to the cluster (atelet); written only by the operator's mirror
# script. Versioned so an overwritten/deleted asset can be recovered — atelet
# verifies every asset against the SandboxConfig's sha256 anyway.
resource "aws_s3_bucket" "substrate_assets" {
  bucket        = local.substrate_assets_bucket
  force_destroy = var.substrate_snapshots_force_destroy
  tags          = var.tags
}

resource "aws_s3_bucket_ownership_controls" "substrate_assets" {
  bucket = aws_s3_bucket.substrate_assets.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_versioning" "substrate_assets" {
  bucket = aws_s3_bucket.substrate_assets.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "substrate_assets" {
  bucket = aws_s3_bucket.substrate_assets.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "substrate_assets" {
  bucket                  = aws_s3_bucket.substrate_assets.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

data "aws_iam_policy_document" "substrate_assets_bucket" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]
    resources = [
      aws_s3_bucket.substrate_assets.arn,
      "${aws_s3_bucket.substrate_assets.arn}/*",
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

resource "aws_s3_bucket_policy" "substrate_assets" {
  bucket = aws_s3_bucket.substrate_assets.id
  policy = data.aws_iam_policy_document.substrate_assets_bucket.json

  depends_on = [aws_s3_bucket_public_access_block.substrate_assets]
}

# ate-api-server's object-store control plugin: lists, copies (multipart
# UploadPartCopy for large snapshots) and deletes whole snapshots.
data "aws_iam_policy_document" "substrate_api_server" {
  statement {
    effect    = "Allow"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation", "s3:ListBucketMultipartUploads"]
    resources = [aws_s3_bucket.substrate_snapshots.arn]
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
    resources = ["${aws_s3_bucket.substrate_snapshots.arn}/*"]
  }
}

module "substrate_api_server_role" {
  source = "../pod-identity-role"

  cluster_name    = module.eks.cluster_name
  role_name       = "${var.name_prefix}-substrate-api-server"
  namespace       = local.substrate_namespace
  service_account = "ate-api-server"
  policy_json     = data.aws_iam_policy_document.substrate_api_server.json
  tags            = var.tags

  depends_on = [module.eks_addons]
}

# atelet's node object-store plugin uploads and fetches snapshot files (never
# deletes them) and READS sandbox assets (no write/list on the assets bucket),
# and the node's ecr-credential-provider — exec'd by atelet with atelet's
# environment, i.e. this role — pulls ACTOR images (only the kagent harness
# runtime repos) from this environment's ECR mirror.
data "aws_iam_policy_document" "substrate_atelet" {
  statement {
    effect    = "Allow"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = [aws_s3_bucket.substrate_snapshots.arn]
  }
  statement {
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:AbortMultipartUpload",
      "s3:ListMultipartUploadParts",
    ]
    resources = ["${aws_s3_bucket.substrate_snapshots.arn}/*"]
  }
  statement {
    sid       = "SandboxAssetsRead"
    effect    = "Allow"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.substrate_assets.arn}/*"]
  }
  statement {
    sid       = "EcrAuth"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }
  statement {
    sid     = "EcrPullMirror"
    effect  = "Allow"
    actions = ["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:BatchCheckLayerAvailability"]
    resources = [
      for repo in local.substrate_actor_image_repos :
      "arn:${local.partition}:ecr:${var.region}:${local.account_id}:repository/${var.name_prefix}/${repo}"
    ]
  }
}

module "substrate_atelet_role" {
  source = "../pod-identity-role"

  cluster_name    = module.eks.cluster_name
  role_name       = "${var.name_prefix}-substrate-atelet"
  namespace       = local.substrate_namespace
  service_account = "atelet"
  policy_json     = data.aws_iam_policy_document.substrate_atelet.json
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
  # S3A's getFileStatus HEADs the bare key "spark-events" before listing the
  # prefix; HeadObject is authorized as s3:GetObject, and a 403 there is fatal.
  statement {
    effect    = "Allow"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.spark_lakehouse.arn}/spark-events"]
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
