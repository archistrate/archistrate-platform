# ---------------------------------------------------------------------------
# ECR module — one private repository per mirrored image (`<prefix>/<name>`).
#
# These are the dev/prod analog of the GHCR mirror used on kind. The image refs
# in the environment values files
# (e.g. <account>.dkr.ecr.<region>.amazonaws.com/archistrate-dev/external-secrets)
# resolve to these repositories. Pull auth on EKS is node-level: the managed
# node role carries AmazonEC2ContainerRegistryReadOnly.
# ---------------------------------------------------------------------------

resource "aws_ecr_repository" "this" {
  for_each             = toset(var.repository_names)
  name                 = "${var.prefix}/${each.value}"
  image_tag_mutability = var.image_tag_mutability
  force_delete         = var.force_delete

  image_scanning_configuration {
    scan_on_push = var.scan_on_push
  }

  encryption_configuration {
    encryption_type = "AES256"
  }

  tags = merge(var.tags, { Name = "${var.prefix}/${each.value}" })
}

# Expire untagged images so the registry does not accumulate orphaned layers.
resource "aws_ecr_lifecycle_policy" "this" {
  for_each   = aws_ecr_repository.this
  repository = each.value.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Expire untagged images"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = var.untagged_expiry_days
        }
        action = { type = "expire" }
      }
    ]
  })
}
