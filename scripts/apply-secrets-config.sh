#!/usr/bin/env bash
set -euo pipefail

#
# apply-secrets-config.sh — Apply the secret-delivery manifests for ONE environment (PETPLAT-34/35/36).
#
# Creates only the selected environment's namespace, then the ClusterSecretStore and the RDS ExternalSecret
# (k8s/base/external-secrets/kustomization.yaml). The optional OpenAI ExternalSecret is applied only with
# --with-openai AND only if the AWS secret already has a current version (checked from metadata, the
# value is never read).
#
# Requires ESO installed first (scripts/install-eso.sh). Dry run by default.
# Only dev manifests exist. Prod needs its own namespace condition and secret names (pending).
#
# Usage:
#   ./scripts/apply-secrets-config.sh --env dev [--with-openai] [--execute]
#

ENVIRONMENT=""
EXECUTE=false
WITH_OPENAI=false
REGION="eu-central-1"

usage() {
  cat <<'USAGE'
Usage: apply-secrets-config.sh --env dev [--with-openai] [--execute]

  --env <env>     Environment (only dev manifests exist)
  --with-openai   Also apply the OpenAI ExternalSecret (needs a value in Secrets Manager)
  --execute       Apply. Without it, only print the commands (dry run)
  -h, --help      Show this help
USAGE
}

need_value() { [[ $# -ge 2 && -n "$2" ]] || { echo "ERROR: $1 needs a value" >&2; usage >&2; exit 2; }; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) need_value "$@"; ENVIRONMENT="$2"; shift 2 ;;
    --with-openai) WITH_OPENAI=true; shift ;;
    --execute) EXECUTE=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ "$ENVIRONMENT" == "prod" ]]; then
  echo "ERROR: prod manifests are not written yet (pending)." >&2
  exit 2
fi
[[ "$ENVIRONMENT" == "dev" ]] || { echo "ERROR: --env must be dev" >&2; usage >&2; exit 2; }

for cmd in kubectl aws; do
  command -v "$cmd" >/dev/null || { echo "ERROR: $cmd not found on PATH" >&2; exit 1; }
done

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NS_FILE="$ROOT/k8s/base/namespaces/petclinic-${ENVIRONMENT}.yaml"
BASE_DIR="$ROOT/k8s/base/external-secrets"
OPENAI_FILE="$BASE_DIR/openai-api-key.yaml"
OPENAI_SECRET="petclinic/${ENVIRONMENT}/openai-api-key"

[[ -f "$NS_FILE" ]] || { echo "ERROR: missing $NS_FILE" >&2; exit 1; }

CLUSTER_NAME="petclinic-${ENVIRONMENT}"
CONTEXT="$(kubectl config current-context)" || { echo "ERROR: no kubectl context" >&2; exit 1; }
if [[ "$CONTEXT" != *"$CLUSTER_NAME"* ]]; then
  echo "ERROR: kubectl context '$CONTEXT' does not mention cluster '$CLUSTER_NAME'." >&2
  exit 1
fi
echo "Kube context: $CONTEXT"

if [[ "$WITH_OPENAI" == true ]]; then
  # Metadata only: lists version stage labels, never the secret value.
  STAGES="$(aws secretsmanager describe-secret --region "$REGION" --secret-id "$OPENAI_SECRET" \
    --query 'VersionIdsToStages' --output json)" || { echo "ERROR: cannot describe $OPENAI_SECRET" >&2; exit 1; }
  if ! grep -q "AWSCURRENT" <<<"$STAGES"; then
    echo "ERROR: $OPENAI_SECRET has no value yet. Enter it manually first (docs/secret-rotation.md)." >&2
    exit 1
  fi
fi

if [[ "$EXECUTE" != true ]]; then
  echo "DRY RUN. Commands that --execute would run:"
  echo "  kubectl wait --for=condition=Established crd/clustersecretstores.external-secrets.io crd/externalsecrets.external-secrets.io"
  echo "  kubectl -n external-secrets wait --for=condition=Available deployment/eso-external-secrets-webhook"
  echo "  kubectl apply -f $NS_FILE"
  echo "  kubectl apply -k $BASE_DIR"
  [[ "$WITH_OPENAI" == true ]] && echo "  kubectl apply -f $OPENAI_FILE"
  exit 0
fi

# ESO must be installed and ready first: CRDs Established and the validating webhook serving.
kubectl wait --for=condition=Established --timeout=60s \
  crd/clustersecretstores.external-secrets.io crd/externalsecrets.external-secrets.io >/dev/null \
  || { echo "ERROR: ESO CRDs not established. Run scripts/install-eso.sh first." >&2; exit 1; }
kubectl -n external-secrets wait --for=condition=Available --timeout=60s deployment/eso-external-secrets-webhook >/dev/null \
  || { echo "ERROR: ESO webhook is not available." >&2; exit 1; }

kubectl apply -f "$NS_FILE"
kubectl apply -k "$BASE_DIR"
if [[ "$WITH_OPENAI" == true ]]; then
  kubectl apply -f "$OPENAI_FILE"
fi

kubectl get clustersecretstore aws-secrets-manager
kubectl -n "petclinic-${ENVIRONMENT}" get externalsecret
