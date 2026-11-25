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

variable "domain_name" {
  description = "Registered apex domain that the public hosted zone serves (for example godlonlabs.com.ng)"
  type        = string

  validation {
    condition     = can(regex("^([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z]{2,}$", var.domain_name))
    error_message = "domain_name must be a lower-case DNS name without a trailing dot."
  }
}

variable "create_zone" {
  description = "true creates the public hosted zone (dev owns it). false looks up the existing zone by name (prod). Never create the zone in more than one environment."
  type        = bool
  default     = false
}

variable "certificate_domain_name" {
  description = "Single hostname for the ACM certificate and the ALB alias record (for example petclinic-dev.godlonlabs.com.ng). Must be domain_name or a subdomain of it."
  type        = string

  validation {
    condition     = !startswith(var.certificate_domain_name, "*")
    error_message = "A hostname-specific certificate is used. Wildcard names are not supported by this module."
  }
}

variable "wait_for_validation" {
  description = "false (default): request the certificate and create validation records only. true: also wait for ACM to issue it. Set true only after the registrar delegates the domain to this zone's nameservers, otherwise apply blocks until the 45 minute timeout."
  type        = bool
  default     = false
}

variable "alb_name" {
  description = "Name of the ALB created by the AWS Load Balancer Controller (the Ingress load-balancer-name annotation). Empty (default) skips the alias record because the ALB does not exist yet."
  type        = string
  default     = ""
}

variable "cluster_name" {
  description = "EKS cluster name. The ALB lookup requires the tag elbv2.k8s.aws/cluster = this value, which the AWS Load Balancer Controller sets on the ALBs it creates."
  type        = string
}

variable "tags" {
  description = "Additional tags merged into resource tags"
  type        = map(string)
  default     = {}
}
