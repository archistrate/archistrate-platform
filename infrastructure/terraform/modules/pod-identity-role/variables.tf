variable "cluster_name" {
  description = "EKS cluster name the Pod Identity association is created against."
  type        = string
}

variable "role_name" {
  description = "IAM role name (e.g. archistrate-dev-external-secrets)."
  type        = string
}

variable "namespace" {
  description = "Kubernetes namespace of the ServiceAccount to bind."
  type        = string
}

variable "service_account" {
  description = "Kubernetes ServiceAccount name to bind to this role."
  type        = string
}

variable "policy_json" {
  description = "Inline IAM policy document (JSON) granting this workload's permissions. Leave null to attach only managed policies."
  type        = string
  default     = null
}

variable "managed_policy_arns" {
  description = "AWS managed policy ARNs to attach to the role."
  type        = list(string)
  default     = []
}

variable "tags" {
  description = "Tags applied to the role."
  type        = map(string)
  default     = {}
}
