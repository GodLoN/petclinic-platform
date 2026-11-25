# secrets module: non-RDS application secrets in AWS Secrets Manager (PETPLAT-33).
# Spec: docs/technical-spec.md#secrets-management, #module-secrets.
#
# Terraform creates the OpenAI API key secret CONTAINER only. There is deliberately no
# aws_secretsmanager_secret_version and no variable that carries the key, so the value never enters
# Terraform variables, tfvars files, plans, logs or state. The value is entered manually, out of band
# (docs/secret-rotation.md). Departure from the tutorial and the spec, which pass the value as a
# sensitive variable.
#
# RDS credentials are NOT created here: the rds module owns petclinic/{env}/rds-credentials.

locals {
  common_tags = merge(
    {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
    },
    var.tags,
  )
}

resource "aws_secretsmanager_secret" "openai" {
  name                    = "${var.project}/${var.environment}/openai-api-key"
  description             = "OpenAI API key for genai-service. Value is set manually, never by Terraform."
  recovery_window_in_days = var.secret_recovery_window_days

  tags = local.common_tags
}
