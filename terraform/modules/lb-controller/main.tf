# lb-controller module: IAM policy and IRSA role for the AWS Load Balancer Controller (PETPLAT-29).
# The controller itself is installed by scripts/install-lb-controller.sh (Helm), not by Terraform.
# Spec: docs/technical-spec.md#irsa-roles (petclinic-{env}-lb-controller-role).
#
# The policy is the upstream AWS policy for controller v2.14.1, vendored unmodified in
# policies/iam_policy_v2.14.1.json. Re-download it from the matching tag when the controller is upgraded.

locals {
  oidc_host = replace(var.oidc_provider_url, "https://", "")
  name      = "${var.project}-${var.environment}-lb-controller"

  common_tags = merge(
    {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
    },
    var.tags,
  )
}

resource "aws_iam_policy" "this" {
  name        = "${local.name}-policy"
  description = "AWS Load Balancer Controller v2.14.1 policy for ${var.project}-${var.environment}"
  policy      = file("${path.module}/policies/iam_policy_v2.14.1.json")

  tags = local.common_tags
}

data "aws_iam_policy_document" "trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [var.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:sub"
      values   = ["system:serviceaccount:${var.namespace}:${var.service_account_name}"]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "this" {
  name               = "${local.name}-role"
  assume_role_policy = data.aws_iam_policy_document.trust.json

  tags = local.common_tags
}

resource "aws_iam_role_policy_attachment" "this" {
  role       = aws_iam_role.this.name
  policy_arn = aws_iam_policy.this.arn
}
