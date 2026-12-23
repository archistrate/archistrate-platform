variable "name_prefix" {
  description = "Resource name prefix (e.g. archistrate-dev)."
  type        = string
}

variable "region" {
  description = "AWS region."
  type        = string
}

variable "kubernetes_version" {
  description = "EKS control plane Kubernetes version."
  type        = string
  default     = "1.31"
}

# --- Networking -------------------------------------------------------------
variable "vpc_cidr" {
  description = "VPC CIDR block."
  type        = string
  default     = "10.0.0.0/16"
}

variable "azs" {
  description = "Availability Zones to spread subnets across."
  type        = list(string)
}

variable "private_subnet_cidrs" {
  description = "Private (node/workload) subnet CIDRs, one per AZ."
  type        = list(string)
}

variable "public_subnet_cidrs" {
  description = "Public (load balancer) subnet CIDRs, one per AZ."
  type        = list(string)
}

variable "single_nat_gateway" {
  description = "Single NAT gateway (dev) vs one per AZ (prod HA)."
  type        = bool
  default     = true
}

# --- Control plane / nodes --------------------------------------------------
variable "endpoint_public_access" {
  description = "Expose the Kubernetes API endpoint publicly."
  type        = bool
  default     = true
}

variable "public_access_cidrs" {
  description = "CIDRs allowed to reach the public API endpoint."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "node_groups" {
  description = "Managed node groups keyed by name (see modules/eks for ami_type/taints semantics)."
  type = map(object({
    instance_types = list(string)
    capacity_type  = optional(string, "ON_DEMAND")
    ami_type       = optional(string, "AL2023_x86_64_STANDARD")
    desired_size   = number
    min_size       = number
    max_size       = number
    disk_size      = optional(number, 50)
    labels         = optional(map(string), {})
    taints = optional(list(object({
      key    = string
      value  = optional(string)
      effect = string
    })), [])
  }))
}

# --- ECR --------------------------------------------------------------------
variable "ecr_repositories" {
  description = "Short image names to create ECR repositories for."
  type        = list(string)
}

variable "ecr_image_tag_mutability" {
  description = "IMMUTABLE or MUTABLE for the ECR repositories."
  type        = string
  default     = "IMMUTABLE"
}

variable "ecr_force_delete" {
  description = "Allow deleting non-empty ECR repositories (dev convenience)."
  type        = bool
  default     = false
}

# --- OpenSearch ---------------------------------------------------------------
variable "opensearch_snapshots_force_destroy" {
  description = "Allow destroying the OpenSearch snapshot bucket while it still holds snapshots (dev convenience; keep false in prod)."
  type        = bool
  default     = false
}

# --- ClickHouse ----------------------------------------------------------------
variable "clickhouse_backups_force_destroy" {
  description = "Allow destroying the ClickHouse backup bucket while it still holds backups (dev convenience; keep false in prod)."
  type        = bool
  default     = false
}

# --- Agent Substrate -----------------------------------------------------------
variable "substrate_snapshots_force_destroy" {
  description = "Allow destroying the Agent Substrate snapshot (and mirrored sandbox assets) buckets while they still hold objects (dev convenience; keep false in prod)."
  type        = bool
  default     = false
}

variable "spark_lakehouse_force_destroy" {
  description = "Allow `terraform destroy` to delete the Spark/Polaris lakehouse bucket even if it still holds tables (dev only)."
  type        = bool
  default     = false
}

variable "spark_event_log_retention_days" {
  description = "S3 lifecycle expiry for Spark event logs under spark-events/ (backstop for the History Server cleaner)."
  type        = number
  default     = 30
}

# --- Secrets ----------------------------------------------------------------
variable "secrets_manager_prefix" {
  description = "AWS Secrets Manager name prefix the external-secrets role may read (e.g. archistrate-dev)."
  type        = string
}

# --- Observability ----------------------------------------------------------
variable "enable_managed_prometheus" {
  description = "Amazon Managed Prometheus (workspace, managed scraper, rules, Alertmanager) + the EKS exporter add-ons. false = the GitOps monitoring tier's in-cluster kube-prometheus-stack."
  type        = bool
  default     = false
}

variable "enable_managed_grafana" {
  description = "Amazon Managed Grafana workspace. false = the GitOps monitoring tier's in-cluster Grafana (Keycloak SSO, CNPG database)."
  type        = bool
  default     = false
}

variable "observability_log_retention_days" {
  description = "CloudWatch retention for AMP rule/alertmanager logs."
  type        = number
  default     = 30
}

variable "grafana_authentication_providers" {
  description = "Amazon Managed Grafana auth providers: AWS_SSO (IAM Identity Center) and/or SAML."
  type        = list(string)
  default     = ["AWS_SSO"]
}

variable "grafana_role_group_ids" {
  description = "IAM Identity Center group IDs per Grafana role (ADMIN, EDITOR, VIEWER)."
  type        = map(list(string))
  default     = {}
}

variable "tags" {
  description = "Tags applied to all resources."
  type        = map(string)
  default     = {}
}
