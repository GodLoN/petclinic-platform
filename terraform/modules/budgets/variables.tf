variable "project" {
  description = "Project name, used in the budget name and the Project tag."
  type        = string
  default     = "petclinic"
}

variable "environment" {
  description = "Environment name (dev or prod). Also the value of the Environment cost-allocation tag the budget filters on."
  type        = string

  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "environment must be \"dev\" or \"prod\"."
  }
}

variable "limit_amount_usd" {
  description = "Monthly budget amount in USD."
  type        = string
  default     = "100"
}

variable "alert_thresholds_percent" {
  description = "Percentages of the monthly amount at which an ACTUAL-spend alert is sent."
  type        = list(number)
  default     = [50, 80, 100]
}

variable "alert_emails" {
  description = "Recipient addresses for budget alerts. Supply privately (TF_VAR_budget_alert_emails); never commit. An empty list creates no budget."
  type        = list(string)
  default     = []
  sensitive   = true
}

variable "filter_by_environment_tag" {
  description = "Limit the budget to costs carrying the Environment tag. Requires the tag to be an ACTIVE cost allocation tag, and only covers cost incurred after activation. When false the budget covers the whole account."
  type        = bool
  default     = true
}

variable "tags" {
  description = "Extra tags merged into every resource."
  type        = map(string)
  default     = {}
}
