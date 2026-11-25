output "openai_secret_arn" {
  description = "ARN of petclinic/{env}/openai-api-key. The secret exists but holds no value until it is entered manually."
  value       = aws_secretsmanager_secret.openai.arn
}

output "openai_secret_name" {
  description = "Name of the OpenAI API key secret"
  value       = aws_secretsmanager_secret.openai.name
}
