variable "project" {
  description = "Project name used in resource names and tags"
  type        = string
  default     = "petclinic"
}

variable "environment" {
  description = "Environment name (dev or prod)"
  type        = string

  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "environment must be either \"dev\" or \"prod\"."
  }
}

variable "oidc_provider_arn" {
  description = "ARN of the cluster IAM OIDC provider (eks module output oidc_provider_arn)"
  type        = string
}

variable "oidc_provider_url" {
  description = "OIDC issuer URL of the cluster (eks module output oidc_provider_url)"
  type        = string

  validation {
    condition     = startswith(var.oidc_provider_url, "https://")
    error_message = "oidc_provider_url must start with https://."
  }
}

variable "namespace" {
  description = "Namespace of the controller service account"
  type        = string
  default     = "kube-system"
}

variable "service_account_name" {
  description = "Kubernetes service account name used by the controller (the Helm chart creates it)"
  type        = string
  default     = "aws-load-balancer-controller"
}

variable "tags" {
  description = "Additional tags merged into resource tags"
  type        = map(string)
  default     = {}
}
