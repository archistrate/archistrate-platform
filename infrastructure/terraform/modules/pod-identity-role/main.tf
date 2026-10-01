# ---------------------------------------------------------------------------
# pod-identity-role — an IAM role a Kubernetes ServiceAccount assumes via EKS
# Pod Identity (the modern, canonical replacement for IRSA).
#
# The trust policy allows the EKS Pod Identity service principal
# (pods.eks.amazonaws.com) to AssumeRole + TagSession. The
# aws_eks_pod_identity_association then binds (cluster, namespace,
# service_account) -> this role, so pods running as that SA get the role's
# credentials from the Pod Identity Agent via the AWS SDK default chain — no
# OIDC trust juggling, no role ARN annotation on the SA.
#
# (IRSA fallback: if Pod Identity is unavailable, swap the assume-role trust to
# the cluster OIDC provider with a sub == system:serviceaccount:<ns>:<sa>
# condition and annotate the SA with eks.amazonaws.com/role-arn instead.)
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "this" {
  name               = var.role_name
  assume_role_policy = data.aws_iam_policy_document.trust.json
  tags               = merge(var.tags, { Name = var.role_name })
}

resource "aws_iam_role_policy" "inline" {
  count  = var.policy_json == null ? 0 : 1
  name   = "${var.role_name}-inline"
  role   = aws_iam_role.this.id
  policy = var.policy_json
}

resource "aws_iam_role_policy_attachment" "managed" {
  for_each   = toset(var.managed_policy_arns)
  role       = aws_iam_role.this.name
  policy_arn = each.value
}

resource "aws_eks_pod_identity_association" "this" {
  cluster_name    = var.cluster_name
  namespace       = var.namespace
  service_account = var.service_account
  role_arn        = aws_iam_role.this.arn
  tags            = var.tags
}
