#!/usr/bin/env bash
set -euo pipefail
#
# install-metrics-server.sh: install the pinned Metrics Server (PETPLAT-72) from k8s/base/metrics-server/.
# Verifies the Metrics API; it does NOT enable any HPA. Run only against the dev cluster.
#
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Capture first: "kubectl | grep -q" under pipefail fails on SIGPIPE when grep exits early.
MANAGED="$(kubectl get nodes -l eks.amazonaws.com/nodegroup=petclinic-dev-nodes --no-headers)"
[ -n "$MANAGED" ] || { echo "ERROR: current kubectl context is not the petclinic-dev cluster" >&2; exit 1; }

kubectl apply -k "$ROOT/k8s/base/metrics-server"
kubectl -n kube-system rollout status deployment/metrics-server --timeout=180s

echo "Waiting for the metrics.k8s.io APIService to become Available..."
kubectl wait --for=condition=Available apiservice/v1beta1.metrics.k8s.io --timeout=180s
for i in $(seq 1 12); do
  kubectl top nodes >/dev/null 2>&1 && break
  sleep 10
done
kubectl get --raw /apis/metrics.k8s.io/v1beta1/nodes | head -c 300; echo
kubectl top nodes
kubectl top pods -A --sort-by=memory | head -8
