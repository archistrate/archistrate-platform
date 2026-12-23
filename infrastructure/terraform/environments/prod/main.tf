# ===========================================================================
# prod environment root — thin wrapper over the `platform` composition module.
#
# Mirrors environments/dev with production-sized inputs: HA NAT gateways, larger
# node groups (general + dedicated opensearch), immutable ECR tags, no
# force-delete. The corresponding GitOps tree is infrastructure/environments/prod
# (same ApplicationSet structure as dev).
# ===========================================================================

locals {
  name_prefix = "archistrate-prod"
  region      = "us-east-1"

  tags = {
    Project     = "archistrate"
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
    # Dedicated memory-optimised group for OpenSearch (3 managers + 3 data
    # nodes, one of each per AZ). Only pods tolerating dedicated=opensearch land
    # here; the AL2023 AMI provides vm.max_map_count=524288. Must match the
    # nodeSelector/tolerations in environments/prod/opensearch/cluster-values.yaml.
    opensearch = {
      instance_types = ["r6i.xlarge"]
      capacity_type  = "ON_DEMAND"
      desired_size   = 3
      min_size       = 3
      max_size       = 6
      disk_size      = 50
      labels         = { "workload" = "opensearch" }
      taints = [{
        key    = "dedicated"
        value  = "opensearch"
        effect = "NO_SCHEDULE"
      }]
    }
    # Dedicated SPOT group for Spark EXECUTORS (scale-from-zero via
    # cluster-autoscaler; several instance types for Spot capacity). Executors
    # select it (nodeSelector workload=spark + toleration dedicated=spark) in
    # environments/prod/spark/manifests/argo-workflows/defaults.json; drivers
    # stay on the on-demand `general` group so a Spot reclaim never kills a job.
    # Executor decommissioning (spark.decommission.enabled) migrates shuffle/
    # cache blocks off a node on the Spot 2-minute notice.
    spark = {
      instance_types = ["m6i.2xlarge", "m6a.2xlarge", "m5.2xlarge"]
      capacity_type  = "SPOT"
      desired_size   = 0
      min_size       = 0
      max_size       = 20
      disk_size      = 100
      labels         = { "workload" = "spark" }
      taints = [{
        key    = "dedicated"
        value  = "spark"
        effect = "NO_SCHEDULE"
      }]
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
    # kagent 1.0 (actors run on Agent Substrate; the harness runtimes are
    # pulled by substrate's atelet by digest)
    "kagent-controller",
    "kagent-ui",
    "kagent-tools",
    "golang-adk",
    "kagent-claude-harness",
    "kagent-codex-harness",
    "oauth2-proxy",
    "agentgateway-controller",
    "agentgateway",
    # substrate product (Agent Substrate; substrate-bootstrap is platform-BUILT)
    "podcertcontroller",
    "atelet",
    "objectstore-plugin",
    "ateapi",
    "atecontroller",
    "ate-idp-server",
    "kubernetes-secrets",
    "ateworker-gvisor",
    "substrate-bootstrap",
    "argo-workflows-crdinstaller",
    "workflow-controller",
    "argoexec",
    "argocli",
    "argo-events",
    "nats",
    "prometheus-nats-exporter",
    "nats-server-config-reloader",
    # cert-manager product
    "cert-manager-controller",
    "cert-manager-webhook",
    "cert-manager-cainjector",
    "cert-manager-startupapicheck",
    "cert-manager-acmesolver",
    "trust-manager",
    # opensearch product (opensearch + opensearch-mcp-server are platform-BUILT
    # images: push the CI build, not the upstream tag)
    "opensearch",
    "opensearch-dashboards",
    "opensearch-operator",
    "opensearch-mcp-server",
    "data-prepper",
    "busybox",
    "python",
    # spark product (spark is platform-BUILT: push the CI build, not upstream)
    "spark-kubernetes-operator",
    "spark",
    # clickhouse product (images/clickhouse/images.yaml)
    "clickhouse-operator",
    "clickhouse-server",
    "clickhouse-keeper",
    "grafana-clickhouse-datasource", # platform-BUILT: push the CI build
    # polaris product
    "polaris",
    "polaris-admin-tool",
    # monitoring product (kube-prometheus-stack; images/monitoring/images.yaml)
    "prometheus-operator",
    "prometheus-config-reloader",
    "prometheus",
    "alertmanager",
    "grafana",
    "k8s-sidecar",
    "kube-state-metrics",
    "node-exporter",
    # jaeger product (images/jaeger/images.yaml; oauth2-proxy is listed above).
    # No IAM: traces live in the in-cluster OpenSearch (mTLS), not an AWS API.
    "jaeger",
    # agentregistry product (images/agentregistry/images.yaml; oauth2-proxy and
    # postgresql are listed above). No IAM: it calls no AWS API (its database is
    # an in-cluster CNPG cluster).
    "agentregistry-server",
  ]

  # Amazon Managed Grafana access: IAM Identity Center group IDs per role.
  # Only used when enable_managed_grafana = true (off: Grafana runs in the
  # cluster with Keycloak SSO — infrastructure/environments/<env>/monitoring).
  grafana_role_group_ids = {
    ADMIN  = []
    EDITOR = []
    VIEWER = []
  }
}

module "platform" {
  source = "../../modules/platform"

  name_prefix = local.name_prefix
  region      = local.region
  # >= 1.37: Agent Substrate needs PodCertificateRequest + ClusterTrustBundle,
  # GA and served by default from 1.37 (EKS cannot enable beta APIs or feature
  # gates). Also satisfies the Spark operator's >= 1.34. An existing cluster
  # upgrades one minor at a time (1.34 -> 1.35 -> 1.36 -> 1.37).
  kubernetes_version = "1.37"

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

  opensearch_snapshots_force_destroy = false
  clickhouse_backups_force_destroy   = false
  substrate_snapshots_force_destroy  = false

  # Metrics/dashboards run IN the cluster (GitOps monitoring tier:
  # kube-prometheus-stack + Grafana with Keycloak SSO); AMP + AMG are off. The
  # alert SNS topic stays — the in-cluster Alertmanager publishes to it.
  enable_managed_prometheus        = false
  enable_managed_grafana           = false
  observability_log_retention_days = 365
  grafana_role_group_ids           = local.grafana_role_group_ids

  tags = local.tags
}
