# ===========================================================================
# Remote state backend — dev.
#
# DISABLED BY DEFAULT: this root uses LOCAL state so `terraform init/plan/
# validate` work offline, with no AWS credentials and before the state bucket
# exists. To switch to the shared S3 backend:
#   1. Create the bucket + lock table once: apply global/remote-state.
#   2. Uncomment the block below (fill in the real bucket name if you changed it).
#   3. terraform init -migrate-state
#
# The S3 backend does NOT accept variables/locals — the values must be literals.
# ===========================================================================

# terraform {
#   backend "s3" {
#     bucket         = "archistrate-terraform-state"
#     key            = "environments/dev/terraform.tfstate"
#     region         = "us-east-1"
#     dynamodb_table = "archistrate-terraform-locks"
#     encrypt        = true
#   }
# }
