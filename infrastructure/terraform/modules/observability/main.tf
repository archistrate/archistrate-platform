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
# ---------------------------------------------------------------------------

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
}

# --- Amazon Managed Service for Prometheus ------------------------------------
resource "aws_cloudwatch_log_group" "amp" {
  name              = "/aws/prometheus/${var.name_prefix}"
  retention_in_days = var.log_retention_days
  tags              = var.tags
}

resource "aws_prometheus_workspace" "this" {
  alias = var.name_prefix

  logging_configuration {
    log_group_arn = "${aws_cloudwatch_log_group.amp.arn}:*"
  }

  tags = var.tags
}

resource "aws_prometheus_scraper" "this" {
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
      workspace_arn = aws_prometheus_workspace.this.arn
    }
  }

  scrape_configuration = templatefile("${path.module}/templates/scrape-config.yaml.tftpl", {
    cluster_name    = var.cluster_name
    scrape_interval = var.scrape_interval
  })

  tags = var.tags
}

resource "aws_prometheus_rule_group_namespace" "kubernetes_baseline" {
  name         = "kubernetes-baseline"
  workspace_id = aws_prometheus_workspace.this.id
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
  statement {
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
      values   = [aws_prometheus_workspace.this.arn]
    }
  }
}

resource "aws_sns_topic_policy" "alerts" {
  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.alerts_topic.json
}

resource "aws_prometheus_alert_manager_definition" "this" {
  workspace_id = aws_prometheus_workspace.this.id
  definition = templatefile("${path.module}/templates/alertmanager.yaml.tftpl", {
    topic_arn = aws_sns_topic.alerts.arn
    region    = var.region
  })

  depends_on = [aws_sns_topic_policy.alerts]
}

# --- Amazon Managed Grafana ----------------------------------------------------
data "aws_iam_policy_document" "grafana_assume" {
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
  name               = "${var.name_prefix}-grafana"
  assume_role_policy = data.aws_iam_policy_document.grafana_assume.json
  tags               = var.tags
}

resource "aws_iam_role_policy_attachment" "grafana_cloudwatch" {
  role       = aws_iam_role.grafana.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AmazonGrafanaCloudWatchAccess"
}

# Scoped to this env's workspace (the managed AmazonPrometheusQueryAccess is "*").
data "aws_iam_policy_document" "grafana" {
  statement {
    sid       = "DiscoverWorkspaces"
    actions   = ["aps:ListWorkspaces"]
    resources = ["*"]
  }
  statement {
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
    resources = [aws_prometheus_workspace.this.arn]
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
  name   = "${var.name_prefix}-grafana"
  role   = aws_iam_role.grafana.id
  policy = data.aws_iam_policy_document.grafana.json
}

resource "aws_grafana_workspace" "this" {
  name                      = var.name_prefix
  description               = "${var.name_prefix} observability (AMP + CloudWatch)"
  grafana_version           = var.grafana_version
  account_access_type       = "CURRENT_ACCOUNT"
  authentication_providers  = var.grafana_authentication_providers
  permission_type           = "CUSTOMER_MANAGED"
  role_arn                  = aws_iam_role.grafana.arn
  data_sources              = ["PROMETHEUS", "CLOUDWATCH"]
  notification_destinations = ["SNS"]

  configuration = jsonencode({
    plugins         = { pluginAdminEnabled = false }
    unifiedAlerting = { enabled = true }
  })

  tags = var.tags
}

resource "aws_grafana_role_association" "this" {
  for_each = { for role, ids in var.grafana_role_group_ids : role => ids if length(ids) > 0 }

  workspace_id = aws_grafana_workspace.this.id
  role         = each.key
  group_ids    = each.value
}
