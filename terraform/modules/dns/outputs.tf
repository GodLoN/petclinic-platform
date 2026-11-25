output "zone_id" {
  description = "Route 53 hosted zone ID (created or looked up)"
  value       = local.zone_id
}

output "zone_name" {
  description = "Domain served by the hosted zone"
  value       = var.domain_name
}

output "name_servers" {
  description = "The four AWS nameservers to enter at the registrar (DomainKing) to delegate the domain"
  value       = local.zone_name_servers
}

output "certificate_arn" {
  description = "ARN of the REQUESTED ACM certificate. It may still be PENDING_VALIDATION. Do not use it on an Ingress until certificate_ready is true. Use validated_certificate_arn instead."
  value       = aws_acm_certificate.this.arn
}

output "certificate_status" {
  description = "ACM status as of the last refresh (PENDING_VALIDATION until the domain is delegated and validated, then ISSUED)"
  value       = aws_acm_certificate.this.status
}

output "certificate_state" {
  description = "validation_disabled: wait_for_validation is false, nothing waited for ACM (certificate_status is usually PENDING_VALIDATION). validation_pending: waiting was requested but ACM validation has not completed. validated: ACM validation completed and validated_certificate_arn is set."
  value = (
    !var.wait_for_validation ? "validation_disabled" :
    length(aws_acm_certificate_validation.this) > 0 ? "validated" : "validation_pending"
  )
}

output "certificate_ready" {
  description = "true only in the validated state"
  value       = length(aws_acm_certificate_validation.this) > 0
}

output "validated_certificate_arn" {
  description = "Certificate ARN that is validated and ready for the Ingress. null until wait_for_validation = true has applied successfully."
  value       = try(aws_acm_certificate_validation.this[0].certificate_arn, null)
}

output "alias_record_fqdn" {
  description = "FQDN of the ALB alias record, or null while alb_name is empty"
  value       = try(aws_route53_record.alias[0].fqdn, null)
}
