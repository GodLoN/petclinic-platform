#!/usr/bin/env bash
set -euo pipefail

#
# install-eso.sh — Install External Secrets Operator (ESO) with Helm (PETPLAT-34).
#
# Pinned release (verified 2026-11-25): chart 2.15.0 = ESO v2.15.0, image
# ghcr.io/external-secrets/external-secrets:v2.15.0 (linux/arm64 and linux/amd64 in the manifest list).
# The chart serves external-secrets.io/v1 only (v1beta1 is not served). Manifests in
# k8s/base/external-secrets/ use v1. The chart installs its own CRDs (installCRDs: true) from the same
# version, so CRDs match the controller.
#
# Prerequisites (this script does not do them):
#   - terraform apply has created the ESO IRSA role (module.eso)
#   - kubeconfig points at the target cluster; helm, kubectl and terraform on PATH
#
# Dry run by default: prints what it would do and changes nothing. --execute installs.
# Only the external-secrets namespace is created here (by Helm). The application namespace is created
# by scripts/apply-secrets-config.sh.
#
# Usage:
#   ./scripts/install-eso.sh --env dev              # dry run
#   ./scripts/install-eso.sh --env dev --execute
#

ENVIRONMENT=""
EXECUTE=false
CHART_VERSION="2.15.0"

usage() {
  cat <<'USAGE'
Usage: install-eso.sh --env <dev|prod> [--execute] [--chart-version <v>]

  --env <env>            Environment whose Terraform outputs are read (required)
  --execute              Run helm. Without it, only print the commands (dry run)
  --chart-version <v>    Chart version (default: 2.15.0)
  -h, --help             Show this help
USAGE
}

need_value() { [[ $# -ge 2 && -n "$2" ]] || { echo "ERROR: $1 needs a value" >&2; usage >&2; exit 2; }; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) need_value "$@"; ENVIRONMENT="$2"; shift 2 ;;
    --execute) EXECUTE=true; shift ;;
    --chart-version) need_value "$@"; CHART_VERSION="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[[ "$ENVIRONMENT" == "dev" || "$ENVIRONMENT" == "prod" ]] || { echo "ERROR: --env must be dev or prod" >&2; usage >&2; exit 2; }
[[ "$CHART_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "ERROR: --chart-version must look like 2.15.0" >&2; exit 2; }

for cmd in terraform helm kubectl; do
  command -v "$cmd" >/dev/null || { echo "ERROR: $cmd not found on PATH" >&2; exit 1; }
done

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TF_DIR="$ROOT/terraform/environments/${ENVIRONMENT}"
VALUES="$ROOT/helm-values/external-secrets.yaml"

tf_out() {
  local value
  value="$(terraform -chdir="$TF_DIR" output -raw "$1")" || { echo "ERROR: terraform output $1 failed" >&2; exit 1; }
  [[ -n "$value" && "$value" != "null" ]] || { echo "ERROR: terraform output $1 is empty" >&2; exit 1; }
  printf '%s' "$value"
}

CLUSTER_NAME="$(tf_out eks_cluster_name)"
ROLE_ARN="$(tf_out eso_role_arn)"
[[ "$ROLE_ARN" =~ ^arn:aws:iam::[0-9]{12}:role/ ]] || { echo "ERROR: unexpected role ARN" >&2; exit 1; }

CONTEXT="$(kubectl config current-context)" || { echo "ERROR: no kubectl context" >&2; exit 1; }
if [[ "$CONTEXT" != *"$CLUSTER_NAME"* ]]; then
  echo "ERROR: kubectl context '$CONTEXT' does not mention cluster '$CLUSTER_NAME'." >&2
  exit 1
fi

echo "Cluster:        $CLUSTER_NAME"
echo "IRSA role:      $ROLE_ARN"
echo "Chart version:  $CHART_VERSION"
echo "Kube context:   $CONTEXT"

HELM_ARGS=(
  upgrade --install eso external-secrets/external-secrets
  --namespace external-secrets --create-namespace
  --version "$CHART_VERSION"
  --values "$VALUES"
  --set-string "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn=${ROLE_ARN}"
  --wait --timeout 5m
)

if [[ "$EXECUTE" != true ]]; then
  echo
  echo "DRY RUN. Commands that --execute would run:"
  echo "  helm repo add external-secrets https://charts.external-secrets.io --force-update"
  echo "  helm repo update external-secrets"
  echo "  helm ${HELM_ARGS[*]}"
  echo "  kubectl -n external-secrets rollout status deployment (3 deployments)"
  exit 0
fi

helm repo add external-secrets https://charts.external-secrets.io --force-update
helm repo update external-secrets

VERSIONS="$(helm search repo external-secrets/external-secrets --versions)"
printf '%s\n' "$VERSIONS" | sed -n '1,6p'
grep -qE "[[:space:]]${CHART_VERSION//./\\.}[[:space:]]" <<<"$VERSIONS" || {
  echo "ERROR: chart version $CHART_VERSION not found in the repo" >&2
  exit 1
}

helm "${HELM_ARGS[@]}"

for d in eso-external-secrets eso-external-secrets-webhook eso-external-secrets-cert-controller; do
  kubectl -n external-secrets rollout status "deployment/$d" --timeout=180s
done

# helm --wait only waits for the Deployments. Also wait for the CRDs to be Established and the webhook
# Deployment to be Available, so custom resources applied afterwards are accepted.
kubectl wait --for=condition=Established --timeout=120s \
  crd/externalsecrets.external-secrets.io crd/clustersecretstores.external-secrets.io crd/secretstores.external-secrets.io
kubectl -n external-secrets wait --for=condition=Available --timeout=180s deployment/eso-external-secrets-webhook

echo "Served API versions (expect v1 true):"
kubectl get crd externalsecrets.external-secrets.io clustersecretstores.external-secrets.io \
  -o custom-columns='NAME:.metadata.name,VERSIONS:.spec.versions[*].name,SERVED:.spec.versions[*].served'
