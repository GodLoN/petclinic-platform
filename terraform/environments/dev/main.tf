# Dev root module. Resources are added by later tickets (RDS, ...).

locals {
  common_tags = {
    Project     = var.project
    Environment = var.environment
    ManagedBy   = "terraform"
  }
}

module "vpc" {
  source = "../../modules/vpc"

  project             = var.project
  environment         = var.environment
  vpc_cidr            = "10.0.0.0/16"
  public_subnet_cidrs = ["10.0.1.0/24", "10.0.2.0/24"]
  availability_zones  = ["eu-central-1a", "eu-central-1b"]
}

# Identity running Terraform. Gets cluster-admin through an EKS access entry.
data "aws_caller_identity" "deployer" {}

data "aws_iam_session_context" "deployer" {
  arn = data.aws_caller_identity.deployer.arn
}

module "eks" {
  source = "../../modules/eks"

  project     = var.project
  environment = var.environment

  cluster_version = "1.37"
  subnet_ids      = module.vpc.public_subnet_ids
  cluster_sg_id   = module.vpc.eks_cluster_sg_id
  node_sg_id      = module.vpc.eks_node_sg_id

  public_access_cidrs    = var.eks_public_access_cidrs
  deployer_principal_arn = data.aws_iam_session_context.deployer.issuer_arn

  node_ami_type       = "AL2023_ARM_64_STANDARD"
  node_instance_types = ["t4g.small"]
  node_min_size       = 2
  node_max_size       = 5
  node_desired_size   = 5
  node_disk_size      = 20

  addon_versions = {
    coredns            = "v1.14.7-eksbuild.35"
    kube-proxy         = "v1.37.0-eksbuild.39"
    vpc-cni            = "v1.23.3-eksbuild.1"
    aws-ebs-csi-driver = "v1.68.0-eksbuild.1"
  }
}

# ECR repositories, one per service (petclinic-dev/{service}). Tag mutability differs by environment.
module "ecr" {
  source = "../../modules/ecr"

  project              = var.project
  environment          = var.environment
  image_tag_mutability = "MUTABLE"

  service_names = [
    "config-server",
    "discovery-server",
    "api-gateway",
    "customers-service",
    "visits-service",
    "vets-service",
    "genai-service",
    "admin-server",
  ]
}

# RDS MySQL 8.4.11 for the shared petclinic database. Single-AZ, private, existing RDS SG. Departs from the course MySQL 8.0 spec; see modules/rds/README.md.
# Credentials are stored at petclinic/dev/rds-credentials. The password is never output.
module "rds" {
  source = "../../modules/rds"

  project           = var.project
  environment       = var.environment
  subnet_ids        = module.vpc.public_subnet_ids
  security_group_id = module.vpc.rds_sg_id

  engine_version           = "8.4.11"
  parameter_group_family   = "mysql8.4"
  engine_lifecycle_support = "open-source-rds-extended-support-disabled"

  instance_class          = "db.t4g.micro"
  allocated_storage       = 20
  max_allocated_storage   = 30
  backup_retention_period = 7
  skip_final_snapshot     = true
  deletion_protection     = false
}

# DNS: public hosted zone, hostname-specific ACM certificate, optional ALB alias (PETPLAT-28, 31, 32).
# Dev owns the single public hosted zone.
# Certificate validation is staged: see modules/dns/README.md and the variable
# dns_wait_for_certificate_validation.
module "dns" {
  source = "../../modules/dns"

  project     = var.project
  environment = var.environment

  domain_name             = var.domain_name
  create_zone             = true
  certificate_domain_name = "petclinic-dev.${var.domain_name}"
  wait_for_validation     = var.dns_wait_for_certificate_validation
  alb_name                = var.alb_name
  cluster_name            = module.eks.cluster_name
}

# IAM policy and IRSA role for the AWS Load Balancer Controller (PETPLAT-29). The controller is
# installed with scripts/install-lb-controller.sh.
module "lb_controller" {
  source = "../../modules/lb-controller"

  project     = var.project
  environment = var.environment

  oidc_provider_arn = module.eks.oidc_provider_arn
  oidc_provider_url = module.eks.oidc_provider_url
}

# Non-RDS secrets: the OpenAI API key secret container only (PETPLAT-33). The value is entered manually.
module "secrets" {
  source = "../../modules/secrets"

  project     = var.project
  environment = var.environment
}

# IRSA role for External Secrets Operator, limited to this environment's exact secret ARNs (PETPLAT-37).
# ESO itself is installed with scripts/install-eso.sh.
module "eso" {
  source = "../../modules/eso"

  project     = var.project
  environment = var.environment

  oidc_provider_arn = module.eks.oidc_provider_arn
  oidc_provider_url = module.eks.oidc_provider_url

  secret_arns = [
    module.rds.secret_arn,
    module.secrets.openai_secret_arn,
  ]
}

# GitHub Actions OIDC role: the application repository's main branch may push to the dev ECR
# repositories only (PETPLAT-52).
module "github_oidc" {
  source = "../../modules/github-oidc"

  project     = var.project
  environment = var.environment

  create_oidc_provider  = true
  github_subject_prefix = var.github_app_subject_prefix
  github_branch         = "main"
  ecr_repository_arns   = values(module.ecr.repository_arns)
}

# Monthly cost budget with ACTUAL-spend alerts at 50/80/100 percent. Notifies only; it does not stop resources.
module "budgets" {
  source = "../../modules/budgets"

  project      = var.project
  environment  = var.environment
  alert_emails = var.budget_alert_emails
}

# Karpenter AWS resources (controller IRSA role, node role/profile, access entry, interruption queue,
# discovery tags). The controller and NodePools are installed from k8s/base/karpenter/ (docs/scaling-guide.md).
module "karpenter" {
  source = "../../modules/karpenter"

  project     = var.project
  environment = var.environment

  cluster_name      = module.eks.cluster_name
  oidc_provider_arn = module.eks.oidc_provider_arn
  oidc_provider_url = module.eks.oidc_provider_url

  discovery_subnet_ids        = module.vpc.public_subnet_ids
  discovery_security_group_id = module.vpc.eks_node_sg_id
}
