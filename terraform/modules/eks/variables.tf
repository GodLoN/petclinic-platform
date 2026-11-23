variable "project" {
  description = "Project name used in resource names and tags"
  type        = string
  default     = "petclinic"
}

variable "environment" {
  description = "Environment name (dev or prod). The cluster is named petclinic-{environment}."
  type        = string

  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "environment must be either \"dev\" or \"prod\"."
  }
}

variable "cluster_version" {
  description = "Kubernetes version for the EKS control plane. Must be a version in EKS standard or extended support (1.29 is no longer offered)."
  type        = string

  validation {
    condition     = can(regex("^1\\.[0-9]{2}$", var.cluster_version))
    error_message = "cluster_version must be in the form \"1.NN\"."
  }
}

variable "subnet_ids" {
  description = "Subnet IDs for the EKS control plane ENIs and the managed node group (public subnets, all-public design per ADR-0001). Must span at least 2 AZs."
  type        = list(string)

  validation {
    condition     = length(var.subnet_ids) >= 2
    error_message = "subnet_ids must contain at least 2 subnets in different AZs."
  }
}

variable "cluster_sg_id" {
  description = "Security group ID attached to the EKS control plane (from the vpc module)"
  type        = string
}

variable "node_sg_id" {
  description = "Security group ID attached to worker nodes via the launch template (from the vpc module)"
  type        = string
}

variable "public_access_cidrs" {
  description = "CIDR blocks allowed to reach the public Kubernetes API endpoint. Use your workstation /32 and any CI egress ranges. 0.0.0.0/0 is rejected."
  type        = list(string)

  validation {
    condition     = length(var.public_access_cidrs) > 0 && alltrue([for c in var.public_access_cidrs : can(cidrhost(c, 0))])
    error_message = "public_access_cidrs must be a non-empty list of valid IPv4 CIDR blocks."
  }

  validation {
    condition     = !contains(var.public_access_cidrs, "0.0.0.0/0")
    error_message = "public_access_cidrs must not contain 0.0.0.0/0. Restrict the API endpoint to specific CIDRs."
  }
}

variable "deployer_principal_arn" {
  description = "IAM user or role ARN that runs Terraform and gets cluster-admin via an EKS access entry"
  type        = string

  validation {
    condition     = can(regex("^arn:aws[a-zA-Z-]*:iam::[0-9]{12}:(user|role)/", var.deployer_principal_arn))
    error_message = "deployer_principal_arn must be an IAM user or role ARN."
  }
}

variable "node_instance_types" {
  description = "EC2 instance types for the managed node group. Must be ARM64 (Graviton) to match the ARM64 AMI."
  type        = list(string)
  default     = ["t4g.small"]
}

variable "node_ami_type" {
  description = "EKS AMI type for nodes. Only ARM64 AL2023 is supported: AL2_ARM_64 has no AMI for Kubernetes 1.33+."
  type        = string
  default     = "AL2023_ARM_64_STANDARD"

  validation {
    condition     = var.node_ami_type == "AL2023_ARM_64_STANDARD"
    error_message = "node_ami_type must be AL2023_ARM_64_STANDARD (ARM64 nodes; AL2_ARM_64 is not available for current Kubernetes versions)."
  }
}

variable "node_min_size" {
  description = "Minimum number of worker nodes"
  type        = number
  default     = 2
}

variable "node_max_size" {
  description = "Maximum number of worker nodes"
  type        = number
  default     = 4
}

variable "node_desired_size" {
  description = "Desired number of worker nodes at creation time"
  type        = number
  default     = 2
}

variable "node_disk_size" {
  description = "Root EBS volume size per node in GB (gp3, encrypted). 20 GB fits the 30 GB free-tier EBS allowance."
  type        = number
  default     = 20
}

variable "node_labels" {
  description = "Additional Kubernetes labels for worker nodes. environment and managed-by are always set."
  type        = map(string)
  default     = {}
}

variable "node_taints" {
  description = "Taints applied to worker nodes"
  type = list(object({
    key    = string
    value  = string
    effect = string
  }))
  default = []
}

variable "addon_versions" {
  description = "Pinned EKS managed add-on versions. Every key is required. Never use latest. Upgrade by changing the value and running plan/apply."
  type = object({
    coredns            = string
    kube-proxy         = string
    vpc-cni            = string
    aws-ebs-csi-driver = string
  })

  validation {
    condition     = alltrue([for v in values(var.addon_versions) : can(regex("^v[0-9]+\\.[0-9]+\\.[0-9]+-eksbuild\\.[0-9]+$", v))])
    error_message = "Every addon_versions value must be an exact EKS add-on version such as v1.14.7-eksbuild.35 (no latest)."
  }
}

variable "addon_conflict_resolution" {
  description = "resolve_conflicts for add-on create and update. OVERWRITE for initial setup; switch to PRESERVE after the first successful apply to protect later manual changes."
  type        = string
  default     = "OVERWRITE"

  validation {
    condition     = contains(["OVERWRITE", "PRESERVE", "NONE"], var.addon_conflict_resolution)
    error_message = "addon_conflict_resolution must be OVERWRITE, PRESERVE, or NONE."
  }
}

variable "tags" {
  description = "Additional tags merged into resource tags"
  type        = map(string)
  default     = {}
}
