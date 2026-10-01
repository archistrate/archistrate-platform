output "repository_urls" {
  description = "Map of short image name -> ECR repository URL."
  value       = { for name, repo in aws_ecr_repository.this : name => repo.repository_url }
}

output "registry_id" {
  description = "The AWS account/registry ID hosting the repositories."
  value       = try(values(aws_ecr_repository.this)[0].registry_id, null)
}
