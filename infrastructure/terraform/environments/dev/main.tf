# ===========================================================================
# dev environment root — thin wrapper over the `platform` composition module.
#
# All dev-specific configuration lives in the `locals` below (the env root IS
# the config). prod/ mirrors this file with production-sized inputs. There are
# no AWS credentials wired here yet; this validates/plans offline.
# ===========================================================================

locals {
  name_prefix = "archistrate-dev"
  region      = "us-east-1"

  tags = {
    Project     = "archistrate"
    Environment = "dev"
    ManagedBy   = "terraform"
  }

  # 3-AZ networking.
  azs                  = ["us-east-1a", "us-east-1b", "us-east-1c"]
  vpc_cidr             = "10.20.0.0/16"
  private_subnet_cidrs = ["10.20.0.0/20", "10.20.16.0/20", "10.20.32.0/20"]
  public_subnet_cidrs  = ["10.20.48.0/24", "10.20.49.0/24", "10.20.50.0/24"]
  single_nat_gateway   = true # dev: one NAT gateway to save cost.

  # Managed node group(s). Tagged for cluster-autoscaler discovery.
  node_groups = {
    general = {
      instance_types = ["m6i.large"]
      capacity_type  = "ON_DEMAND"
      desired_size   = 3
      min_size       = 3
      max_size       = 6
      disk_size      = 50
      labels         = { "workload" = "general" }
    }
    # Dedicated memory-optimised group for OpenSearch (3 managers + 3 data
    # nodes, one of each per AZ). Only pods tolerating dedicated=opensearch land
    # here; the AL2023 AMI provides vm.max_map_count=524288. Must match the
    # nodeSelector/tolerations in environments/dev/opensearch/cluster-values.yaml.
    opensearch = {
      instance_types = ["r6i.large"]
      capacity_type  = "ON_DEMAND"
      desired_size   = 3
      min_size       = 3
      max_size       = 3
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
    # environments/dev/spark/manifests/argo-workflows/defaults.json; drivers
    # stay on the on-demand `general` group so a Spot reclaim never kills a job.
    # Executor decommissioning (spark.decommission.enabled) migrates shuffle/
    # cache blocks off a node on the Spot 2-minute notice.
    spark = {
      instance_types = ["m6i.xlarge", "m6a.xlarge", "m5.xlarge"]
      capacity_type  = "SPOT"
      desired_size   = 0
      min_size       = 0
      max_size       = 6
      disk_size      = 100
      labels         = { "workload" = "spark" }
      taints = [{
        key    = "dedicated"
        value  = "spark"
        effect = "NO_SCHEDULE"
      }]
    }
  }

  # ECR repositories mirroring every image the dev GitOps values reference
  # (the dev/prod analog of the kind GHCR mirror).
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

  endpoint_public_access = true
  node_groups            = local.node_groups

  ecr_repositories = local.ecr_repositories
  # dev convenience: mutable tags + force-delete so iteration is easy.
  ecr_image_tag_mutability = "MUTABLE"
  ecr_force_delete         = true

  secrets_manager_prefix = local.name_prefix

  opensearch_snapshots_force_destroy = true
  clickhouse_backups_force_destroy   = true
  substrate_snapshots_force_destroy  = true
  spark_lakehouse_force_destroy      = true

  # Metrics/dashboards run IN the cluster (GitOps monitoring tier:
  # kube-prometheus-stack + Grafana with Keycloak SSO); AMP + AMG are off. The
  # alert SNS topic stays — the in-cluster Alertmanager publishes to it.
  enable_managed_prometheus        = false
  enable_managed_grafana           = false
  observability_log_retention_days = 30
  grafana_role_group_ids           = local.grafana_role_group_ids

  tags = local.tags
}
