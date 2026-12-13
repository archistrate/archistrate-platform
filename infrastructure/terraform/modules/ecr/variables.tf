variable "prefix" {
  description = "Repository namespace prefix (e.g. archistrate-dev). Each repo is `<prefix>/<name>`."
  type        = string
}

variable "repository_names" {
  description = "Short image names to create repositories for (e.g. external-secrets, keycloak)."
  type        = list(string)
}

variable "image_tag_mutability" {
  description = "IMMUTABLE (recommended for prod) or MUTABLE."
  type        = string
  default     = "IMMUTABLE"
}

variable "scan_on_push" {
  description = "Enable ECR image scanning on push."
  type        = bool
  default     = true
}

variable "force_delete" {
  description = "Allow deleting repositories that still contain images (dev convenience)."
  type        = bool
  default     = false
}

variable "untagged_expiry_days" {
  description = "Expire untagged images after N days via a lifecycle policy."
  type        = number
  default     = 14
}

variable "tags" {
  description = "Tags applied to all repositories."
  type        = map(string)
  default     = {}
}
