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

output "oidc_provider_arn" {
  description = "IRSA OIDC provider ARN (fallback to Pod Identity)."
  value       = module.platform.oidc_provider_arn
}

output "observability" {
  description = "AMP / AMG endpoints and the alert SNS topic."
  value       = module.platform.observability
}
