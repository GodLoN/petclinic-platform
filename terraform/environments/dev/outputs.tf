output "vpc_id" {
  description = "Dev VPC ID"
  value       = module.vpc.vpc_id
}

output "public_subnet_ids" {
  description = "Dev public subnet IDs"
  value       = module.vpc.public_subnet_ids
}

output "internet_gateway_id" {
  description = "Dev Internet Gateway ID"
  value       = module.vpc.internet_gateway_id
}

output "eks_cluster_sg_id" {
  description = "Dev EKS control plane security group ID"
  value       = module.vpc.eks_cluster_sg_id
}

output "eks_node_sg_id" {
  description = "Dev EKS worker node security group ID"
  value       = module.vpc.eks_node_sg_id
}

output "rds_sg_id" {
  description = "Dev RDS security group ID"
  value       = module.vpc.rds_sg_id
}

output "alb_sg_id" {
  description = "Dev ALB security group ID"
  value       = module.vpc.alb_sg_id
}

output "eks_cluster_name" {
  description = "Dev EKS cluster name"
  value       = module.eks.cluster_name
}

output "eks_cluster_endpoint" {
  description = "Dev EKS API endpoint"
  value       = module.eks.cluster_endpoint
}

output "eks_cluster_ca_certificate" {
  description = "Dev EKS cluster CA certificate (base64)"
  value       = module.eks.cluster_ca_certificate
}

output "eks_oidc_provider_arn" {
  description = "Dev EKS OIDC provider ARN (IRSA)"
  value       = module.eks.oidc_provider_arn
}

output "eks_oidc_provider_url" {
  description = "Dev EKS OIDC issuer URL (IRSA)"
  value       = module.eks.oidc_provider_url
}

output "eks_node_group_name" {
  description = "Dev EKS managed node group name"
  value       = module.eks.node_group_name
}

output "eks_node_role_arn" {
  description = "Dev EKS worker node IAM role ARN"
  value       = module.eks.node_role_arn
}

output "eks_ebs_csi_role_arn" {
  description = "Dev EBS CSI controller IRSA role ARN"
  value       = module.eks.ebs_csi_role_arn
}

output "eks_kubeconfig_command" {
  description = "Run this to configure kubectl for the dev cluster"
  value       = module.eks.kubeconfig_command
}

output "ecr_repository_urls" {
  description = "Map of service name to ECR repository URL for this environment"
  value       = module.ecr.repository_urls
}

output "ecr_repository_arns" {
  description = "Map of service name to ECR repository ARN for this environment"
  value       = module.ecr.repository_arns
}

output "rds_endpoint" {
  description = "RDS endpoint hostname for this environment (JDBC host)"
  value       = module.rds.endpoint
}

output "rds_port" {
  description = "RDS MySQL port for this environment"
  value       = module.rds.port
}

output "rds_instance_id" {
  description = "RDS instance identifier for this environment"
  value       = module.rds.db_instance_id
}

output "rds_secret_arn" {
  description = "Secrets Manager ARN of the RDS credentials secret for this environment"
  value       = module.rds.secret_arn
}

output "dns_zone_id" {
  description = "Route 53 hosted zone ID"
  value       = module.dns.zone_id
}

output "dns_name_servers" {
  description = "The four Route 53 nameservers to set at the registrar (DomainKing)"
  value       = module.dns.name_servers
}

output "dns_certificate_arn" {
  description = "REQUESTED ACM certificate ARN. May still be PENDING_VALIDATION. Not safe for an Ingress until dns_certificate_ready is true."
  value       = module.dns.certificate_arn
}

output "dns_certificate_status" {
  description = "ACM certificate status as of the last refresh"
  value       = module.dns.certificate_status
}

output "dns_certificate_state" {
  description = "validation_disabled, validation_pending or validated (see modules/dns)"
  value       = module.dns.certificate_state
}

output "dns_certificate_ready" {
  description = "true only after a successful apply with dns_wait_for_certificate_validation = true"
  value       = module.dns.certificate_ready
}

output "dns_validated_certificate_arn" {
  description = "Validated certificate ARN for the Ingress annotation. null until validation has completed."
  value       = module.dns.validated_certificate_arn
}

output "dns_alias_record_fqdn" {
  description = "ALB alias record FQDN, or null while alb_name is empty"
  value       = module.dns.alias_record_fqdn
}

output "lb_controller_role_arn" {
  description = "IRSA role ARN for the AWS Load Balancer Controller service account"
  value       = module.lb_controller.role_arn
}

output "openai_secret_arn" {
  description = "ARN of the OpenAI API key secret container (no value until entered manually)"
  value       = module.secrets.openai_secret_arn
}

output "eso_role_arn" {
  description = "IRSA role ARN for the External Secrets Operator service account"
  value       = module.eso.role_arn
}

output "github_actions_role_arn" {
  description = "IAM role ARN for the AWS_ROLE_ARN GitHub secret in the application repository"
  value       = module.github_oidc.role_arn
}

output "github_oidc_provider_arn" {
  description = "ARN of the GitHub Actions OIDC provider"
  value       = module.github_oidc.oidc_provider_arn
}

output "github_actions_trusted_subject" {
  description = "The single GitHub OIDC subject allowed to assume the CI role"
  value       = module.github_oidc.trusted_subject
}

output "karpenter_role_arn" {
  description = "Karpenter controller IRSA role ARN"
  value       = module.karpenter.karpenter_role_arn
}

output "karpenter_queue_name" {
  description = "Karpenter interruption queue name"
  value       = module.karpenter.karpenter_queue_name
}

output "karpenter_instance_profile_name" {
  description = "Instance profile for the EC2NodeClass"
  value       = module.karpenter.karpenter_instance_profile_name
}
