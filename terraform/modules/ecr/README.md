# ECR module

Creates one private ECR repository per microservice, named `petclinic-{environment}/{service}`, with scan-on-push, AES256 encryption, a tag mutability setting per environment, and lifecycle rules.

Spec: `docs/technical-spec.md#ecr-container-registry`. Tickets: PETPLAT-18, 19, 20.

## Inputs

| Input | Dev | Prod | Notes |
|-------|-----|------|-------|
| `environment` | `dev` | `prod` | Repository prefix `petclinic-{environment}/` |
| `image_tag_mutability` | `MUTABLE` | `IMMUTABLE` | See "Mutability" below |
| `service_names` | 8 services | 8 services | Set in each environment's `main.tf` |
| `keep_tagged_count` | 10 (default) | 10 (default) | Tagged images to retain |
| `untagged_expiry_days` | 7 (default) | 7 (default) | Days before untagged images expire |

## Outputs

- `repository_urls`: map of service name to repository URL (`{account}.dkr.ecr.eu-central-1.amazonaws.com/petclinic-{env}/{service}`)
- `repository_arns`: map of service name to repository ARN

The environment roots re-export these as `ecr_repository_urls` and `ecr_repository_arns`.

```bash
terraform output -json ecr_repository_urls
```

## Lifecycle behavior

Each repository gets an `aws_ecr_lifecycle_policy` with two rules. An image matches at most one rule.

| Priority | Selection | Action |
|----------|-----------|--------|
| 1 | `tagStatus = tagged`, `tagPatternList = ["*"]`, more than 10 images | Expire the oldest tagged images beyond the 10 most recent |
| 2 | `tagStatus = untagged`, `sinceImagePushed` more than 7 days | Expire |

Why two rules and not one `tagStatus = any` rule: with `any`, untagged images count toward the 10-image limit, so they could push out tagged images that should be kept. The spec's example policy uses `any`, which does not match the requirement "keep the latest 10 tagged images". This module implements the requirement.

Expiry runs asynchronously, typically within about a day of the threshold. Images already deployed by a running pod are not affected by the lifecycle policy, but a rollout that needs an expired tag will fail to pull. Keep the tags that ArgoCD and `helm-values/` reference inside the most recent 10.

## Mutability: dev and prod differ

- **Dev (`MUTABLE`)**: the same tag can be pushed again. Useful while iterating on the first images, but a running deployment can silently pick up a changed image.
- **Prod (`IMMUTABLE`)**: a tag can be pushed once. Re-pushing fails with `ImageTagAlreadyExistsException`. Deployed tags cannot be overwritten, so use a new tag for each build (commit SHA or semver).

**Mismatch with the Udemy assignment:** the assignment assumes immutable repositories. This module keeps the documented defaults (dev `MUTABLE`, prod `IMMUTABLE`). If the assignment needs immutable dev repositories, change `image_tag_mutability` in `terraform/environments/dev/main.tf` to `IMMUTABLE`. Do this before the first push, because switching an existing repository to `IMMUTABLE` does not validate tags that already exist and would block later re-pushes of those tags.

## Scanning and encryption

- `image_scanning_configuration.scan_on_push = true` on every repository.
- `encryption_configuration.encryption_type = "AES256"` (AWS-managed key).
- `force_delete = false`: a repository that still holds images cannot be destroyed by Terraform.

## Usage

```bash
cd terraform/environments/dev
terraform init -backend=false     # validation only; do not use this for plan/apply
terraform validate
terraform plan -out plan.out      # apply only a saved plan, after review
```

Log Docker in and push images with the scripts in `scripts/`:

```bash
./scripts/ecr-login.sh                                            # eu-central-1 by default
./scripts/build-push-images.sh --env dev --tag v1.0.0 --dry-run   # print the plan, build nothing
./scripts/build-push-images.sh --env dev --tag v1.0.0             # build linux/arm64 and push
```

See the header of `scripts/build-push-images.sh` for prerequisites (JDK 17+, buildx, arm64 support) and options.

The helper uses the buildx builder `petclinic-arm64` (docker-container driver) by default. Override it with `--builder` or `BUILDER`. The builder needs QEMU binfmt for arm64 on x86_64 hosts. See the helper header.

## Initial image push status (PETPLAT-85)

- Tag `v1.0.0` is present in all eight `petclinic-dev/*` repositories, checked with `aws ecr describe-images` (read-only).
- Images are built for `linux/arm64`. API Gateway's ARM64 architecture was verified.
- API Gateway's scan reported 4 HIGH, 12 MEDIUM and 6 LOW findings. This was reported by the operator. It was not re-checked against the ECR scan API.
- Only API Gateway was scanned and runtime-checked. The other seven images were pushed but not individually scanned or runtime-tested.
- The repositories also contain `assignment-scan-*` tags from the assignment scan test. These are not part of the petclinic image set.
