# eks module: EKS control plane, ARM64 managed node group, OIDC provider (IRSA),
# access entry for the deployer, and pinned managed add-ons (PETPLAT-84).
# See docs/technical-spec.md#eks-cluster and docs/technical-spec.md#irsa-roles.

data "aws_partition" "current" {}

data "aws_region" "current" {}

locals {
  partition    = data.aws_partition.current.partition
  region       = data.aws_region.current.name
  cluster_name = "${var.project}-${var.environment}"
  node_group   = "${local.cluster_name}-nodes"
  oidc_issuer  = aws_eks_cluster.this.identity[0].oidc[0].issuer
  oidc_host    = replace(local.oidc_issuer, "https://", "")
  ebs_csi_sa   = "system:serviceaccount:kube-system:ebs-csi-controller-sa"

  common_tags = merge(
    {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
    },
    var.tags,
  )
}

# ---------------------------------------------------------------------------
# Cluster IAM role (AmazonEKSClusterPolicy)
# ---------------------------------------------------------------------------

resource "aws_iam_role" "cluster" {
  name = "${local.cluster_name}-eks-cluster-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "eks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = local.common_tags
}

resource "aws_iam_role_policy_attachment" "cluster_policy" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonEKSClusterPolicy"
}

# ---------------------------------------------------------------------------
# EKS control plane
#
# Security groups: vpc_config.security_group_ids = [cluster SG from the vpc module].
# EKS also creates its own cluster SG and attaches it to control-plane ENIs.
# ---------------------------------------------------------------------------

resource "aws_eks_cluster" "this" {
  name     = local.cluster_name
  role_arn = aws_iam_role.cluster.arn
  version  = var.cluster_version

  enabled_cluster_log_types = ["api", "audit", "authenticator"]

  access_config {
    authentication_mode = "API_AND_CONFIG_MAP"
    # The Terraform caller is granted admin through an explicit access entry below,
    # so the bootstrap grant is turned off to keep a single, reviewable admin path.
    bootstrap_cluster_creator_admin_permissions = false
  }

  vpc_config {
    subnet_ids         = var.subnet_ids
    security_group_ids = [var.cluster_sg_id]

    # Public endpoint restricted to public_access_cidrs (spec: public endpoint, CIDR-restricted).
    # Private access is also enabled so nodes in the VPC reach the API through private ENIs.
    # Without it, nodes would use their public IPs, which are not in the CIDR allow-list.
    endpoint_public_access  = true
    endpoint_private_access = true
    public_access_cidrs     = var.public_access_cidrs
  }

  tags = local.common_tags

  depends_on = [aws_iam_role_policy_attachment.cluster_policy]
}

# ---------------------------------------------------------------------------
# OIDC provider for IRSA
# ---------------------------------------------------------------------------

data "tls_certificate" "cluster" {
  url = local.oidc_issuer
}

resource "aws_iam_openid_connect_provider" "cluster" {
  url             = local.oidc_issuer
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = [data.tls_certificate.cluster.certificates[0].sha1_fingerprint]

  tags = local.common_tags
}

# ---------------------------------------------------------------------------
# Deployer access (EKS access entry, cluster-admin scope)
# ---------------------------------------------------------------------------

resource "aws_eks_access_entry" "deployer" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = var.deployer_principal_arn
  type          = "STANDARD"

  tags = local.common_tags
}

resource "aws_eks_access_policy_association" "deployer" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = aws_eks_access_entry.deployer.principal_arn
  policy_arn    = "arn:${local.partition}:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"

  access_scope {
    type = "cluster"
  }
}

# ---------------------------------------------------------------------------
# Worker node IAM role
# ---------------------------------------------------------------------------

resource "aws_iam_role" "node" {
  name = "${local.cluster_name}-eks-node-role"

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

resource "aws_iam_role_policy_attachment" "node_worker" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonEKSWorkerNodePolicy"
}

resource "aws_iam_role_policy_attachment" "node_cni" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonEKS_CNI_Policy"
}

resource "aws_iam_role_policy_attachment" "node_ecr_readonly" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

# ---------------------------------------------------------------------------
# Launch template: attaches the node SG, encrypted gp3 root volume, IMDSv2.
#
# Managed node groups cannot take security groups directly, so the node SG is
# set here. disk_size cannot be combined with a launch template, so the root
# volume is declared in block_device_mappings instead.
# ---------------------------------------------------------------------------

