# ---------------------------------------------------------------------------
# observability — AWS-managed Prometheus + Grafana for one EKS cluster.
#
#   AMP workspace    — Prometheus-compatible TSDB (HA, 150-day retention),
#                      with alerting rules + Alertmanager -> SNS.
#   AMP scraper      — agentless managed collector inside the VPC. Its EKS
#                      access entry is created by AMP (cluster auth mode API*),
#                      so no in-cluster RBAC or Prometheus server is deployed.
#   AMG workspace    — Grafana with a customer-managed, least-privilege IAM
#                      role (AMP query + CloudWatch read + SNS alerting).
#
# The exporters it scrapes (kube-state-metrics, node-exporter) and the Metrics
# API (metrics-server) are EKS community add-ons in the eks-addons module.
#
# Both managed services are optional (enable_managed_prometheus /
# enable_managed_grafana). With them off, the GitOps monitoring tier runs
# kube-prometheus-stack + Grafana (Keycloak SSO) in the cluster instead; the
# KMS-encrypted SNS alert topic below is ALWAYS created — it is the in-cluster
# Alertmanager's destination too (Pod Identity role in the platform module).
# ---------------------------------------------------------------------------

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  amp_count  = var.enable_managed_prometheus ? 1 : 0
  amg_count  = var.enable_managed_grafana ? 1 : 0
}

# --- Amazon Managed Service for Prometheus ------------------------------------
resource "aws_cloudwatch_log_group" "amp" {
  count = local.amp_count

  name              = "/aws/prometheus/${var.name_prefix}"
  retention_in_days = var.log_retention_days
  tags              = var.tags
}

resource "aws_prometheus_workspace" "this" {
  count = local.amp_count

  alias = var.name_prefix

  logging_configuration {
    log_group_arn = "${aws_cloudwatch_log_group.amp[0].arn}:*"
  }

  tags = var.tags
}

resource "aws_prometheus_scraper" "this" {
  count = local.amp_count

  alias = var.name_prefix

  source {
    eks {
      cluster_arn        = var.cluster_arn
      subnet_ids         = var.scraper_subnet_ids
      security_group_ids = var.scraper_security_group_ids
    }
  }

  destination {
    amp {
      workspace_arn = aws_prometheus_workspace.this[0].arn
    }
  }

  scrape_configuration = templatefile("${path.module}/templates/scrape-config.yaml.tftpl", {
    cluster_name    = var.cluster_name
    scrape_interval = var.scrape_interval
  })

  tags = var.tags
}

resource "aws_prometheus_rule_group_namespace" "kubernetes_baseline" {
  count = local.amp_count

  name         = "kubernetes-baseline"
  workspace_id = aws_prometheus_workspace.this[0].id
  data         = file("${path.module}/rules/kubernetes-baseline.yaml")
  tags         = var.tags
}

# --- Alert routing: AMP Alertmanager / Grafana -> SNS (encrypted) -------------
# Subscribe on-call tooling (PagerDuty, Slack via Chatbot, email) to the topic;
# the `severity` message attribute supports per-subscription filter policies.
data "aws_iam_policy_document" "alerts_kms" {
  statement {
    sid       = "AccountAdmin"
    actions   = ["kms:*"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = ["arn:${local.partition}:iam::${local.account_id}:root"]
    }
  }
  dynamic "statement" {
    for_each = var.enable_managed_prometheus ? [1] : []
    content {
      sid       = "AmpPublishEncrypted"
      actions   = ["kms:GenerateDataKey*", "kms:Decrypt"]
      resources = ["*"]
      principals {
        type        = "Service"
        identifiers = ["aps.amazonaws.com"]
      }
      condition {
        test     = "StringEquals"
        variable = "aws:SourceAccount"
        values   = [local.account_id]
      }
    }
  }
}

resource "aws_kms_key" "alerts" {
  description         = "${var.name_prefix} observability alert topic"
  enable_key_rotation = true
  policy              = data.aws_iam_policy_document.alerts_kms.json
  tags                = var.tags
}

resource "aws_kms_alias" "alerts" {
  name          = "alias/${var.name_prefix}-alerts"
  target_key_id = aws_kms_key.alerts.key_id
}

resource "aws_sns_topic" "alerts" {
  name              = "${var.name_prefix}-alerts"
  kms_master_key_id = aws_kms_key.alerts.arn
  tags              = var.tags
}

