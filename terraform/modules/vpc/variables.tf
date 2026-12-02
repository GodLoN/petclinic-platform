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

variable "vpc_cidr" {
  description = "VPC CIDR block (dev: 10.0.0.0/16, prod: 10.1.0.0/16)"
  type        = string

  validation {
    condition     = can(cidrhost(var.vpc_cidr, 0))
    error_message = "vpc_cidr must be a valid IPv4 CIDR block."
  }
}

variable "public_subnet_cidrs" {
  description = "CIDR blocks for the public subnets, one per availability zone (must be exactly 2)"
  type        = list(string)

  validation {
    condition     = length(var.public_subnet_cidrs) == 2
    error_message = "public_subnet_cidrs must contain exactly 2 CIDR blocks."
  }
}

variable "availability_zones" {
  description = "Availability zones for the public subnets, matching public_subnet_cidrs by index (must be exactly 2)"
  type        = list(string)

  validation {
    condition     = length(var.availability_zones) == 2
    error_message = "availability_zones must contain exactly 2 zones."
  }
}

variable "tags" {
  description = "Additional tags merged into resource tags"
  type        = map(string)
  default     = {}
}

variable "enable_karpenter_discovery" {
  description = "Tag the public subnets and the EKS node security group (only) with karpenter.sh/discovery=<project>-<environment> so Karpenter EC2NodeClass selectors can find them"
  type        = bool
  default     = false
}
