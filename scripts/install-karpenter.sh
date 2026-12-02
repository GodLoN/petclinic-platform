#!/usr/bin/env bash
set -euo pipefail
#
# install-karpenter.sh: install Karpenter v1.15.3 and the dev EC2NodeClass plus the scaling-test NodePool.
#   Requires the Terraform karpenter module to be applied first (reads its outputs).
#   Does NOT apply the default NodePool (apply it later, by hand, after the test: see docs/scaling-guide.md)
#   and never touches the optional Spot override.
#
VERSION="1.15.3"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TF="$ROOT/terraform/environments/dev"
# Capture first: "kubectl | grep -q" under pipefail fails on SIGPIPE when grep exits early.
MANAGED="$(kubectl get nodes -l eks.amazonaws.com/nodegroup=petclinic-dev-nodes --no-headers)"
[ -n "$MANAGED" ] || { echo "ERROR: current kubectl context is not the petclinic-dev cluster" >&2; exit 1; }

ROLE_ARN="$(terraform -chdir="$TF" output -raw karpenter_role_arn)"
QUEUE="$(terraform -chdir="$TF" output -raw karpenter_queue_name)"
PROFILE="$(terraform -chdir="$TF" output -raw karpenter_instance_profile_name)"
for v in ROLE_ARN QUEUE PROFILE; do [ -n "${!v}" ] || { echo "ERROR: empty Terraform output $v" >&2; exit 1; }; done
[ "$PROFILE" = "petclinic-dev-karpenter-node-profile" ] || { echo "ERROR: unexpected instance profile $PROFILE (edit ec2nodeclass.yaml)" >&2; exit 1; }

helm upgrade --install karpenter-crd oci://public.ecr.aws/karpenter/karpenter-crd \
  --version "$VERSION" --namespace kube-system

helm upgrade --install karpenter oci://public.ecr.aws/karpenter/karpenter \
  --version "$VERSION" --namespace kube-system \
  -f "$ROOT/k8s/base/karpenter/helm-values.yaml" \
  --set settings.clusterName=petclinic-dev \
  --set settings.interruptionQueue="$QUEUE" \
  --set "serviceAccount.annotations.eks\.amazonaws\.com/role-arn=$ROLE_ARN" \
  --wait --timeout 5m

kubectl -n kube-system get deploy karpenter
kubectl apply -f "$ROOT/k8s/base/karpenter/ec2nodeclass.yaml"
kubectl apply -f "$ROOT/k8s/base/karpenter/nodepool-test.yaml"
echo "Waiting for the EC2NodeClass to become Ready (subnets, security groups, AMI, instance profile resolved)..."
kubectl wait --for=condition=Ready ec2nodeclass/default --timeout=180s
kubectl get ec2nodeclass,nodepool
