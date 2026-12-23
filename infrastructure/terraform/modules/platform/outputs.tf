output "cluster_name" {
  description = "EKS cluster name."
  value       = module.eks.cluster_name
}

output "cluster_endpoint" {
  description = "Kubernetes API server endpoint."
  value       = module.eks.cluster_endpoint
}

output "cluster_certificate_authority_data" {
  description = "Base64 cluster CA certificate."
  value       = module.eks.cluster_certificate_authority_data
}

output "cluster_oidc_issuer_url" {
  description = "Cluster OIDC issuer URL (= the `iss` of projected ServiceAccount tokens). OpenSearch's openid_kubernetes_auth_domain pins it (environments/<env>/opensearch/manifests/security/securityconfig.yaml)."
  value       = module.eks.oidc_provider_url
}

output "opensearch_snapshots_bucket" {
  description = "S3 bucket backing the OpenSearch snapshot repository platform-s3."
  value       = aws_s3_bucket.opensearch_snapshots.bucket
}

output "clickhouse_backups_bucket" {
  description = "S3 bucket of the ClickHouse backups (environments/<env>/clickhouse/manifests/backups)."
  value       = aws_s3_bucket.clickhouse_backups.bucket
}

output "substrate_snapshots_bucket" {
  description = "S3 bucket for Agent Substrate snapshots (substrate-values.yaml ateApi.snapshotLocation, kagent Harness snapshotPolicy.location)."
  value       = aws_s3_bucket.substrate_snapshots.bucket
}

output "substrate_assets_bucket" {
  description = "S3 bucket holding mirrored Agent Substrate sandbox assets (gVisor); substrate-values.yaml gvisorAssets.baseURL."
  value       = aws_s3_bucket.substrate_assets.bucket
}

output "oidc_provider_arn" {
  description = "IRSA OIDC provider ARN (fallback to Pod Identity)."
  value       = module.eks.oidc_provider_arn
}

output "vpc_id" {
  description = "VPC ID."
  value       = module.vpc.vpc_id
}

output "private_subnet_ids" {
  description = "Private subnet IDs."
  value       = module.vpc.private_subnet_ids
}

output "ecr_repository_urls" {
  description = "Map of short image name -> ECR repository URL."
  value       = module.ecr.repository_urls
}

output "workload_identity_role_arns" {
  description = "Pod Identity IAM role ARNs by workload."
  value = {
    external_secrets   = module.external_secrets_role.role_arn
    ebs_csi            = module.ebs_csi_role.role_arn
    aws_lb_controller  = module.aws_lb_controller_role.role_arn
    cluster_autoscaler = module.cluster_autoscaler_role.role_arn
    external_dns       = module.external_dns_role.role_arn
    argo_workflows     = module.argo_workflows_workflow_role.role_arn
    argo_server        = module.argo_workflows_server_role.role_arn
    opensearch         = module.opensearch_snapshots_role.role_arn
    clickhouse_server  = module.clickhouse_server_role.role_arn
    clickhouse_backup  = module.clickhouse_backup_job_role.role_arn
    spark              = module.spark_role.role_arn
    spark_history      = module.spark_history_role.role_arn
    polaris            = module.polaris_role.role_arn
    substrate_api      = module.substrate_api_server_role.role_arn
    substrate_atelet   = module.substrate_atelet_role.role_arn
    alertmanager       = module.alertmanager_role.role_arn
  }
}

output "argo_workflows_artifacts_bucket" {
  description = "S3 bucket backing the Argo Workflows artifact repository."
  value       = aws_s3_bucket.argo_workflows_artifacts.bucket
}

output "observability" {
  description = "AMP / AMG endpoints (null when disabled) and the alert SNS topic."
  value = {
    prometheus_workspace_id = module.observability.prometheus_workspace_id
    prometheus_endpoint     = module.observability.prometheus_endpoint
    prometheus_scraper_id   = module.observability.prometheus_scraper_id
    grafana_workspace_id    = module.observability.grafana_workspace_id
    grafana_endpoint        = module.observability.grafana_endpoint
    alerts_sns_topic_arn    = module.observability.alerts_sns_topic_arn
  }
}

output "spark_lakehouse_bucket" {
  description = "S3 bucket of the Spark/Polaris lakehouse (Iceberg warehouse/, Delta delta/, spark-events/, checkpoints/)."
  value       = aws_s3_bucket.spark_lakehouse.bucket
}

output "polaris_catalog_role_arn" {
  description = "IAM role Polaris assumes for catalog storage access + credential vending — paste into storageConfigInfo.roleArn of environments/<env>/polaris/manifests/config/files/polaris.json."
  value       = aws_iam_role.polaris_catalog.arn
}
