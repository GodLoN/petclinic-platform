# ecr module: one private ECR repository per microservice, named petclinic-{environment}/{service}.
# Scan-on-push and AES256 encryption are always on. Tag mutability is variable-driven
# (MUTABLE for dev, IMMUTABLE for prod). See terraform/modules/ecr/README.md.
# Spec: docs/technical-spec.md#ecr-container-registry (PETPLAT-18, 19, 20).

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

resource "aws_ecr_repository" "this" {
  for_each = toset(var.service_names)

  name                 = "petclinic-${var.environment}/${each.key}"
  image_tag_mutability = var.image_tag_mutability
  force_delete         = false

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }

  tags = local.common_tags
}

# Lifecycle rules. Each image matches at most one rule, so priorities only need to be unique.
#   Rule 1 (tagged):   tagStatus "tagged" with tagPatternList ["*"] matches every tagged image.
#                      When more than N exist, the oldest beyond N expire. Untagged images are not counted.
#   Rule 2 (untagged): expire untagged images once they are older than N days since push.
# Note: tagStatus "any" would count untagged images toward the limit and could expire them
# early, which does not match "keep the latest N tagged images".
resource "aws_ecr_lifecycle_policy" "this" {
  for_each = aws_ecr_repository.this

  repository = each.value.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Keep the latest ${var.keep_tagged_count} tagged images"
        selection = {
          tagStatus      = "tagged"
          tagPatternList = ["*"]
          countType      = "imageCountMoreThan"
          countNumber    = var.keep_tagged_count
        }
        action = {
          type = "expire"
        }
      },
      {
        rulePriority = 2
        description  = "Expire untagged images older than ${var.untagged_expiry_days} days"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = var.untagged_expiry_days
        }
        action = {
          type = "expire"
        }
      },
    ]
  })
}
