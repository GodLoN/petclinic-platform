output "karpenter_role_arn" {
  description = "Controller IRSA role ARN (annotate the karpenter ServiceAccount with it)."
  value       = aws_iam_role.controller.arn
}

output "karpenter_role_name" {
  description = "Controller IRSA role name."
  value       = aws_iam_role.controller.name
}

output "karpenter_queue_name" {
  description = "Interruption queue name (Helm value settings.interruptionQueue)."
  value       = aws_sqs_queue.interruption.name
}

output "karpenter_queue_arn" {
  description = "Interruption queue ARN."
  value       = aws_sqs_queue.interruption.arn
}

output "node_role_arn" {
  description = "IAM role of Karpenter-launched nodes (the access entry principal)."
  value       = aws_iam_role.node.arn
}

output "node_role_name" {
  description = "IAM role name of Karpenter-launched nodes."
  value       = aws_iam_role.node.name
}

output "karpenter_instance_profile_name" {
  description = "Instance profile for EC2NodeClass spec.instanceProfile."
  value       = aws_iam_instance_profile.node.name
}

output "discovery_tag_key" {
  description = "Tag key used by EC2NodeClass subnet and security-group selectors."
  value       = "karpenter.sh/discovery"
}

output "discovery_tag_value" {
  description = "Tag value used by EC2NodeClass subnet and security-group selectors."
  value       = var.cluster_name
}
