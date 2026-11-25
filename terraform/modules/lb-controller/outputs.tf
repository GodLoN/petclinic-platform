output "role_arn" {
  description = "IRSA role ARN to annotate on the controller service account (eks.amazonaws.com/role-arn)"
  value       = aws_iam_role.this.arn
}

output "policy_arn" {
  description = "ARN of the controller IAM policy"
  value       = aws_iam_policy.this.arn
}

output "service_account_name" {
  description = "Service account the role trusts (namespace kube-system by default)"
  value       = var.service_account_name
}
