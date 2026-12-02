variable "project" {
  description = "Project name, used in resource names and the Project tag."
  type        = string
  default     = "petclinic"
}

variable "environment" {
  description = "Environment name (dev or prod)."
  type        = string

  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "environment must be \"dev\" or \"prod\"."
  }
}

variable "cluster_name" {
  description = "EKS cluster name (also the value of the karpenter.sh/discovery tag)."
  type        = string
}

variable "oidc_provider_arn" {
  description = "ARN of the cluster's IAM OIDC provider (IRSA)."
  type        = string
}

variable "oidc_provider_url" {
  description = "Issuer URL of the cluster's OIDC provider, with or without https://."
  type        = string
}

variable "discovery_subnet_ids" {
  description = "Subnets Karpenter may launch nodes into. Each receives the karpenter.sh/discovery tag."
  type        = list(string)
}

variable "discovery_security_group_id" {
  description = "The single node security group Karpenter nodes use. Only this group receives the karpenter.sh/discovery tag."
  type        = string
}

variable "controller_namespace" {
  description = "Namespace the Karpenter controller runs in. Part of the IRSA subject."
  type        = string
  default     = "kube-system"
}

variable "controller_service_account" {
  description = "Karpenter controller service account name. Part of the IRSA subject."
  type        = string
  default     = "karpenter"
}

variable "queue_message_retention_seconds" {
  description = "Retention for the interruption queue. Events are only useful for a few minutes."
  type        = number
  default     = 300
}

variable "tags" {
  description = "Extra tags merged into every resource."
  type        = map(string)
  default     = {}
}
