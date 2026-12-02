output "budget_name" {
  description = "Budget name, or null when no alert address was supplied."
  value       = try(aws_budgets_budget.monthly[0].name, null)
}

output "budget_arn" {
  description = "Budget ARN, or null when no alert address was supplied."
  value       = try(aws_budgets_budget.monthly[0].arn, null)
}