data "aws_iam_policy_document" "alerts_topic" {
  count = local.amp_count

  statement {
    sid       = "AmpAlertmanagerPublish"
    actions   = ["sns:Publish", "sns:GetTopicAttributes"]
    resources = [aws_sns_topic.alerts.arn]
    principals {
      type        = "Service"
      identifiers = ["aps.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_prometheus_workspace.this[0].arn]
    }
  }
}

resource "aws_sns_topic_policy" "alerts" {
  count = local.amp_count

  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.alerts_topic[0].json
}

resource "aws_prometheus_alert_manager_definition" "this" {
  count = local.amp_count

  workspace_id = aws_prometheus_workspace.this[0].id
  definition = templatefile("${path.module}/templates/alertmanager.yaml.tftpl", {
    topic_arn = aws_sns_topic.alerts.arn
    region    = var.region
  })

  depends_on = [aws_sns_topic_policy.alerts]
}

# --- Amazon Managed Grafana ----------------------------------------------------
data "aws_iam_policy_document" "grafana_assume" {
  count = local.amg_count

  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["grafana.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "grafana" {
  count = local.amg_count

  name               = "${var.name_prefix}-grafana"
  assume_role_policy = data.aws_iam_policy_document.grafana_assume[0].json
  tags               = var.tags
}

resource "aws_iam_role_policy_attachment" "grafana_cloudwatch" {
  count = local.amg_count

  role       = aws_iam_role.grafana[0].name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AmazonGrafanaCloudWatchAccess"
}

# Scoped to this env's workspace (the managed AmazonPrometheusQueryAccess is "*").
data "aws_iam_policy_document" "grafana" {
  count = local.amg_count

  # AMP data source only when the AMP workspace exists.
  dynamic "statement" {
    for_each = var.enable_managed_prometheus ? [1] : []
    content {
      sid       = "DiscoverWorkspaces"
      actions   = ["aps:ListWorkspaces"]
      resources = ["*"]
    }
  }
  dynamic "statement" {
    for_each = var.enable_managed_prometheus ? [1] : []
    content {
      sid = "QueryWorkspace"
      actions = [
        "aps:DescribeWorkspace",
        "aps:QueryMetrics",
        "aps:GetLabels",
        "aps:GetSeries",
        "aps:GetMetricMetadata",
        "aps:ListRules",
        "aps:ListAlertManagerSilences",
        "aps:ListAlertManagerAlerts",
        "aps:GetAlertManagerStatus",
        "aps:ListAlertManagerAlertGroups",
        "aps:PutAlertManagerSilences",
        "aps:DeleteAlertManagerSilence",
      ]
      resources = [aws_prometheus_workspace.this[0].arn]
    }
  }
  statement {
    sid       = "PublishAlerts"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]
  }
  statement {
    sid       = "EncryptAlerts"
    actions   = ["kms:GenerateDataKey*", "kms:Decrypt"]
    resources = [aws_kms_key.alerts.arn]
  }
}

resource "aws_iam_role_policy" "grafana" {
  count = local.amg_count

  name   = "${var.name_prefix}-grafana"
  role   = aws_iam_role.grafana[0].id
  policy = data.aws_iam_policy_document.grafana[0].json
}

resource "aws_grafana_workspace" "this" {
  count = local.amg_count

  name                      = var.name_prefix
  description               = "${var.name_prefix} observability (AMP + CloudWatch)"
  grafana_version           = var.grafana_version
  account_access_type       = "CURRENT_ACCOUNT"
  authentication_providers  = var.grafana_authentication_providers
  permission_type           = "CUSTOMER_MANAGED"
  role_arn                  = aws_iam_role.grafana[0].arn
  data_sources              = var.enable_managed_prometheus ? ["PROMETHEUS", "CLOUDWATCH"] : ["CLOUDWATCH"]
  notification_destinations = ["SNS"]

  configuration = jsonencode({
    plugins         = { pluginAdminEnabled = false }
    unifiedAlerting = { enabled = true }
  })

  tags = var.tags
}

resource "aws_grafana_role_association" "this" {
  for_each = var.enable_managed_grafana ? { for role, ids in var.grafana_role_group_ids : role => ids if length(ids) > 0 } : {}

  workspace_id = aws_grafana_workspace.this[0].id
  role         = each.key
  group_ids    = each.value
}
