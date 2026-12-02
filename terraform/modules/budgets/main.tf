# budgets module: one monthly COST budget per environment with ACTUAL-spend email alerts.
# A budget only notifies. It does not stop, scale down or delete anything, and it does not cap charges.

locals {
  create = length(var.alert_emails) > 0

  common_tags = merge(
    {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
    },
    var.tags,
  )
}

resource "aws_budgets_budget" "monthly" {
  count = local.create ? 1 : 0

  name         = "${var.project}-${var.environment}-monthly"
  budget_type  = "COST"
  limit_amount = var.limit_amount_usd
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  # Tag filter syntax is "user:<TagKey>$<TagValue>". Usage with no Environment tag (Route 53, some
  # data transfer, anything untagged) is not counted by this filter.
  dynamic "cost_filter" {
    for_each = var.filter_by_environment_tag ? [1] : []
    content {
      name   = "TagKeyValue"
      values = [format("user:Environment$%s", var.environment)]
    }
  }

  dynamic "notification" {
    for_each = toset(var.alert_thresholds_percent)
    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      notification_type          = "ACTUAL"
      subscriber_email_addresses = var.alert_emails
    }
  }

  tags = local.common_tags
}
