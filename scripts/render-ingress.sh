#!/usr/bin/env bash
set -euo pipefail

#
# render-ingress.sh — Print k8s/base/ingress/ingress.yaml with real values filled in. Applies nothing.
#
# Values (default: dev Terraform outputs; override with flags):
#   certificate ARN     dns_validated_certificate_arn, must be an ISSUED eu-central-1 ACM certificate
#   ALB security group  alb_sg_id, must exist in the same VPC as the cluster
#   write-allow CIDR    one IPv4 /32 allowed to send POST/PUT/PATCH/DELETE on /api* (HIGH-001). Never committed:
#                       --write-cidr, else $INGRESS_WRITE_ALLOW_CIDR, else the first line of the git-ignored file
#                       k8s/base/ingress/write-allow-cidr.local
# It exits non-zero, printing nothing, if a value is missing, malformed, not ISSUED, or if any
# REPLACE_ placeholder would remain. Review the output, then pipe it to `kubectl apply -f -` yourself.
#
# Usage:
#   ./scripts/render-ingress.sh [--cert-arn <arn>] [--sg-id <sg-id>] [--write-cidr <a.b.c.d/32>]
#

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TF_DIR="$ROOT/terraform/environments/dev"
TEMPLATE="$ROOT/k8s/base/ingress/ingress.yaml"
REGION="eu-central-1"
CERT_ARN=""
SG_ID=""
WRITE_CIDR=""
WRITE_CIDR_FILE="$ROOT/k8s/base/ingress/write-allow-cidr.local"

usage() {
  cat <<'USAGE'
Usage: render-ingress.sh [--cert-arn <acm-arn>] [--sg-id <security-group-id>] [--write-cidr <ipv4/32>]

  --cert-arn  Validated ACM certificate ARN (default: terraform output dns_validated_certificate_arn)
  --sg-id     ALB security group ID (default: terraform output alb_sg_id)
  --write-cidr  Single IPv4 /32 allowed to write (default: $INGRESS_WRITE_ALLOW_CIDR, then the ignored file
              k8s/base/ingress/write-allow-cidr.local)
  -h, --help  Show this help
USAGE
}

need_value() { [[ $# -ge 2 && -n "$2" ]] || { echo "ERROR: $1 needs a value" >&2; usage >&2; exit 2; }; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cert-arn) need_value "$@"; CERT_ARN="$2"; shift 2 ;;
    --sg-id) need_value "$@"; SG_ID="$2"; shift 2 ;;
    --write-cidr) need_value "$@"; WRITE_CIDR="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -z "$WRITE_CIDR" ]]; then WRITE_CIDR="${INGRESS_WRITE_ALLOW_CIDR:-}"; fi
if [[ -z "$WRITE_CIDR" && -f "$WRITE_CIDR_FILE" ]]; then
  WRITE_CIDR="$(grep -v '^[[:space:]]*#' "$WRITE_CIDR_FILE" | head -n1 | tr -d '[:space:]')"
fi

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

# Exactly one IPv4 /32 with valid octets, and never an unspecified or broadcast address.
if [[ ! "$WRITE_CIDR" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/32$ ]] \
   || (( BASH_REMATCH[1] > 255 || BASH_REMATCH[2] > 255 || BASH_REMATCH[3] > 255 || BASH_REMATCH[4] > 255 )) \
   || [[ "$WRITE_CIDR" == "0.0.0.0/32" || "$WRITE_CIDR" == "255.255.255.255/32" ]]; then
  echo "ERROR: write-allow CIDR must be a single IPv4 /32 (give --write-cidr, INGRESS_WRITE_ALLOW_CIDR or the ignored file k8s/base/ingress/write-allow-cidr.local)." >&2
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
                -e "s|REPLACE_WITH_ALB_SECURITY_GROUP_ID|${SG_ID}|" \
                -e "s|REPLACE_WITH_WRITE_ALLOW_CIDR|${WRITE_CIDR}|" "$TEMPLATE")"

if grep -q "REPLACE_" <<<"$RENDERED"; then
  echo "ERROR: unreplaced placeholder left in the rendered ingress." >&2
  exit 1
fi

printf '%s\n' "$RENDERED"
