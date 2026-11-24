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

variable "subnet_ids" {
  description = "Subnet IDs for the DB subnet group. Must span at least 2 AZs (RDS requires it even for single-AZ instances)."
  type        = list(string)

  validation {
    condition     = length(var.subnet_ids) >= 2
    error_message = "subnet_ids must contain at least 2 subnets in different AZs."
  }
}

variable "security_group_id" {
  description = "Existing RDS security group ID from the vpc module (3306 from EKS nodes only). Not created here."
  type        = string
}

variable "engine_version" {
  description = "MySQL engine version. 8.4.x (course spec says MySQL 8.0; departure documented in the rds README). MySQL 8.0 is in RDS Extended Support from 2026-08-01 and is not used."
  type        = string
  default     = "8.4.11"

  validation {
    condition     = can(regex("^8\\.4\\.[0-9]+$", var.engine_version))
    error_message = "engine_version must be a MySQL 8.4 version such as 8.4.11."
  }
}

variable "engine_lifecycle_support" {
  description = "RDS Extended Support enrollment. open-source-rds-extended-support (AWS default) keeps the instance on 8.0 past its standard-support end (2026-07-31) with per-vCPU charges. open-source-rds-extended-support-disabled makes creation fail for 8.0.x, so it only works with an engine version still in standard support (for example 8.4)."
  type        = string
  default     = "open-source-rds-extended-support"

  validation {
    condition     = contains(["open-source-rds-extended-support", "open-source-rds-extended-support-disabled"], var.engine_lifecycle_support)
    error_message = "engine_lifecycle_support must be open-source-rds-extended-support or open-source-rds-extended-support-disabled."
  }
}

variable "parameter_group_family" {
  description = "DB parameter group family. Must match the engine major version (mysql8.4 for 8.4.x)."
  type        = string
  default     = "mysql8.4"

  validation {
    condition     = var.parameter_group_family == "mysql8.4"
    error_message = "parameter_group_family must be mysql8.4 to match engine_version 8.4.x."
  }
}

variable "instance_class" {
  description = "RDS instance class. db.t4g.micro (2 vCPU, 1 GiB, ARM/Graviton) per spec. Free Tier eligibility is not assumed; check the billing console."
  type        = string
  default     = "db.t4g.micro"
}

variable "allocated_storage" {
  description = "Initial storage in GiB. Spec: 20 GiB."
  type        = number
  default     = 20

  validation {
    condition     = var.allocated_storage >= 20
    error_message = "allocated_storage must be at least 20 GiB (RDS MySQL minimum)."
  }
}

variable "max_allocated_storage" {
  description = "Storage autoscaling ceiling in GiB. Storage can grow up to this value and grow charges apply. Set equal to allocated_storage to disable autoscaling."
  type        = number
  default     = 30

  validation {
    condition     = var.max_allocated_storage >= var.allocated_storage
    error_message = "max_allocated_storage must be greater than or equal to allocated_storage."
  }
}

variable "storage_type" {
  description = "Storage type. gp2 per spec (gp3 is the newer option; change only with a plan review)."
  type        = string
  default     = "gp2"

  validation {
    condition     = contains(["gp2", "gp3"], var.storage_type)
    error_message = "storage_type must be gp2 or gp3."
  }
}

variable "multi_az" {
  description = "Multi-AZ deployment. Must stay false: this learning deployment is single-AZ in both environments."
  type        = bool
  default     = false

  validation {
    condition     = var.multi_az == false
    error_message = "multi_az must be false (single-AZ for both environments, per spec)."
  }
}

variable "backup_retention_period" {
  description = "Automated backup retention in days (1-35). Dev: 7. Prod: 30."
  type        = number
  default     = 7

  validation {
    condition     = var.backup_retention_period >= 1 && var.backup_retention_period <= 35
    error_message = "backup_retention_period must be between 1 and 35 days."
  }
}

variable "skip_final_snapshot" {
  description = "Skip the final snapshot on delete. true for dev. false for prod, which writes <identifier>-final on delete."
  type        = bool
  default     = true
}

variable "deletion_protection" {
  description = "Block deletion of the instance until this is disabled. false for dev, true for prod."
  type        = bool
  default     = false
}

variable "secret_recovery_window_days" {
  description = "Days a deleted secret is kept recoverable. 0 forces immediate deletion. Keep at least 7 outside throwaway environments."
  type        = number
  default     = 7

  validation {
    condition     = var.secret_recovery_window_days == 0 || (var.secret_recovery_window_days >= 7 && var.secret_recovery_window_days <= 30)
    error_message = "secret_recovery_window_days must be 0 or between 7 and 30."
  }
}

variable "tags" {
  description = "Additional tags merged into resource tags"
  type        = map(string)
  default     = {}
}
