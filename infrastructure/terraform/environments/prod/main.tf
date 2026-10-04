# ===========================================================================
# prod environment root — thin wrapper over the `platform` composition module.
#
# Mirrors environments/dev with production-sized inputs: HA NAT gateways, larger
# node group, immutable ECR tags, no force-delete. The corresponding GitOps tree
# (infrastructure/environments/prod) is still the legacy/placeholder shape —
# migrate it to the ApplicationSet structure (like dev) before using this.
# ===========================================================================

locals {
  name_prefix = "devenv-prod"
  region      = "us-east-1"

  tags = {
    Project     = "devenv"
    Environment = "prod"
    ManagedBy   = "terraform"
  }

  azs                  = ["us-east-1a", "us-east-1b", "us-east-1c"]
  vpc_cidr             = "10.30.0.0/16"
  private_subnet_cidrs = ["10.30.0.0/20", "10.30.16.0/20", "10.30.32.0/20"]
  public_subnet_cidrs  = ["10.30.48.0/24", "10.30.49.0/24", "10.30.50.0/24"]
  single_nat_gateway   = false # prod: one NAT gateway per AZ (HA).

  node_groups = {
    general = {
      instance_types = ["m6i.xlarge"]
      capacity_type  = "ON_DEMAND"
      desired_size   = 3
      min_size       = 3
      max_size       = 9
      disk_size      = 100
      labels         = { "workload" = "general" }
    }
  }

  ecr_repositories = [
    "argo-cd",
    "external-secrets",
    "cloudnative-pg",
    "postgresql",
    "keycloak",
    "keycloak-operator",
    "strimzi-kafka-operator",
    "strimzi-kafka",
    "kagent-app",
    "kagent-skills-init",
    "kagent-controller",
    "kagent-ui",
    "kagent-tools",
    "kmcp-controller",
    "kagent-postgres",
    "oauth2-proxy",
    "grafana-mcp",
    "querydoc",
    "agentgateway-controller",
    "agentgateway",
    "argo-workflows-crdinstaller",
    "workflow-controller",
    "argoexec",
    "argocli",
    "argo-events",
    "nats",
    "prometheus-nats-exporter",
    "nats-server-config-reloader",
  ]

  # Amazon Managed Grafana access: IAM Identity Center group IDs per role.
  grafana_role_group_ids = {
    ADMIN  = []
    EDITOR = []
    VIEWER = []
  }
}

module "platform" {
  source = "../../modules/platform"

  name_prefix        = local.name_prefix
  region             = local.region
  kubernetes_version = "1.31"

  vpc_cidr             = local.vpc_cidr
  azs                  = local.azs
  private_subnet_cidrs = local.private_subnet_cidrs
  public_subnet_cidrs  = local.public_subnet_cidrs
  single_nat_gateway   = local.single_nat_gateway

  # Lock down the public API endpoint in prod (replace with your admin CIDRs).
  endpoint_public_access = true
  public_access_cidrs    = ["0.0.0.0/0"]
  node_groups            = local.node_groups

  ecr_repositories         = local.ecr_repositories
  ecr_image_tag_mutability = "IMMUTABLE"
  ecr_force_delete         = false

  secrets_manager_prefix = local.name_prefix

  observability_log_retention_days = 365
  grafana_role_group_ids           = local.grafana_role_group_ids

  tags = local.tags
}
