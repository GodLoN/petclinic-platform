# eso module: IRSA role for External Secrets Operator (PETPLAT-37).
# Spec: docs/technical-spec.md#irsa-roles (petclinic-{env}-eso-role).
#
# Least privilege: read-only on the exact secret ARNs passed in, nothing else. No kms:Decrypt statement
# because secrets use the AWS managed key aws/secretsmanager, which Secrets Manager uses on the caller's
# behalf. Add one only if a customer managed key is introduced.

locals {
  oidc_host = replace(var.oidc_provider_url, "https://", "")
  name      = "${var.project}-${var.environment}-eso"

  common_tags = merge(
    {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
    },
    var.tags,
  )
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

data "aws_iam_policy_document" "read_secrets" {
  statement {
    sid    = "ReadExactSecrets"
    effect = "Allow"
    actions = [
      "secretsmanager:GetSecretValue",
      "secretsmanager:DescribeSecret",
    ]
    resources = var.secret_arns
  }
}

resource "aws_iam_role" "this" {
  name               = "${local.name}-role"
  assume_role_policy = data.aws_iam_policy_document.trust.json

  tags = local.common_tags
}

resource "aws_iam_policy" "this" {
  name        = "${local.name}-secrets-read"
  description = "Read-only access to the exact Secrets Manager secrets ESO syncs for ${var.project}-${var.environment}"
  policy      = data.aws_iam_policy_document.read_secrets.json

  tags = local.common_tags
}

resource "aws_iam_role_policy_attachment" "this" {
  role       = aws_iam_role.this.name
  policy_arn = aws_iam_policy.this.arn
}
