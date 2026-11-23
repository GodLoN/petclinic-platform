output "cluster_name" {
  description = "EKS cluster name (petclinic-{env})"
  value       = aws_eks_cluster.this.name
}

output "cluster_endpoint" {
  description = "EKS Kubernetes API endpoint"
  value       = aws_eks_cluster.this.endpoint
}

output "cluster_ca_certificate" {
  description = "Base64-encoded cluster certificate authority data"
  value       = aws_eks_cluster.this.certificate_authority[0].data
}

output "cluster_role_arn" {
  description = "IAM role ARN used by the EKS control plane"
  value       = aws_iam_role.cluster.arn
}

output "oidc_provider_arn" {
  description = "IAM OIDC provider ARN for IRSA trust policies"
  value       = aws_iam_openid_connect_provider.cluster.arn
}

output "oidc_provider_url" {
  description = "OIDC issuer URL of the cluster (https://...)"
  value       = local.oidc_issuer
}

output "node_group_name" {
  description = "Managed node group name (petclinic-{env}-nodes)"
  value       = aws_eks_node_group.this.node_group_name
}

output "node_role_arn" {
  description = "IAM role ARN attached to worker nodes"
  value       = aws_iam_role.node.arn
}

output "ebs_csi_role_arn" {
  description = "IRSA role ARN for the EBS CSI controller service account"
  value       = aws_iam_role.ebs_csi.arn
}

output "kubeconfig_command" {
  description = "Command to write kubeconfig for this cluster for the deployer identity"
  value       = "aws eks update-kubeconfig --name ${aws_eks_cluster.this.name} --region ${local.region}"
}
