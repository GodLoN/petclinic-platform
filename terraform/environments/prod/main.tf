# Prod root module. Resources are added by later tickets (VPC, EKS, ECR, RDS, ...).

locals {
  common_tags = {
    Project     = var.project
    Environment = var.environment
    ManagedBy   = "terraform"
  }
}
