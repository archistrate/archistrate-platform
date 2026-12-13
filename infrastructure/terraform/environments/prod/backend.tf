# ===========================================================================
# Remote state backend — prod.
#
# DISABLED BY DEFAULT (local state) so this root validates offline. To switch to
# the shared S3 backend: apply global/remote-state once, uncomment below, then
# `terraform init -migrate-state`. The S3 backend requires literal values.
# ===========================================================================

# terraform {
#   backend "s3" {
#     bucket         = "archistrate-terraform-state"
#     key            = "environments/prod/terraform.tfstate"
#     region         = "us-east-1"
#     dynamodb_table = "archistrate-terraform-locks"
#     encrypt        = true
#   }
# }
