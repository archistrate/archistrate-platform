variable "cluster_name" {
  description = "EKS cluster name to install the managed addons into."
  type        = string
}

variable "addon_versions" {
  description = "Optional explicit addon versions keyed by addon name; omitted addons use the cluster's default/most-recent compatible version."
  type        = map(string)
  default     = {}
}

variable "install_prometheus_exporters" {
  description = "Install the kube-state-metrics and prometheus-node-exporter community add-ons (needed by the AMP managed scraper; the in-cluster kube-prometheus-stack ships its own)."
  type        = bool
  default     = true
}

variable "tags" {
  description = "Tags applied to the addons."
  type        = map(string)
  default     = {}
}
