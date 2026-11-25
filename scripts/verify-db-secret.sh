#!/usr/bin/env bash
set -euo pipefail
set +x # never trace: nothing secret may reach the output

#
# verify-db-secret.sh — Check that Kubernetes Secret petclinic-db-credentials matches AWS Secrets Manager.
#
# Prints ONLY: the ExternalSecret status, key names, and MATCH or FAIL per key (with a fixed reason word).
# It never prints a secret value, a base64 value or a hash. Values are compared as SHA-256 digests held in
# shell variables and are piped between commands, never passed as arguments. stderr of the commands that
# handle values is discarded.
#
# FAIL conditions: ExternalSecret not Ready, missing or extra keys, a key missing or empty in either side,
# kubectl or aws errors, and any mismatch. Exit code is 0 only if every check passes.
#
# Reads the AWS secret value in memory for the comparison (needs secretsmanager:GetSecretValue for the
# caller). Run it only when you intend that.
#
# Usage:
#   ./scripts/verify-db-secret.sh --env dev
#

ENVIRONMENT=""
REGION="eu-central-1"

usage() { printf 'Usage: verify-db-secret.sh --env <dev|prod>\n'; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) [[ $# -ge 2 && -n "$2" ]] || { echo "ERROR: --env needs a value" >&2; exit 2; }; ENVIRONMENT="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[[ "$ENVIRONMENT" == "dev" || "$ENVIRONMENT" == "prod" ]] || { echo "ERROR: --env must be dev or prod" >&2; usage >&2; exit 2; }

for cmd in kubectl aws jq base64 sha256sum; do
  command -v "$cmd" >/dev/null || { echo "ERROR: $cmd not found on PATH" >&2; exit 1; }
done

NS="petclinic-${ENVIRONMENT}"
NAME="petclinic-db-credentials"
AWS_SECRET="petclinic/${ENVIRONMENT}/rds-credentials"
EMPTY_HASH="e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
FAILED=0

CONTEXT="$(kubectl config current-context)" || { echo "ERROR: no kubectl context" >&2; exit 1; }
if [[ "$CONTEXT" != *"petclinic-${ENVIRONMENT}"* ]]; then
  echo "ERROR: kubectl context '$CONTEXT' does not mention cluster 'petclinic-${ENVIRONMENT}'." >&2
  exit 1
fi

ready="$(kubectl -n "$NS" get externalsecret "$NAME" \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" || ready=""
if [[ "$ready" == "True" ]]; then
  echo "ExternalSecret $NAME Ready: True"
else
  echo "ExternalSecret $NAME Ready: FAIL (${ready:-not found or not reported})"
  FAILED=1
fi

keys="$(kubectl -n "$NS" get secret "$NAME" -o json 2>/dev/null | jq -r '.data // {} | keys[]' 2>/dev/null | sort | paste -sd, -)" || keys=""
echo "Secret $NAME keys: ${keys:-none}"
if [[ "$keys" != "password,username" ]]; then
  echo "Key set (expect exactly password,username): FAIL"
  FAILED=1
fi

# Each function prints a digest and returns non-zero if any stage failed (pipefail). An absent or empty
# value yields the digest of empty input, which is rejected below.
k8s_hash() {
  kubectl -n "$NS" get secret "$NAME" -o json | jq -j --arg k "$1" '.data[$k] // empty' | base64 -d | sha256sum | cut -d' ' -f1
}
aws_hash() {
  aws secretsmanager get-secret-value --region "$REGION" --secret-id "$AWS_SECRET" --query SecretString --output text \
    | jq -j --arg k "$1" '.[$k] // empty' | sha256sum | cut -d' ' -f1
}

for key in username password; do
  reason=""
  a="" b=""
  a="$(k8s_hash "$key" 2>/dev/null)" || reason="kubectl-read-error"
  b="$(aws_hash "$key" 2>/dev/null)" || reason="${reason:+$reason,}aws-read-error"
  if [[ -z "$reason" ]]; then
    if [[ -z "$a" || "$a" == "$EMPTY_HASH" ]]; then
      reason="kubernetes-value-missing-or-empty"
    elif [[ -z "$b" || "$b" == "$EMPTY_HASH" ]]; then
      reason="aws-value-missing-or-empty"
    elif [[ "$a" != "$b" ]]; then
      reason="mismatch"
    fi
  fi
  if [[ -z "$reason" ]]; then
    echo "$key: MATCH"
  else
    echo "$key: FAIL ($reason)"
    FAILED=1
  fi
done

exit "$FAILED"
