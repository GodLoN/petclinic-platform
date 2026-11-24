# No password or secret contents are exported. Read the secret through Secrets Manager (ARN below).

output "endpoint" {
  description = "RDS endpoint hostname (no port). Use in the JDBC URL: jdbc:mysql://{endpoint}:3306/petclinic"
  value       = aws_db_instance.this.address
}

output "port" {
  description = "RDS MySQL port"
  value       = aws_db_instance.this.port
}

output "db_instance_id" {
  description = "RDS instance identifier (petclinic-{env}-mysql)"
  value       = aws_db_instance.this.identifier
}

output "secret_arn" {
  description = "Secrets Manager ARN of petclinic/{env}/rds-credentials (JSON: username, password)"
  value       = aws_secretsmanager_secret.rds.arn
}
