# karpenter module: AWS-side resources for Karpenter v1.15.x (controller IRSA role, node role and
# instance profile, EKS access entry, interruption queue and EventBridge rules, discovery tags).
# Derived from the official CloudFormation template for the pinned release, split into scoped
# managed policies. The controller itself and the NodePool/EC2NodeClass objects are installed from
# k8s/base/karpenter/ (see docs/scaling-guide.md).

data "aws_partition" "current" {}
data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

locals {
  partition   = data.aws_partition.current.partition
  region      = data.aws_region.current.name
  account_id  = data.aws_caller_identity.current.account_id
  name        = "${var.project}-${var.environment}"
  oidc_host   = replace(var.oidc_provider_url, "https://", "")
  sa_subject  = "system:serviceaccount:${var.controller_namespace}:${var.controller_service_account}"
  cluster     = var.cluster_name
  cluster_arn = "arn:${local.partition}:eks:${local.region}:${local.account_id}:cluster/${var.cluster_name}"

  common_tags = merge(
    {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
    },
    var.tags,
  )

  ec2_regional = "arn:${local.partition}:ec2:${local.region}"
  owned_tag    = "kubernetes.io/cluster/${var.cluster_name}"
}

# ---------------------------------------------------------------------------
# Node role, instance profile and EKS access entry (Karpenter-launched nodes)
# ---------------------------------------------------------------------------

resource "aws_iam_role" "node" {
  name = "${local.name}-karpenter-node-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = local.common_tags
}

resource "aws_iam_role_policy_attachment" "node" {
  for_each = toset([
    "AmazonEKSWorkerNodePolicy",
    "AmazonEKS_CNI_Policy",
    "AmazonEC2ContainerRegistryPullOnly",
    "AmazonSSMManagedInstanceCore",
  ])

  role       = aws_iam_role.node.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/${each.key}"
}

resource "aws_iam_instance_profile" "node" {
  name = "${local.name}-karpenter-node-profile"
  role = aws_iam_role.node.name

  tags = local.common_tags
}

# Nodes join through an access entry (the cluster uses API_AND_CONFIG_MAP), not aws-auth.
# EC2_LINUX attaches the system:nodes group automatically.
resource "aws_eks_access_entry" "node" {
  cluster_name  = var.cluster_name
  principal_arn = aws_iam_role.node.arn
  type          = "EC2_LINUX"

  tags = local.common_tags
}

# ---------------------------------------------------------------------------
# Controller IRSA role
# ---------------------------------------------------------------------------

resource "aws_iam_role" "controller" {
  name = "${local.name}-karpenter-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = var.oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "${local.oidc_host}:sub" = local.sa_subject
          "${local.oidc_host}:aud" = "sts.amazonaws.com"
        }
      }
    }]
  })

  tags = local.common_tags
}

