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

variable "secret_arns" {
  description = "Exact Secrets Manager secret ARNs this environment's ESO role may read. Wildcards are rejected so the role can never reach another environment's secrets."
  type        = list(string)

  validation {
    condition     = length(var.secret_arns) > 0
    error_message = "secret_arns must contain at least one ARN."
  }

  validation {
    condition = alltrue([
      for arn in var.secret_arns :
      startswith(arn, "arn:aws:secretsmanager:") && !strcontains(arn, "*") && !strcontains(arn, "?")
    ])
    error_message = "Every entry must be a full Secrets Manager secret ARN without * or ? wildcards."
  }
}

variable "namespace" {
  description = "Namespace of the ESO service account"
  type        = string
  default     = "external-secrets"
}

variable "service_account_name" {
  description = "Kubernetes service account used by the ESO controller and referenced by the ClusterSecretStore"
  type        = string
  default     = "external-secrets-sa"
}

variable "tags" {
  description = "Additional tags merged into resource tags"
  type        = map(string)
  default     = {}
}
