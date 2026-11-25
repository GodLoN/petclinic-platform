# dns module: public Route 53 hosted zone (created or looked up), hostname-specific ACM
# certificate with DNS validation, and an optional alias A record to the ALB.
# Spec: docs/technical-spec.md#dns-and-ingress, #module-dns (PETPLAT-28, 31, 32).
#
# Ownership: the dev root creates the single hosted zone (create_zone = true). The prod root
# looks it up (create_zone = false) so there is never a duplicate zone with different nameservers.
#
# Staged certificate validation: ACM validates only after the registrar delegates the domain to
# this zone's nameservers. Apply with wait_for_validation = false first, update the registrar, then
# set wait_for_validation = true. certificate_arn is the REQUESTED certificate. Only
# validated_certificate_arn (non-null once validation finished) is safe to put on an Ingress.

locals {
  zone_id = var.create_zone ? aws_route53_zone.this[0].zone_id : data.aws_route53_zone.existing[0].zone_id

  zone_name_servers = var.create_zone ? aws_route53_zone.this[0].name_servers : data.aws_route53_zone.existing[0].name_servers

  name_prefix = "${var.project}-${var.environment}"

  common_tags = merge(
    {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
    },
    var.tags,
  )

  create_alias = var.alb_name != ""
}

# ---------------------------------------------------------------------------
# Hosted zone: created by the owner environment (dev), looked up by the others.
# No prevent_destroy on purpose: course cleanup must stay possible. Recreating the zone
# assigns four NEW nameservers, so the registrar (DomainKing) must be updated again.
# ---------------------------------------------------------------------------

resource "aws_route53_zone" "this" {
  count = var.create_zone ? 1 : 0

  name    = var.domain_name
  comment = "Public zone for ${var.domain_name} (owned by the ${var.environment} environment)"

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-zone" })
}

data "aws_route53_zone" "existing" {
  count = var.create_zone ? 0 : 1

  name         = var.domain_name
  private_zone = false
}

# ---------------------------------------------------------------------------
# ACM certificate (eu-central-1, same region as the ALB), single hostname, DNS validation
# ---------------------------------------------------------------------------

resource "aws_acm_certificate" "this" {
  domain_name       = var.certificate_domain_name
  validation_method = "DNS"

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-cert" })

  lifecycle {
    create_before_destroy = true

    precondition {
      condition = (
        var.certificate_domain_name == var.domain_name ||
        endswith(var.certificate_domain_name, ".${var.domain_name}")
      )
      error_message = "certificate_domain_name must equal domain_name or be a subdomain of it."
    }
  }
}

resource "aws_route53_record" "validation" {
  for_each = {
    for dvo in aws_acm_certificate.this.domain_validation_options : dvo.domain_name => {
      name   = dvo.resource_record_name
      record = dvo.resource_record_value
      type   = dvo.resource_record_type
    }
  }

  zone_id         = local.zone_id
  name            = each.value.name
  type            = each.value.type
  records         = [each.value.record]
  ttl             = 60
  allow_overwrite = true
}

# Waits until ACM reports ISSUED. Created only after the registrar delegates the domain to this
# zone. With wait_for_validation = false the certificate stays PENDING_VALIDATION.
resource "aws_acm_certificate_validation" "this" {
  count = var.wait_for_validation ? 1 : 0

  certificate_arn         = aws_acm_certificate.this.arn
  validation_record_fqdns = [for record in aws_route53_record.validation : record.fqdn]

  timeouts {
    create = "45m"
  }
}

# ---------------------------------------------------------------------------
# Alias A record to the ALB (PETPLAT-31). Created only when alb_name is set, which happens after
# the AWS Load Balancer Controller has provisioned the ALB from the Ingress.
# ---------------------------------------------------------------------------

# The lookup is restricted by name AND by the tag the controller puts on every ALB it creates
# (elbv2.k8s.aws/cluster = cluster name), so a same-named ALB from another cluster or tool is
# rejected. The postcondition rejects anything that is not an internet-facing ALB. zone_id below is the
# ALB's canonical hosted zone ID (not the Route 53 zone ID).
data "aws_lb" "app" {
  count = local.create_alias ? 1 : 0

  name = var.alb_name

  tags = {
    "elbv2.k8s.aws/cluster" = var.cluster_name
  }

  lifecycle {
    postcondition {
      condition     = self.load_balancer_type == "application" && !self.internal
      error_message = "${var.alb_name} must be an internet-facing application load balancer."
    }
  }
}

resource "aws_route53_record" "alias" {
  count = local.create_alias ? 1 : 0

  zone_id = local.zone_id
  name    = var.certificate_domain_name
  type    = "A"

  alias {
    name                   = data.aws_lb.app[0].dns_name
    zone_id                = data.aws_lb.app[0].zone_id
    evaluate_target_health = true
  }
}
