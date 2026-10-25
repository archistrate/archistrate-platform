variable "cluster_name" {
  description = "EKS cluster name."
  type        = string
}

variable "kubernetes_version" {
  description = "EKS control plane Kubernetes version."
  type        = string
  default     = "1.31"
}

variable "subnet_ids" {
  description = "Subnet IDs for the EKS control plane ENIs and the managed node groups (typically the private subnets)."
  type        = list(string)
}

variable "endpoint_public_access" {
  description = "Expose the Kubernetes API endpoint publicly (dev). Set false + use private access for locked-down prod."
  type        = bool
  default     = true
}

variable "endpoint_private_access" {
  description = "Expose the Kubernetes API endpoint privately within the VPC."
  type        = bool
  default     = true
}

variable "public_access_cidrs" {
  description = "CIDRs allowed to reach the public API endpoint (lock down in prod)."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "node_groups" {
  description = <<-EOT
    Managed node groups keyed by name.
    ami_type defaults to the EKS-optimised Amazon Linux 2023 AMI, whose sysctl
    defaults (e.g. vm.max_map_count=524288, required >= 262144 by OpenSearch)
    the platform relies on. taints dedicate a group to one workload (e.g.
    OpenSearch: key "dedicated", value "opensearch", effect "NO_SCHEDULE"; the
    workload tolerates it and selects the group via its labels).
  EOT
  type = map(object({
    instance_types = list(string)
    capacity_type  = optional(string, "ON_DEMAND")
    ami_type       = optional(string, "AL2023_x86_64_STANDARD")
    desired_size   = number
    min_size       = number
    max_size       = number
    disk_size      = optional(number, 50)
    labels         = optional(map(string), {})
    taints = optional(list(object({
      key    = string
      value  = optional(string)
      effect = string
    })), [])
  }))

  validation {
    condition = alltrue(flatten([
      for ng in values(var.node_groups) : [
        for t in ng.taints : contains(["NO_SCHEDULE", "NO_EXECUTE", "PREFER_NO_SCHEDULE"], t.effect)
      ]
    ]))
    error_message = "node_groups[*].taints[*].effect must be NO_SCHEDULE, NO_EXECUTE or PREFER_NO_SCHEDULE."
  }
}

variable "enable_irsa" {
  description = "Create the IAM OIDC provider for IRSA (fallback to Pod Identity)."
  type        = bool
  default     = true
}

variable "tags" {
  description = "Tags applied to all resources."
  type        = map(string)
  default     = {}
}
