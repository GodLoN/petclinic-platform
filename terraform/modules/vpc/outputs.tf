output "vpc_id" {
  description = "VPC ID"
  value       = aws_vpc.this.id
}

output "public_subnet_ids" {
  description = "Public subnet IDs (one per availability zone, index-aligned with availability_zones)"
  value       = aws_subnet.public[*].id
}

output "internet_gateway_id" {
  description = "Internet Gateway ID attached to the VPC"
  value       = aws_internet_gateway.this.id
}

output "eks_cluster_sg_id" {
  description = "EKS control plane security group ID"
  value       = aws_security_group.eks_cluster.id
}

output "eks_node_sg_id" {
  description = "EKS worker node security group ID"
  value       = aws_security_group.eks_node.id
}

output "rds_sg_id" {
  description = "RDS MySQL security group ID"
  value       = aws_security_group.rds.id
}

output "alb_sg_id" {
  description = "Public ALB security group ID"
  value       = aws_security_group.alb.id
}
