variable "aws_region" {
  description = "AWS region for all resources"
  type        = string
  default     = "eu-central-1"
}

variable "environment" {
  description = "Environment name (dev or prod)"
  type        = string
  default     = "dev"

  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "environment must be either \"dev\" or \"prod\"."
  }
}

variable "project" {
  description = "Project name used in resource names and tags"
  type        = string
  default     = "petclinic"
}

variable "eks_public_access_cidrs" {
  description = "CIDR blocks allowed to reach the public EKS API endpoint (set your workstation /32 in terraform.tfvars; 0.0.0.0/0 is rejected)"
  type        = list(string)
}

variable "domain_name" {
  description = "Registered apex domain served by the public Route 53 zone"
  type        = string
  default     = "godlonlabs.com.ng"
}

variable "dns_wait_for_certificate_validation" {
  description = "false: request the ACM certificate only. true: wait for validation. Set true only after DomainKing delegates the domain to the Route 53 nameservers."
  type        = bool
  default     = false
}

variable "alb_name" {
  description = "Name of the ALB created by the AWS Load Balancer Controller. Empty skips the alias record until the ALB exists."
  type        = string
  default     = ""
}

variable "github_app_subject_prefix" {
  description = "OIDC subject prefix of the application fork allowed to push images, as reported by GitHub (see modules/github-oidc/README.md)"
  type        = string
  # GodLoN/spring-petclinic-microservices with its numeric owner and repository IDs.
  default = "repo:GodLoN@67719269/spring-petclinic-microservices@1453967487"
}

variable "budget_alert_emails" {
  description = "Budget alert recipients. Supply privately via TF_VAR_budget_alert_emails (JSON list); never commit. Empty creates no budget."
  type        = list(string)
  default     = []
  sensitive   = true
}
