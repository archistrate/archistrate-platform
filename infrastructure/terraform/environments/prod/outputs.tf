output "cluster_name" {
  description = "EKS cluster name."
  value       = module.platform.cluster_name
}

output "cluster_endpoint" {
  description = "Kubernetes API server endpoint."
  value       = module.platform.cluster_endpoint
}

output "ecr_repository_urls" {
  description = "Map of short image name -> ECR repository URL."
  value       = module.platform.ecr_repository_urls
}

output "workload_identity_role_arns" {
  description = "Pod Identity IAM role ARNs by workload."
  value       = module.platform.workload_identity_role_arns
}

output "argo_workflows_artifacts_bucket" {
  description = "S3 bucket backing the Argo Workflows artifact repository."
  value       = module.platform.argo_workflows_artifacts_bucket
}

output "cluster_oidc_issuer_url" {
  description = "Cluster OIDC issuer URL — paste into the openid_kubernetes_auth_domain (required_issuer + jwks_uri) of environments/<env>/opensearch/manifests/security/securityconfig.yaml."
  value       = module.platform.cluster_oidc_issuer_url
}

output "substrate_snapshots_bucket" {
  description = "S3 bucket for Agent Substrate snapshots (keep substrate-values.yaml + the kagent Harness in sync)."
  value       = module.platform.substrate_snapshots_bucket
}

output "substrate_assets_bucket" {
  description = "S3 bucket for mirrored Agent Substrate sandbox assets (scripts/staging/mirror-substrate-assets.sh; substrate-values.yaml gvisorAssets.baseURL)."
  value       = module.platform.substrate_assets_bucket
}

output "opensearch_snapshots_bucket" {
  description = "S3 bucket backing the OpenSearch snapshot repository platform-s3."
  value       = module.platform.opensearch_snapshots_bucket
}

output "clickhouse_backups_bucket" {
  description = "S3 bucket of the ClickHouse backups."
  value       = module.platform.clickhouse_backups_bucket
}

output "oidc_provider_arn" {
  description = "IRSA OIDC provider ARN (fallback to Pod Identity)."
  value       = module.platform.oidc_provider_arn
}

output "observability" {
  description = "AMP / AMG endpoints (null when disabled) and the alert SNS topic."
  value       = module.platform.observability
}

output "spark_lakehouse_bucket" {
  description = "Spark/Polaris lakehouse bucket (must match the s3a:// and s3:// locations in environments/prod/{spark,polaris})."
  value       = module.platform.spark_lakehouse_bucket
}

output "polaris_catalog_role_arn" {
  description = "Role Polaris assumes for catalog storage + credential vending — storageConfigInfo.roleArn in environments/prod/polaris/manifests/config/files/polaris.json."
  value       = module.platform.polaris_catalog_role_arn
}
