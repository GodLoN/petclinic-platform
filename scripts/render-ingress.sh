#!/usr/bin/env bash
set -euo pipefail

#
# render-ingress.sh — Print k8s/base/ingress/ingress.yaml with real values filled in. Applies nothing.
#
# Values (default: dev Terraform outputs; override with flags):
#   certificate ARN     dns_validated_certificate_arn, must be an ISSUED eu-central-1 ACM certificate
#   ALB security group  alb_sg_id, must exist in the same VPC as the cluster
# It exits non-zero, printing nothing, if a value is missing, malformed, not ISSUED, or if any
# REPLACE_ placeholder would remain. Review the output, then pipe it to `kubectl apply -f -` yourself.
#
# Usage:
#   ./scripts/render-ingress.sh [--cert-arn <arn>] [--sg-id <sg-id>]
#

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TF_DIR="$ROOT/terraform/environments/dev"
TEMPLATE="$ROOT/k8s/base/ingress/ingress.yaml"
REGION="eu-central-1"
CERT_ARN=""
SG_ID=""

usage() {
  cat <<'USAGE'
Usage: render-ingress.sh [--cert-arn <acm-arn>] [--sg-id <security-group-id>]

  --cert-arn  Validated ACM certificate ARN (default: terraform output dns_validated_certificate_arn)
  --sg-id     ALB security group ID (default: terraform output alb_sg_id)
  -h, --help  Show this help
USAGE
}

need_value() { [[ $# -ge 2 && -n "$2" ]] || { echo "ERROR: $1 needs a value" >&2; usage >&2; exit 2; }; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cert-arn) need_value "$@"; CERT_ARN="$2"; shift 2 ;;
    --sg-id) need_value "$@"; SG_ID="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

tf_out() { terraform -chdir="$TF_DIR" output -raw "$1" 2>/dev/null; }

if [[ -z "$CERT_ARN" ]]; then
  CERT_ARN="$(tf_out dns_validated_certificate_arn || true)"
fi
if [[ -z "$SG_ID" ]]; then
  SG_ID="$(tf_out alb_sg_id || true)"
fi

if [[ ! "$CERT_ARN" =~ ^arn:aws:acm:eu-central-1:[0-9]{12}:certificate/[0-9a-f-]+$ ]]; then
  echo "ERROR: no validated eu-central-1 ACM certificate ARN (got '${CERT_ARN:-empty}')." >&2
  echo "Delegate the domain, set dns_wait_for_certificate_validation=true, apply, then retry." >&2
  exit 1
fi
if [[ ! "$SG_ID" =~ ^sg-[0-9a-f]{8,17}$ ]]; then
  echo "ERROR: invalid ALB security group ID '${SG_ID:-empty}'." >&2
  exit 1
fi

STATUS="$(aws acm describe-certificate --region "$REGION" --certificate-arn "$CERT_ARN" \
  --query 'Certificate.Status' --output text)"
if [[ "$STATUS" != "ISSUED" ]]; then
  echo "ERROR: certificate status is $STATUS, not ISSUED." >&2
  exit 1
fi

aws ec2 describe-security-groups --region "$REGION" --group-ids "$SG_ID" \
  --query 'SecurityGroups[0].GroupId' --output text >/dev/null

RENDERED="$(sed -e "s|REPLACE_WITH_VALIDATED_CERTIFICATE_ARN|${CERT_ARN}|" \
                -e "s|REPLACE_WITH_ALB_SECURITY_GROUP_ID|${SG_ID}|" "$TEMPLATE")"

if grep -q "REPLACE_" <<<"$RENDERED"; then
  echo "ERROR: unreplaced placeholder left in the rendered ingress." >&2
  exit 1
fi

printf '%s\n' "$RENDERED"
