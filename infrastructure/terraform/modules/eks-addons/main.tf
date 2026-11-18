# ---------------------------------------------------------------------------
# eks-addons — the baseline EKS managed addons every cluster needs.
#
#   eks-pod-identity-agent — injects Pod Identity credentials into pods (required
#                            for every pod-identity-role association to work).
#   vpc-cni, coredns, kube-proxy — core networking/DNS.
#   aws-ebs-csi-driver — dynamic gp3 PVs (CNPG, Kafka, JetStream storage). Its
#                        controller SA (kube-system/ebs-csi-controller-sa) assumes
#                        its IAM role via a Pod Identity association created in the
#                        platform composition (pod-identity-role module).
#   metrics-server, kube-state-metrics, prometheus-node-exporter — EKS community
#                        add-ons: the Metrics API (HPA/VPA, kubectl top) plus
#                        the exporters the AMP managed scraper collects. The two
#                        exporters are skipped (install_prometheus_exporters =
#                        false) when the in-cluster kube-prometheus-stack (GitOps
#                        monitoring tier) ships its own.
#
# Install the pod-identity-agent FIRST (others may rely on Pod Identity).
# ---------------------------------------------------------------------------

resource "aws_eks_addon" "pod_identity_agent" {
  cluster_name  = var.cluster_name
  addon_name    = "eks-pod-identity-agent"
  addon_version = lookup(var.addon_versions, "eks-pod-identity-agent", null)
  tags          = var.tags
}

resource "aws_eks_addon" "vpc_cni" {
  cluster_name  = var.cluster_name
  addon_name    = "vpc-cni"
  addon_version = lookup(var.addon_versions, "vpc-cni", null)
  # Without this, VPC CNI ignores NetworkPolicy objects.
  configuration_values = jsonencode({ enableNetworkPolicy = "true" })
  tags                 = var.tags
  depends_on           = [aws_eks_addon.pod_identity_agent]
}

resource "aws_eks_addon" "coredns" {
  cluster_name  = var.cluster_name
  addon_name    = "coredns"
  addon_version = lookup(var.addon_versions, "coredns", null)
  tags          = var.tags
  depends_on    = [aws_eks_addon.pod_identity_agent]
}

resource "aws_eks_addon" "kube_proxy" {
  cluster_name  = var.cluster_name
  addon_name    = "kube-proxy"
  addon_version = lookup(var.addon_versions, "kube-proxy", null)
  tags          = var.tags
  depends_on    = [aws_eks_addon.pod_identity_agent]
}

resource "aws_eks_addon" "ebs_csi" {
  cluster_name  = var.cluster_name
  addon_name    = "aws-ebs-csi-driver"
  addon_version = lookup(var.addon_versions, "aws-ebs-csi-driver", null)
  tags          = var.tags

  depends_on = [aws_eks_addon.pod_identity_agent]
}

resource "aws_eks_addon" "observability" {
  for_each = toset(concat(
    ["metrics-server"],
    var.install_prometheus_exporters ? ["kube-state-metrics", "prometheus-node-exporter"] : [],
  ))

  cluster_name  = var.cluster_name
  addon_name    = each.key
  addon_version = lookup(var.addon_versions, each.key, null)
  tags          = var.tags

  depends_on = [aws_eks_addon.vpc_cni]
}