# EC2 lifecycle: launch, tag and terminate only resources that belong to this cluster and a NodePool.
resource "aws_iam_policy" "node_lifecycle" {
  name        = "${local.name}-karpenter-node-lifecycle"
  description = "Karpenter controller: scoped EC2 launch, tag and terminate for ${var.cluster_name}"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowScopedEC2InstanceAccessActions"
        Effect = "Allow"
        Action = ["ec2:RunInstances", "ec2:CreateFleet"]
        Resource = [
          "${local.ec2_regional}::image/*",
          "${local.ec2_regional}::snapshot/*",
          "${local.ec2_regional}:*:security-group/*",
          "${local.ec2_regional}:*:subnet/*",
          "${local.ec2_regional}:*:capacity-reservation/*",
          "${local.ec2_regional}:*:placement-group/*",
        ]
      },
      {
        Sid      = "AllowScopedEC2LaunchTemplateAccessActions"
        Effect   = "Allow"
        Action   = ["ec2:RunInstances", "ec2:CreateFleet"]
        Resource = "${local.ec2_regional}:*:launch-template/*"
        Condition = {
          StringEquals = { "aws:ResourceTag/${local.owned_tag}" = "owned" }
          StringLike   = { "aws:ResourceTag/karpenter.sh/nodepool" = "*" }
        }
      },
      {
        Sid    = "AllowScopedEC2InstanceActionsWithTags"
        Effect = "Allow"
        Action = ["ec2:RunInstances", "ec2:CreateFleet", "ec2:CreateLaunchTemplate"]
        Resource = [
          "${local.ec2_regional}:*:fleet/*",
          "${local.ec2_regional}:*:instance/*",
          "${local.ec2_regional}:*:volume/*",
          "${local.ec2_regional}:*:network-interface/*",
          "${local.ec2_regional}:*:launch-template/*",
          "${local.ec2_regional}:*:spot-instances-request/*",
        ]
        Condition = {
          StringEquals = {
            "aws:RequestTag/${local.owned_tag}"   = "owned"
            "aws:RequestTag/eks:eks-cluster-name" = var.cluster_name
          }
          StringLike = { "aws:RequestTag/karpenter.sh/nodepool" = "*" }
        }
      },
      {
        Sid    = "AllowScopedResourceCreationTagging"
        Effect = "Allow"
        Action = "ec2:CreateTags"
        Resource = [
          "${local.ec2_regional}:*:fleet/*",
          "${local.ec2_regional}:*:instance/*",
          "${local.ec2_regional}:*:volume/*",
          "${local.ec2_regional}:*:network-interface/*",
          "${local.ec2_regional}:*:launch-template/*",
          "${local.ec2_regional}:*:spot-instances-request/*",
        ]
        Condition = {
          StringEquals = {
            "aws:RequestTag/${local.owned_tag}"   = "owned"
            "aws:RequestTag/eks:eks-cluster-name" = var.cluster_name
            "ec2:CreateAction"                    = ["RunInstances", "CreateFleet", "CreateLaunchTemplate"]
          }
          StringLike = { "aws:RequestTag/karpenter.sh/nodepool" = "*" }
        }
      },
      {
        Sid      = "AllowScopedResourceTagging"
        Effect   = "Allow"
        Action   = "ec2:CreateTags"
        Resource = "${local.ec2_regional}:*:instance/*"
        Condition = {
          StringEquals                = { "aws:ResourceTag/${local.owned_tag}" = "owned" }
          StringLike                  = { "aws:ResourceTag/karpenter.sh/nodepool" = "*" }
          StringEqualsIfExists        = { "aws:RequestTag/eks:eks-cluster-name" = var.cluster_name }
          "ForAllValues:StringEquals" = { "aws:TagKeys" = ["eks:eks-cluster-name", "karpenter.sh/nodeclaim", "Name"] }
        }
      },
      {
        Sid    = "AllowScopedDeletion"
        Effect = "Allow"
        Action = ["ec2:TerminateInstances", "ec2:DeleteLaunchTemplate"]
        Resource = [
          "${local.ec2_regional}:*:instance/*",
          "${local.ec2_regional}:*:launch-template/*",
        ]
        Condition = {
          StringEquals = { "aws:ResourceTag/${local.owned_tag}" = "owned" }
          StringLike   = { "aws:ResourceTag/karpenter.sh/nodepool" = "*" }
        }
      },
    ]
  })

  tags = local.common_tags
}

# Integration: pass only the Karpenter node role, read the instance profile, describe this cluster, read the queue.
# The instance profile is created here, so none of the iam:Create/Tag/Delete*InstanceProfile actions are granted.
resource "aws_iam_policy" "integration" {
  name        = "${local.name}-karpenter-integration"
  description = "Karpenter controller: PassRole to the node role, EKS describe, interruption queue read"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "AllowPassingInstanceRole"
        Effect   = "Allow"
        Action   = "iam:PassRole"
        Resource = aws_iam_role.node.arn
        Condition = {
          StringEquals = { "iam:PassedToService" = "ec2.amazonaws.com" }
        }
      },
      {
        Sid      = "AllowReadStaticInstanceProfile"
        Effect   = "Allow"
        Action   = "iam:GetInstanceProfile"
        Resource = aws_iam_instance_profile.node.arn
      },
      {
        Sid      = "AllowAPIServerEndpointDiscovery"
        Effect   = "Allow"
        Action   = "eks:DescribeCluster"
        Resource = local.cluster_arn
      },
      {
        Sid      = "AllowInterruptionQueueActions"
        Effect   = "Allow"
        Action   = ["sqs:DeleteMessage", "sqs:GetQueueUrl", "sqs:ReceiveMessage"]
        Resource = aws_sqs_queue.interruption.arn
      },
    ]
  })

  tags = local.common_tags
}

