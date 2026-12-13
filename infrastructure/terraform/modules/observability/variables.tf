variable "name_prefix" {
  description = "Resource name prefix (e.g. archistrate-dev)."
  type        = string
}

variable "region" {
  description = "AWS region of the cluster, AMP workspace and SNS topic (must all match)."
  type        = string
}

variable "cluster_name" {
  description = "EKS cluster name (stamped as the `cluster` external label on every series)."
  type        = string
}

variable "cluster_arn" {
  description = "EKS cluster ARN the AMP managed scraper collects from."
  type        = string
}

variable "scraper_subnet_ids" {
  description = "Cluster subnets for the scraper ENIs (at least two AZs)."
  type        = list(string)
}

variable "scraper_security_group_ids" {
  description = "Security groups for the scraper ENIs (the EKS cluster security group)."
  type        = list(string)
}

variable "enable_managed_prometheus" {
  description = "Create the AMP workspace, managed scraper, rule group and AMP Alertmanager. Off when the GitOps monitoring tier runs kube-prometheus-stack in the cluster."
  type        = bool
  default     = true
}

variable "enable_managed_grafana" {
  description = "Create the Amazon Managed Grafana workspace (+ its IAM role and role associations). Off when the GitOps monitoring tier runs Grafana (Keycloak SSO) in the cluster."
  type        = bool
  default     = true
}

variable "scrape_interval" {
  description = "Prometheus scrape interval (AMP managed scrapers require >= 30s)."
  type        = string
  default     = "30s"
}

variable "log_retention_days" {
  description = "CloudWatch retention for the AMP workspace (rule/alertmanager) logs."
  type        = number
  default     = 30
}

variable "grafana_version" {
  description = "Amazon Managed Grafana version."
  type        = string
  default     = "10.4"
}

variable "grafana_authentication_providers" {
  description = "AMG authentication providers: AWS_SSO (IAM Identity Center) and/or SAML."
  type        = list(string)
  default     = ["AWS_SSO"]
}

variable "grafana_role_group_ids" {
  description = "IAM Identity Center group IDs per Grafana role (ADMIN, EDITOR, VIEWER)."
  type        = map(list(string))
  default     = {}

  validation {
    condition     = alltrue([for r in keys(var.grafana_role_group_ids) : contains(["ADMIN", "EDITOR", "VIEWER"], r)])
    error_message = "grafana_role_group_ids keys must be ADMIN, EDITOR or VIEWER."
  }
}

variable "tags" {
  description = "Tags applied to all resources."
  type        = map(string)
  default     = {}
}
