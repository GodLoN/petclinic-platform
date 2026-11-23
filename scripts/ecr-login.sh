#!/usr/bin/env bash
set -euo pipefail

#
# ecr-login.sh — Log Docker into the petclinic ECR private registry
#
# Discovers the AWS account via STS, then pipes the ECR password directly into
# `docker login` (the password never appears on the command line or in the shell history).
#
# Usage:
#   ./scripts/ecr-login.sh                  # eu-central-1 (default)
#   ./scripts/ecr-login.sh --region us-east-1
#   ./scripts/ecr-login.sh --help
#
# Requirements: aws CLI v2 (credentials configured), docker. Works on macOS and Linux.
#

REGION="eu-central-1"

usage() {
  cat <<'EOF'
Usage: ecr-login.sh [--region <aws-region>]

  --region <region>   AWS region of the ECR registry (default: eu-central-1)
  -h, --help          Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --region)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "ERROR: --region requires a value" >&2
        exit 1
      fi
      REGION="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

for tool in aws docker; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "ERROR: '$tool' not found in PATH" >&2
    exit 1
  fi
done

ACCOUNT_ID="$(aws sts get-caller-identity --region "$REGION" --query Account --output text)"
if [[ ! "$ACCOUNT_ID" =~ ^[0-9]{12}$ ]]; then
  echo "ERROR: could not determine AWS account ID from STS (got '$ACCOUNT_ID')" >&2
  exit 1
fi

REGISTRY="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"

# Password goes straight from the AWS CLI into docker login over a pipe.
aws ecr get-login-password --region "$REGION" \
  | docker login --username AWS --password-stdin "$REGISTRY"

echo "Logged in to ${REGISTRY}"
