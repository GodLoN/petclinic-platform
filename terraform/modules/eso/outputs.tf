output "role_arn" {
  description = "IRSA role ARN for the ESO service account annotation (eks.amazonaws.com/role-arn)"
  value       = aws_iam_role.this.arn
}

output "policy_arn" {
  description = "ARN of the read-only secrets policy"
  value       = aws_iam_policy.this.arn
}

output "service_account_name" {
  description = "Service account the role trusts"
  value       = var.service_account_name
}