resource "aws_launch_template" "nodes" {
  name_prefix            = "${local.node_group}-"
  vpc_security_group_ids = [var.node_sg_id]

  block_device_mappings {
    device_name = "/dev/xvda"

    ebs {
      volume_size           = var.node_disk_size
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  tag_specifications {
    resource_type = "instance"
    tags          = local.common_tags
  }

  tag_specifications {
    resource_type = "volume"
    tags          = local.common_tags
  }

  tags = local.common_tags
}

# ---------------------------------------------------------------------------
# Managed ARM64 node group (AL2023_ARM_64_STANDARD, Graviton t4g.small)
# ---------------------------------------------------------------------------

resource "aws_eks_node_group" "this" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = local.node_group
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = var.subnet_ids

  ami_type       = var.node_ami_type
  capacity_type  = "ON_DEMAND"
  instance_types = var.node_instance_types

  scaling_config {
    min_size     = var.node_min_size
    max_size     = var.node_max_size
    desired_size = var.node_desired_size
  }

  update_config {
    max_unavailable = 1
  }

  # Cross-variable check. Kept as a precondition (not a variable validation) so it
  # works on Terraform >= 1.6, the minimum declared in versions.tf.
  lifecycle {
    precondition {
      condition     = var.node_min_size <= var.node_desired_size && var.node_desired_size <= var.node_max_size
      error_message = "node_min_size <= node_desired_size <= node_max_size must hold."
    }
  }

  launch_template {
    id      = aws_launch_template.nodes.id
    version = aws_launch_template.nodes.latest_version
  }

  labels = merge(
    var.node_labels,
    {
      environment = var.environment
      managed-by  = "terraform"
    },
  )

  dynamic "taint" {
    for_each = var.node_taints
    content {
      key    = taint.value.key
      value  = taint.value.value
      effect = taint.value.effect
    }
  }

  tags = local.common_tags

  depends_on = [
    aws_iam_role_policy_attachment.node_worker,
    aws_iam_role_policy_attachment.node_cni,
    aws_iam_role_policy_attachment.node_ecr_readonly,
    aws_eks_addon.vpc_cni,
  ]
}

# ---------------------------------------------------------------------------
# EBS CSI driver IRSA role (scoped to kube-system/ebs-csi-controller-sa)
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "ebs_csi_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.cluster.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:sub"
      values   = [local.ebs_csi_sa]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ebs_csi" {
  name               = "${var.project}-${var.environment}-ebs-csi-role"
  assume_role_policy = data.aws_iam_policy_document.ebs_csi_trust.json

  tags = local.common_tags
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  role       = aws_iam_role.ebs_csi.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

# ---------------------------------------------------------------------------
# Managed add-ons (PETPLAT-84). Versions come from var.addon_versions (pinned).
#
# Ordering: vpc-cni is created before the node group so nodes can get pod networking.
# coredns and aws-ebs-csi-driver schedule pods onto nodes, so they wait for the node group.
# ---------------------------------------------------------------------------

resource "aws_eks_addon" "kube_proxy" {
  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = "kube-proxy"
  addon_version               = var.addon_versions.kube-proxy
  resolve_conflicts_on_create = var.addon_conflict_resolution
  resolve_conflicts_on_update = var.addon_conflict_resolution

  tags = local.common_tags
}

resource "aws_eks_addon" "vpc_cni" {
  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = "vpc-cni"
  addon_version               = var.addon_versions.vpc-cni
  resolve_conflicts_on_create = var.addon_conflict_resolution
  resolve_conflicts_on_update = var.addon_conflict_resolution

  tags = local.common_tags

  # vpc-cni uses the node role (AmazonEKS_CNI_Policy), not IRSA.
  depends_on = [aws_iam_role_policy_attachment.node_cni]
}

resource "aws_eks_addon" "coredns" {
  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = "coredns"
  addon_version               = var.addon_versions.coredns
  resolve_conflicts_on_create = var.addon_conflict_resolution
  resolve_conflicts_on_update = var.addon_conflict_resolution

  tags = local.common_tags

  depends_on = [aws_eks_node_group.this]
}

resource "aws_eks_addon" "ebs_csi" {
  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = "aws-ebs-csi-driver"
  addon_version               = var.addon_versions.aws-ebs-csi-driver
  service_account_role_arn    = aws_iam_role.ebs_csi.arn
  resolve_conflicts_on_create = var.addon_conflict_resolution
  resolve_conflicts_on_update = var.addon_conflict_resolution

  tags = local.common_tags

  depends_on = [
    aws_eks_node_group.this,
    aws_iam_role_policy_attachment.ebs_csi,
  ]
}
