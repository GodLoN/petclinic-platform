#!/usr/bin/env bash
set -euo pipefail

#
# bootstrap-state.sh — Provision the Terraform remote state backend
#
# Creates (or reconciles) the S3 bucket and DynamoDB lock table used by all
# Terraform environments. Run once per AWS account, before `terraform init`.
#
#   S3 bucket:       petclinic-terraform-state-{account-id}
#   DynamoDB table:  petclinic-terraform-locks (partition key LockID, String)
#
# The script is idempotent: existing resources are reused and their settings
# are re-applied, so it is safe to run repeatedly.
#
# Usage:
#   ./scripts/bootstrap-state.sh                  # region defaults to eu-central-1
#   ./scripts/bootstrap-state.sh --region eu-central-1
#

REGION="eu-central-1"
TABLE_NAME="petclinic-terraform-locks"

usage() {
  echo "Usage: $0 [--region <aws-region>]"
  echo ""
  echo "  --region   AWS region for the state bucket and lock table (default: eu-central-1)"
  echo "  -h, --help Show this help"
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --region)
      [[ $# -ge 2 && -n "$2" ]] || die "--region requires a value"
      REGION="$2"
      shift 2
      ;;
    --region=*)
      REGION="${1#--region=}"
      [[ -n "$REGION" ]] || die "--region requires a value"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      die "unknown argument: $1"
      ;;
  esac
done

command -v aws >/dev/null 2>&1 || die "aws CLI not found in PATH"

ACCOUNT_ID="$(aws sts get-caller-identity --region "$REGION" --query Account --output text)" \
  || die "could not determine AWS account; check credentials (aws sts get-caller-identity)"
[[ "$ACCOUNT_ID" =~ ^[0-9]{12}$ ]] || die "unexpected account id: '$ACCOUNT_ID'"

BUCKET_NAME="petclinic-terraform-state-${ACCOUNT_ID}"

echo "Account:  ${ACCOUNT_ID}"
echo "Region:   ${REGION}"
echo "Bucket:   ${BUCKET_NAME}"
echo "Table:    ${TABLE_NAME}"
echo ""

# ---------------------------------------------------------------------------
# S3 state bucket
# ---------------------------------------------------------------------------
if aws s3api head-bucket --bucket "$BUCKET_NAME" --region "$REGION" >/dev/null 2>&1; then
  echo "[s3] Bucket already exists, reconciling settings"
else
  echo "[s3] Creating bucket"
  if [[ "$REGION" == "us-east-1" ]]; then
    # us-east-1 must not send a LocationConstraint
    aws s3api create-bucket --bucket "$BUCKET_NAME" --region "$REGION" >/dev/null
  else
    aws s3api create-bucket --bucket "$BUCKET_NAME" --region "$REGION" \
      --create-bucket-configuration "LocationConstraint=${REGION}" >/dev/null
  fi
  aws s3api wait bucket-exists --bucket "$BUCKET_NAME" --region "$REGION"
fi

echo "[s3] Enabling versioning"
aws s3api put-bucket-versioning --bucket "$BUCKET_NAME" --region "$REGION" \
  --versioning-configuration Status=Enabled

echo "[s3] Enforcing AES256 (SSE-S3) default encryption"
aws s3api put-bucket-encryption --bucket "$BUCKET_NAME" --region "$REGION" \
  --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'

echo "[s3] Blocking all public access"
aws s3api put-public-access-block --bucket "$BUCKET_NAME" --region "$REGION" \
  --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

echo "[s3] Applying tags"
aws s3api put-bucket-tagging --bucket "$BUCKET_NAME" --region "$REGION" \
  --tagging 'TagSet=[{Key=Project,Value=petclinic},{Key=ManagedBy,Value=terraform},{Key=Component,Value=terraform-state}]'

# ---------------------------------------------------------------------------
# DynamoDB lock table
# ---------------------------------------------------------------------------
if aws dynamodb describe-table --table-name "$TABLE_NAME" --region "$REGION" >/dev/null 2>&1; then
  echo "[dynamodb] Table already exists, skipping creation"
else
  echo "[dynamodb] Creating table"
  aws dynamodb create-table --table-name "$TABLE_NAME" --region "$REGION" \
    --attribute-definitions AttributeName=LockID,AttributeType=S \
    --key-schema AttributeName=LockID,KeyType=HASH \
    --billing-mode PAY_PER_REQUEST \
    --sse-specification Enabled=true \
    --tags Key=Project,Value=petclinic Key=ManagedBy,Value=terraform Key=Component,Value=terraform-state \
    >/dev/null
  aws dynamodb wait table-exists --table-name "$TABLE_NAME" --region "$REGION"
fi

echo ""
echo "Bootstrap complete. Initialize an environment with:"
echo "  terraform -chdir=terraform/environments/<env> init -backend-config=\"bucket=${BUCKET_NAME}\""
