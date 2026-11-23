variable "project" {
  description = "Project name used in resource names and tags"
  type        = string
  default     = "petclinic"
}

variable "environment" {
  description = "Environment name (dev or prod). Repositories are named petclinic-{environment}/{service}."
  type        = string

  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "environment must be either \"dev\" or \"prod\"."
  }
}

variable "service_names" {
  description = "Microservice names, one ECR repository each (e.g. config-server, api-gateway)"
  type        = list(string)

  validation {
    condition     = length(var.service_names) > 0 && length(distinct(var.service_names)) == length(var.service_names)
    error_message = "service_names must be a non-empty list of unique service names."
  }

  validation {
    condition     = alltrue([for s in var.service_names : can(regex("^[a-z0-9]+(-[a-z0-9]+)*$", s))])
    error_message = "Each service name must be lowercase letters, digits and single hyphens (ECR repository name segment)."
  }
}

variable "image_tag_mutability" {
  description = "ECR tag mutability: MUTABLE for dev (allows re-pushing a tag), IMMUTABLE for prod (deployed tags cannot be overwritten)"
  type        = string

  validation {
    condition     = contains(["MUTABLE", "IMMUTABLE"], var.image_tag_mutability)
    error_message = "image_tag_mutability must be MUTABLE or IMMUTABLE."
  }
}

variable "keep_tagged_count" {
  description = "Number of most recent tagged images to retain per repository"
  type        = number
  default     = 10

  validation {
    condition     = var.keep_tagged_count >= 1
    error_message = "keep_tagged_count must be at least 1."
  }
}

variable "untagged_expiry_days" {
  description = "Days after push before untagged images expire"
  type        = number
  default     = 7

  validation {
    condition     = var.untagged_expiry_days >= 1
    error_message = "untagged_expiry_days must be at least 1."
  }
}

variable "tags" {
  description = "Additional tags merged into resource tags"
  type        = map(string)
  default     = {}
}
