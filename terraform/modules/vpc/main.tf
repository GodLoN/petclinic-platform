# vpc module: all-public VPC (no NAT, no private subnets) per ADR-0001.
# Security groups are the perimeter. See docs/technical-spec.md#vpc-network-design
# and docs/technical-spec.md#security-groups.

locals {
  name_prefix = "${var.project}-${var.environment}"
  cluster_tag = "kubernetes.io/cluster/${local.name_prefix}"

  karpenter_discovery_tags = var.enable_karpenter_discovery ? {
    "karpenter.sh/discovery" = local.name_prefix
  } : {}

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
# VPC, Internet Gateway, public route table
# ---------------------------------------------------------------------------

resource "aws_vpc" "this" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-vpc"
  })
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-igw"
  })
}

resource "aws_subnet" "public" {
  count = length(var.public_subnet_cidrs)

  vpc_id                  = aws_vpc.this.id
  cidr_block              = var.public_subnet_cidrs[count.index]
  availability_zone       = var.availability_zones[count.index]
  map_public_ip_on_launch = true

  tags = merge(local.common_tags, {
    Name                     = "${local.name_prefix}-public-${var.availability_zones[count.index]}"
    (local.cluster_tag)      = "shared"
    "kubernetes.io/role/elb" = "1"
  }, local.karpenter_discovery_tags)
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.this.id
  }

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-public-rt"
  })
}

resource "aws_route_table_association" "public" {
  count = length(aws_subnet.public)

  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

# ---------------------------------------------------------------------------
# Baseline security groups (docs/technical-spec.md#security-groups)
#
# Groups are created empty and every rule is a standalone aws_security_group_rule.
# This avoids the EKS cluster <-> node cyclic reference and keeps all rules in one
# style (never mix inline rules with standalone rules on the same group).
# ---------------------------------------------------------------------------

resource "aws_security_group" "eks_cluster" {
  name        = "${local.name_prefix}-eks-cluster-sg"
  description = "EKS control plane (${local.name_prefix})"
  vpc_id      = aws_vpc.this.id

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-eks-cluster-sg"
  })
}

resource "aws_security_group" "eks_node" {
  name        = "${local.name_prefix}-eks-node-sg"
  description = "EKS worker nodes (${local.name_prefix})"
  vpc_id      = aws_vpc.this.id

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-eks-node-sg"
  }, local.karpenter_discovery_tags)
}

resource "aws_security_group" "rds" {
  name        = "${local.name_prefix}-rds-sg"
  description = "RDS MySQL, reachable only from EKS nodes (${local.name_prefix})"
  vpc_id      = aws_vpc.this.id

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-rds-sg"
  })
}

resource "aws_security_group" "alb" {
  name        = "${local.name_prefix}-alb-sg"
  description = "Public ALB, HTTP/HTTPS from internet (${local.name_prefix})"
  vpc_id      = aws_vpc.this.id

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-alb-sg"
  })
}

# --- EKS cluster SG ---------------------------------------------------------

resource "aws_security_group_rule" "eks_cluster_ingress_api_from_nodes" {
  type                     = "ingress"
  security_group_id        = aws_security_group.eks_cluster.id
  description              = "API server access from worker nodes"
  protocol                 = "tcp"
  from_port                = 443
  to_port                  = 443
  source_security_group_id = aws_security_group.eks_node.id
}

resource "aws_security_group_rule" "eks_cluster_egress_all" {
  type              = "egress"
  security_group_id = aws_security_group.eks_cluster.id
  description       = "All outbound"
  protocol          = "-1"
  from_port         = 0
  to_port           = 0
  cidr_blocks       = ["0.0.0.0/0"]
}

# --- EKS node SG ------------------------------------------------------------

resource "aws_security_group_rule" "eks_node_ingress_all_from_cluster" {
  type                     = "ingress"
  security_group_id        = aws_security_group.eks_node.id
  description              = "All traffic from EKS control plane (includes kubelet 10250)"
  protocol                 = "-1"
  from_port                = 0
  to_port                  = 0
  source_security_group_id = aws_security_group.eks_cluster.id
}

resource "aws_security_group_rule" "eks_node_ingress_self" {
  type              = "ingress"
  security_group_id = aws_security_group.eks_node.id
  description       = "Inter-node communication"
  protocol          = "-1"
  from_port         = 0
  to_port           = 0
  self              = true
}

resource "aws_security_group_rule" "eks_node_ingress_nodeport_from_alb" {
  type                     = "ingress"
  security_group_id        = aws_security_group.eks_node.id
  description              = "NodePort services from ALB"
  protocol                 = "tcp"
  from_port                = 30000
  to_port                  = 32767
  source_security_group_id = aws_security_group.alb.id
}

resource "aws_security_group_rule" "eks_node_egress_all" {
  type              = "egress"
  security_group_id = aws_security_group.eks_node.id
  description       = "All outbound (ECR, S3, Secrets Manager, RDS via public subnets)"
  protocol          = "-1"
  from_port         = 0
  to_port           = 0
  cidr_blocks       = ["0.0.0.0/0"]
}

# --- RDS SG -----------------------------------------------------------------

resource "aws_security_group_rule" "rds_ingress_mysql_from_nodes" {
  type                     = "ingress"
  security_group_id        = aws_security_group.rds.id
  description              = "MySQL from EKS worker nodes only"
  protocol                 = "tcp"
  from_port                = 3306
  to_port                  = 3306
  source_security_group_id = aws_security_group.eks_node.id
}

# --- ALB SG -----------------------------------------------------------------

resource "aws_security_group_rule" "alb_ingress_http" {
  type              = "ingress"
  security_group_id = aws_security_group.alb.id
  description       = "HTTP from internet"
  protocol          = "tcp"
  from_port         = 80
  to_port           = 80
  cidr_blocks       = ["0.0.0.0/0"]
}

resource "aws_security_group_rule" "alb_ingress_https" {
  type              = "ingress"
  security_group_id = aws_security_group.alb.id
  description       = "HTTPS from internet"
  protocol          = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_blocks       = ["0.0.0.0/0"]
}

resource "aws_security_group_rule" "alb_egress_nodeport_to_nodes" {
  type                     = "egress"
  security_group_id        = aws_security_group.alb.id
  description              = "To worker nodes (target group NodePorts)"
  protocol                 = "tcp"
  from_port                = 30000
  to_port                  = 32767
  source_security_group_id = aws_security_group.eks_node.id
}

resource "aws_security_group_rule" "alb_egress_healthcheck_to_nodes" {
  type                     = "egress"
  security_group_id        = aws_security_group.alb.id
  description              = "Health checks to worker nodes"
  protocol                 = "tcp"
  from_port                = 8080
  to_port                  = 8080
  source_security_group_id = aws_security_group.eks_node.id
}
