variable "name" {
  description = "Name prefix for the VPC and its subnets (e.g. archistrate-dev)."
  type        = string
}

variable "cidr" {
  description = "CIDR block for the VPC."
  type        = string
  default     = "10.0.0.0/16"
}

variable "azs" {
  description = "Availability Zones to spread subnets across."
  type        = list(string)
}

variable "private_subnet_cidrs" {
  description = "CIDR blocks for the private (node/workload) subnets, one per AZ."
  type        = list(string)
}

variable "public_subnet_cidrs" {
  description = "CIDR blocks for the public (load balancer) subnets, one per AZ."
  type        = list(string)
}

variable "cluster_name" {
  description = "EKS cluster name, used for the kubernetes.io/cluster subnet discovery tags."
  type        = string
}

variable "single_nat_gateway" {
  description = "Use a single NAT gateway (cheaper, dev) instead of one per AZ (HA, prod)."
  type        = bool
  default     = true
}

variable "tags" {
  description = "Tags applied to all resources."
  type        = map(string)
  default     = {}
}
