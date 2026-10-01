# ===========================================================================
# Remote-state bootstrap — run ONCE per AWS account, BEFORE any environment root.
#
# This root creates the S3 bucket (versioned, encrypted, public-access blocked)
# and the DynamoDB lock table that every environment's `backend "s3"` points at.
# It intentionally uses LOCAL state itself (chicken-and-egg: you cannot store the
# state backend's own state in the backend it is creating). Commit its small
# terraform.tfstate, or re-import if lost.
#
#   cd infrastructure/terraform/global/remote-state
#   terraform init && terraform apply
#
# Then uncomment the `backend "s3"` block in each environment root (backend.tf)
# and run `terraform init -migrate-state`.
# ===========================================================================

resource "aws_s3_bucket" "state" {
  bucket = var.state_bucket_name
  tags   = var.tags
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "aws:kms"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Native S3 state locking via DynamoDB. (Terraform >= 1.10 also supports
# lockfile-based S3 locking, but DynamoDB remains the broadly-compatible choice.)
resource "aws_dynamodb_table" "locks" {
  name         = var.lock_table_name
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "LockID"

  attribute {
    name = "LockID"
    type = "S"
  }

  tags = var.tags
}