# Read-only discovery. Most Describe* actions do not support resource-level scoping; the region
# condition is the narrowest control available.
resource "aws_iam_policy" "resource_discovery" {
  name        = "${local.name}-karpenter-resource-discovery"
  description = "Karpenter controller: read-only EC2, SSM and pricing discovery"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowRegionalReadActions"
        Effect = "Allow"
        Action = [
          "ec2:DescribeCapacityReservations",
          "ec2:DescribeImages",
          "ec2:DescribeInstances",
          "ec2:DescribeInstanceStatus",
          "ec2:DescribeInstanceTypeOfferings",
          "ec2:DescribeInstanceTypes",
          "ec2:DescribeLaunchTemplates",
          "ec2:DescribePlacementGroups",
          "ec2:DescribeSecurityGroups",
          "ec2:DescribeSpotPriceHistory",
          "ec2:DescribeSubnets",
        ]
        Resource  = "*"
        Condition = { StringEquals = { "aws:RequestedRegion" = local.region } }
      },
      {
        Sid      = "AllowSSMReadActions"
        Effect   = "Allow"
        Action   = "ssm:GetParameter"
        Resource = "arn:${local.partition}:ssm:${local.region}::parameter/aws/service/*"
      },
      {
        Sid      = "AllowPricingReadActions"
        Effect   = "Allow"
        Action   = "pricing:GetProducts"
        Resource = "*"
      },
      {
        Sid      = "AllowUnscopedInstanceProfileListAction"
        Effect   = "Allow"
        Action   = "iam:ListInstanceProfiles"
        Resource = "*"
      },
    ]
  })

  tags = local.common_tags
}

resource "aws_iam_role_policy_attachment" "controller" {
  for_each = {
    node_lifecycle     = aws_iam_policy.node_lifecycle.arn
    integration        = aws_iam_policy.integration.arn
    resource_discovery = aws_iam_policy.resource_discovery.arn
  }

  role       = aws_iam_role.controller.name
  policy_arn = each.value
}

# ---------------------------------------------------------------------------
# Interruption queue, queue policy, EventBridge rules and targets
# ---------------------------------------------------------------------------

resource "aws_sqs_queue" "interruption" {
  name                      = "${local.name}-karpenter-interruption"
  message_retention_seconds = var.queue_message_retention_seconds
  sqs_managed_sse_enabled   = true

  tags = local.common_tags
}

locals {
  interruption_events = {
    health-event = {
      source      = "aws.health"
      detail_type = "AWS Health Event"
    }
    spot-interruption = {
      source      = "aws.ec2"
      detail_type = "EC2 Spot Instance Interruption Warning"
    }
    rebalance = {
      source      = "aws.ec2"
      detail_type = "EC2 Instance Rebalance Recommendation"
    }
    instance-state-change = {
      source      = "aws.ec2"
      detail_type = "EC2 Instance State-change Notification"
    }
  }
}

resource "aws_cloudwatch_event_rule" "interruption" {
  for_each = local.interruption_events

  name        = "${local.name}-karpenter-${each.key}"
  description = "Karpenter interruption: ${each.value.detail_type}"

  event_pattern = jsonencode({
    source        = [each.value.source]
    "detail-type" = [each.value.detail_type]
  })

  tags = local.common_tags
}

resource "aws_cloudwatch_event_target" "interruption" {
  for_each = local.interruption_events

  rule      = aws_cloudwatch_event_rule.interruption[each.key].name
  target_id = "KarpenterInterruptionQueueTarget"
  arn       = aws_sqs_queue.interruption.arn
}

# Only EventBridge may publish, and only from this module's four rules; plain HTTP is denied.
resource "aws_sqs_queue_policy" "interruption" {
  queue_url = aws_sqs_queue.interruption.id

  policy = jsonencode({
    Version = "2012-10-17"
    Id      = "KarpenterInterruptionQueuePolicy"
    Statement = [
      {
        Sid       = "AllowEventBridgeRulesToSend"
        Effect    = "Allow"
        Principal = { Service = "events.amazonaws.com" }
        Action    = "sqs:SendMessage"
        Resource  = aws_sqs_queue.interruption.arn
        Condition = {
          ArnEquals = { "aws:SourceArn" = [for r in aws_cloudwatch_event_rule.interruption : r.arn] }
        }
      },
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "sqs:*"
        Resource  = aws_sqs_queue.interruption.arn
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
    ]
  })
}

# ---------------------------------------------------------------------------
# Discovery tags. Added to existing subnets and to the ONE node security group, so the EC2NodeClass
# selectors cannot match the cluster SG, the RDS SG, the ALB SG or any other group.
# ---------------------------------------------------------------------------

resource "aws_ec2_tag" "subnet" {
  count = length(var.discovery_subnet_ids)

  resource_id = var.discovery_subnet_ids[count.index]
  key         = "karpenter.sh/discovery"
  value       = var.cluster_name
}

resource "aws_ec2_tag" "security_group" {
  resource_id = var.discovery_security_group_id
  key         = "karpenter.sh/discovery"
  value       = var.cluster_name
}
