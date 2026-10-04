output "addon_names" {
  description = "Installed managed addon names."
  value = concat([
    aws_eks_addon.pod_identity_agent.addon_name,
    aws_eks_addon.vpc_cni.addon_name,
    aws_eks_addon.coredns.addon_name,
    aws_eks_addon.kube_proxy.addon_name,
    aws_eks_addon.ebs_csi.addon_name,
  ], [for a in aws_eks_addon.observability : a.addon_name])
}
