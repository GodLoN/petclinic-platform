output "role_arn" {
  description = "IAM role ARN for the AWS_ROLE_ARN GitHub secret"
  value       = aws_iam_role.this.arn
}

output "oidc_provider_arn" {
  description = "ARN of the GitHub Actions OIDC provider"
  value       = local.provider_arn
}

output "trusted_subject" {
  description = "The single OIDC subject allowed to assume the role"
  value       = "${var.github_subject_prefix}:ref:refs/heads/${var.github_branch}"
}
