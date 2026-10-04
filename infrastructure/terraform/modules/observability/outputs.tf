output "prometheus_workspace_id" {
  description = "AMP workspace ID."
  value       = aws_prometheus_workspace.this.id
}

output "prometheus_workspace_arn" {
  description = "AMP workspace ARN."
  value       = aws_prometheus_workspace.this.arn
}

output "prometheus_endpoint" {
  description = "AMP workspace Prometheus endpoint (append api/v1/query or api/v1/remote_write)."
  value       = aws_prometheus_workspace.this.prometheus_endpoint
}

output "prometheus_scraper_id" {
  description = "AMP managed scraper ID."
  value       = aws_prometheus_scraper.this.id
}

output "grafana_workspace_id" {
  description = "AMG workspace ID."
  value       = aws_grafana_workspace.this.id
}

output "grafana_endpoint" {
  description = "AMG workspace URL."
  value       = "https://${aws_grafana_workspace.this.endpoint}"
}

output "grafana_role_arn" {
  description = "IAM role the AMG workspace uses to read its data sources."
  value       = aws_iam_role.grafana.arn
}

output "alerts_sns_topic_arn" {
  description = "SNS topic AMP Alertmanager and Grafana alerting publish to."
  value       = aws_sns_topic.alerts.arn
}
