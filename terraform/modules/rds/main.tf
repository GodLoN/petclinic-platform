# rds module: one MySQL 8.4 instance (single-AZ, private) hosting the shared `petclinic` database,
# a parameter group for utf8mb4, and a Secrets Manager secret holding the master credentials.
#
# Spec: docs/technical-spec.md#rds-database, #secrets-management, #module-rds (PETPLAT-22, 23, 24, 25, 27).
# Security group: the EXISTING rds SG from the vpc module (3306 from EKS nodes only). This module
# does not create security groups or ingress rules.
#
# PETPLAT-23 limitation: sensitive = true only redacts CLI and plan output. The generated password
# and the secret JSON are still stored in Terraform state. Protect the state bucket accordingly.
# See terraform/modules/rds/README.md.

locals {
  name            = "${var.project}-${var.environment}"
  db_identifier   = "${local.name}-mysql"
  db_name         = "petclinic"
  master_username = "petclinic"
  secret_name     = "petclinic/${var.environment}/rds-credentials"

  # Required tags are merged last so a caller cannot override Project, Environment or ManagedBy.
  common_tags = merge(
    var.tags,
    {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
    },
  )
}

# ---------------------------------------------------------------------------
# Master password (16+ chars). Excludes characters RDS MySQL rejects (/ @ " space)
# and braces, so the value is safe in JSON and in JDBC/Spring properties.
# ---------------------------------------------------------------------------

resource "random_password" "master" {
  length           = 24
  special          = true
  override_special = "!#$%&*()-_=+[]<>:?"
  min_lower        = 2
  min_upper        = 2
  min_numeric      = 2
  min_special      = 2
}

# ---------------------------------------------------------------------------
# Networking: DB subnet group over the existing VPC subnets
# ---------------------------------------------------------------------------

resource "aws_db_subnet_group" "this" {
  name        = "${local.name}-db-subnets"
  description = "DB subnets for ${local.db_identifier}"
  subnet_ids  = var.subnet_ids

  tags = local.common_tags
}

# ---------------------------------------------------------------------------
# Parameter group: family must match the engine major version (mysql8.4 for 8.4.x)
# ---------------------------------------------------------------------------

resource "aws_db_parameter_group" "this" {
  name        = "${local.name}-mysql-params"
  family      = var.parameter_group_family
  description = "utf8mb4 defaults for ${local.db_identifier}"

  parameter {
    name  = "character_set_server"
    value = "utf8mb4"
  }

  parameter {
    name  = "collation_server"
    value = "utf8mb4_unicode_ci"
  }

  tags = local.common_tags
}

# ---------------------------------------------------------------------------
# Instance
# ---------------------------------------------------------------------------

resource "aws_db_instance" "this" {
  identifier = local.db_identifier

  engine         = "mysql"
  engine_version = var.engine_version
  instance_class = var.instance_class

  db_name  = local.db_name
  username = local.master_username
  password = random_password.master.result

  allocated_storage     = var.allocated_storage
  max_allocated_storage = var.max_allocated_storage # storage autoscaling ceiling
  storage_type          = var.storage_type
  storage_encrypted     = true # AWS-managed KMS key (aws/rds)

  engine_lifecycle_support = var.engine_lifecycle_support

  multi_az               = var.multi_az
  publicly_accessible    = false
  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [var.security_group_id]
  parameter_group_name   = aws_db_parameter_group.this.name

  backup_retention_period = var.backup_retention_period
  backup_window           = "02:00-03:00"
  maintenance_window      = "sun:03:30-sun:04:30"
  copy_tags_to_snapshot   = true

  deletion_protection       = var.deletion_protection
  skip_final_snapshot       = var.skip_final_snapshot
  final_snapshot_identifier = var.skip_final_snapshot ? null : "${local.db_identifier}-final"

  auto_minor_version_upgrade = true
  apply_immediately          = false

  tags = local.common_tags
}

# ---------------------------------------------------------------------------
# Secrets Manager: single JSON secret { "username": ..., "password": ... }
# Same generated password as the instance above.
# ---------------------------------------------------------------------------

resource "aws_secretsmanager_secret" "rds" {
  name                    = local.secret_name
  description             = "RDS master credentials for ${local.db_identifier}"
  recovery_window_in_days = var.secret_recovery_window_days

  tags = local.common_tags
}

resource "aws_secretsmanager_secret_version" "rds" {
  secret_id = aws_secretsmanager_secret.rds.id

  secret_string = jsonencode({
    username = local.master_username
    password = random_password.master.result
  })
}
