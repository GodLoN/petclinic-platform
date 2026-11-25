#!/usr/bin/env bash
set -euo pipefail

#
# install-lb-controller.sh — Install the AWS Load Balancer Controller with Helm (PETPLAT-29).
#
# Versions (AWS EKS user guide, "Install AWS Load Balancer Controller with Helm"):
#   controller v2.14.1  <->  Helm chart 1.14.1  (chart appVersion v2.14.1, image tag v2.14.1)
#   Chart 1.14.0 ships controller v2.14.0, NOT v2.14.1. The IAM policy vendored in
#   terraform/modules/lb-controller/ is byte-identical for v2.14.0 and v2.14.1.
#
# Prerequisites (this script does not do them):
#   - terraform apply has created the IRSA role (module.lb_controller) in the environment
#   - kubeconfig points at the target cluster (terraform output eks_kubeconfig_command)
#   - AWS credentials for the same account; helm, kubectl, aws and terraform on PATH
#
# Default is a dry run: it prints the helm command and changes nothing. Add --execute to install.
#
# Usage:
#   ./scripts/install-lb-controller.sh --env dev              # dry run
#   ./scripts/install-lb-controller.sh --env dev --execute    # helm upgrade --install
#

ENVIRONMENT=""
EXECUTE=false
CHART_VERSION="1.14.1"
REGION="eu-central-1"

usage() {
  cat <<'USAGE'
Usage: install-lb-controller.sh --env <dev|prod> [--execute] [--chart-version <v>]

  --env <env>            Environment whose Terraform outputs are read (required)
  --execute              Run helm. Without it, only print the command (dry run)
  --chart-version <v>    Helm chart version (default: 1.14.1, controller v2.14.1)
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
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ "$ENVIRONMENT" != "dev" && "$ENVIRONMENT" != "prod" ]]; then
  echo "ERROR: --env must be dev or prod" >&2
  usage >&2
  exit 2
fi

if [[ ! "$CHART_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "ERROR: --chart-version must look like 1.14.1" >&2
  exit 2
fi

for cmd in terraform helm kubectl; do
  command -v "$cmd" >/dev/null || { echo "ERROR: $cmd not found on PATH" >&2; exit 1; }
done

TF_DIR="$(cd "$(dirname "$0")/.." && pwd)/terraform/environments/${ENVIRONMENT}"
tf_out() {
  local value
  value="$(terraform -chdir="$TF_DIR" output -raw "$1")" || { echo "ERROR: terraform output $1 failed" >&2; exit 1; }
  [[ -n "$value" && "$value" != "null" ]] || { echo "ERROR: terraform output $1 is empty" >&2; exit 1; }
  printf '%s' "$value"
}

CLUSTER_NAME="$(tf_out eks_cluster_name)"
VPC_ID="$(tf_out vpc_id)"
ROLE_ARN="$(tf_out lb_controller_role_arn)"

[[ "$VPC_ID" =~ ^vpc-[0-9a-f]+$ ]] || { echo "ERROR: unexpected VPC ID '$VPC_ID'" >&2; exit 1; }
[[ "$ROLE_ARN" =~ ^arn:aws:iam::[0-9]{12}:role/ ]] || { echo "ERROR: unexpected role ARN" >&2; exit 1; }

CONTEXT="$(kubectl config current-context)" || { echo "ERROR: no kubectl context" >&2; exit 1; }
if [[ "$CONTEXT" != *"$CLUSTER_NAME"* ]]; then
  echo "ERROR: kubectl context '$CONTEXT' does not mention cluster '$CLUSTER_NAME'." >&2
  echo "Run: terraform -chdir=$TF_DIR output -raw eks_kubeconfig_command" >&2
  exit 1
fi

echo "Cluster:        $CLUSTER_NAME"
echo "VPC:            $VPC_ID"
echo "IRSA role:      $ROLE_ARN"
echo "Chart version:  $CHART_VERSION"
echo "Kube context:   $CONTEXT"

# region and vpcId are passed explicitly: pods on EKS nodes often cannot read EC2 instance metadata
# (IMDS hop limit), and the controller cannot auto-detect the VPC then.
HELM_ARGS=(
  upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller
  --namespace kube-system
  --version "$CHART_VERSION"
  --set clusterName="$CLUSTER_NAME"
  --set region="$REGION"
  --set vpcId="$VPC_ID"
  --set serviceAccount.create=true
  --set serviceAccount.name=aws-load-balancer-controller
  --set-string "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn=${ROLE_ARN}"
  --set replicaCount=1
  --skip-crds
  --wait --timeout 5m
)

if [[ "$EXECUTE" != true ]]; then
  echo
  echo "DRY RUN. Commands that --execute would run:"
  echo "  helm repo add eks https://aws.github.io/eks-charts"
  echo "  helm repo update eks"
  echo "  helm show crds eks/aws-load-balancer-controller --version $CHART_VERSION | kubectl apply --server-side -f -"
  echo "  helm ${HELM_ARGS[*]}"
  exit 0
fi

helm repo add eks https://aws.github.io/eks-charts --force-update
helm repo update eks

# Capture before printing: piping straight into `head` can fail under pipefail (SIGPIPE).
VERSIONS="$(helm search repo eks/aws-load-balancer-controller --versions)"
printf '%s\n' "$VERSIONS" | sed -n '1,6p'
grep -qE "[[:space:]]${CHART_VERSION//./\\.}[[:space:]]" <<<"$VERSIONS" || {
  echo "ERROR: chart version $CHART_VERSION not found in the eks repo" >&2
  exit 1
}

# Controller CRDs are applied from the SAME chart version, so they always match the controller image.
# `helm upgrade` never updates CRDs, so this is done explicitly, then helm runs with --skip-crds.
helm show crds eks/aws-load-balancer-controller --version "$CHART_VERSION" | kubectl apply --server-side -f -

helm "${HELM_ARGS[@]}"

kubectl -n kube-system rollout status deployment/aws-load-balancer-controller --timeout=180s
kubectl get ingressclass alb
