variable "project" {
  description = "Project name used in tags"
  type        = string
  default     = "petclinic"
}

variable "environment" {
  description = "Environment name (dev or prod) whose ECR repositories the role may push to"
  type        = string

  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "environment must be either \"dev\" or \"prod\"."
  }
}

variable "role_name" {
  description = "IAM role name assumed by GitHub Actions"
  type        = string
  default     = "petclinic-github-actions-role"
}

variable "github_subject_prefix" {
  description = <<-EOT
    The repository part of the OIDC "sub" claim, exactly as GitHub sends it. Repositories created,
    renamed or transferred after 15 July 2026 use repo:OWNER@OWNER_ID/REPO@REPO_ID; older ones use
    repo:OWNER/REPO. Read it from
    https://api.github.com/repos/OWNER/REPO/actions/oidc/customization/sub (sub_claim_prefix).
  EOT
  type        = string

  validation {
    condition     = can(regex("^repo:[A-Za-z0-9-]+(@[0-9]+)?/[A-Za-z0-9_.-]+(@[0-9]+)?$", var.github_subject_prefix))
    error_message = "github_subject_prefix must be repo:OWNER/REPO or repo:OWNER@ID/REPO@ID, with no wildcard."
  }
}

variable "github_branch" {
  description = "The only branch whose workflow runs may assume the role"
  type        = string
  default     = "main"

  validation {
    condition     = can(regex("^[A-Za-z0-9._/-]+$", var.github_branch))
    error_message = "github_branch must be a literal branch name, with no wildcard."
  }
}

variable "ecr_repository_arns" {
  description = "Exact ECR repository ARNs the role may push to"
  type        = list(string)

  validation {
    condition     = length(var.ecr_repository_arns) > 0 && alltrue([for a in var.ecr_repository_arns : !strcontains(a, "*")])
    error_message = "ecr_repository_arns must be a non-empty list of exact ARNs, with no wildcard."
  }
}

variable "create_oidc_provider" {
  description = "Create the account-wide GitHub OIDC provider. false: use the one that already exists."
  type        = bool
  default     = true
}

variable "tags" {
  description = "Additional tags merged into resource tags"
  type        = map(string)
  default     = {}
}
