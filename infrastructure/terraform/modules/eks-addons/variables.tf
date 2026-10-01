variable "cluster_name" {
  description = "EKS cluster name to install the managed addons into."
  type        = string
}

variable "addon_versions" {
  description = "Optional explicit addon versions keyed by addon name; omitted addons use the cluster's default/most-recent compatible version."
  type        = map(string)
  default     = {}
}

variable "tags" {
  description = "Tags applied to the addons."
  type        = map(string)
  default     = {}
}
