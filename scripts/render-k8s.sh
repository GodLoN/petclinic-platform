#!/usr/bin/env bash
set -euo pipefail

#
# render-k8s.sh — Render the dev Kubernetes manifests with real ECR and RDS values (PETPLAT-45).
#
# Copies k8s/ to a temporary directory, substitutes the placeholders in the COPY (so ConfigMap content
# hashes reflect the real values), builds it with kustomize, validates the result and writes one file:
#   k8s/.rendered/<overlay>/manifests.yaml    the objects to review
#   k8s/.rendered/<overlay>/kustomization.yaml wraps that file, so "kubectl apply -k" deploys exactly it
#   k8s/.rendered/<overlay>/SHA256SUMS
# "kubectl apply -k k8s/.rendered/<overlay>" is the only deploy path. The source overlays carry an invalid
# label value and are rejected by the API server. Committed files are never edited. This script applies nothing.
#
# Reads: terraform outputs (remote state), ECR image metadata. With --with-genai also the OpenAI
# ExternalSecret status. It reads no secret values.
#
# Prod is render-only and keeps its placeholders: kubectl kustomize k8s/overlays/prod
#
# Usage:
#   ./scripts/render-k8s.sh --env dev                 # seven services
#   ./scripts/render-k8s.sh --env dev --with-genai    # all eight; needs a synced openai-api-key
#

ENVIRONMENT=""
WITH_GENAI=false
REGION="eu-central-1"
TAG="v1.0.0"

usage() { echo "Usage: render-k8s.sh --env dev [--with-genai]"; }
die() { echo "ERROR: $*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) [[ $# -ge 2 && -n "$2" ]] || { echo "ERROR: --env needs a value" >&2; exit 2; }; ENVIRONMENT="$2"; shift 2 ;;
    --with-genai) WITH_GENAI=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[[ "$ENVIRONMENT" != "prod" ]] || { echo "ERROR: prod is render-only: kubectl kustomize k8s/overlays/prod" >&2; exit 2; }
[[ "$ENVIRONMENT" == "dev" ]] || { echo "ERROR: --env must be dev" >&2; usage >&2; exit 2; }

for cmd in terraform kubectl aws jq sha256sum; do
  command -v "$cmd" >/dev/null || die "$cmd not found on PATH"
done

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TF_DIR="$ROOT/terraform/environments/$ENVIRONMENT"
OVERLAY="$ENVIRONMENT"
[[ "$WITH_GENAI" == true ]] && OVERLAY="$ENVIRONMENT-genai"
OUT_DIR="$ROOT/k8s/.rendered/$OVERLAY"
OUT="$OUT_DIR/manifests.yaml"

# Remove earlier output first, so a failed run never leaves a stale file to apply.
rm -f "$OUT" "$OUT_DIR/kustomization.yaml" "$OUT_DIR/SHA256SUMS" "$OUT.sha256"

if [[ "$WITH_GENAI" == true ]]; then
  context="$(kubectl config current-context)" || die "no kubectl context"
  [[ "$context" == *"petclinic-$ENVIRONMENT"* ]] || die "kubectl context '$context' is not petclinic-$ENVIRONMENT"
  ready="$(kubectl -n "petclinic-$ENVIRONMENT" get externalsecret openai-api-key \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" || ready=""
  [[ "$ready" == "True" ]] || die "ExternalSecret openai-api-key is not Ready. genai-service stays excluded (docs/secret-rotation.md)."
fi

RDS_ENDPOINT="$(terraform -chdir="$TF_DIR" output -raw rds_endpoint)" || die "terraform output rds_endpoint failed"
[[ "$RDS_ENDPOINT" =~ ^[a-z0-9.-]+\.rds\.amazonaws\.com$ ]] || die "unexpected RDS endpoint"

repo_urls="$(terraform -chdir="$TF_DIR" output -json ecr_repository_urls)" || die "terraform output ecr_repository_urls failed"
registries="$(jq -r '[.[] | split("/")[0]] | unique | .[]' <<<"$repo_urls")"
[[ "$registries" =~ ^[0-9]{12}\.dkr\.ecr\.${REGION}\.amazonaws\.com$ ]] || die "expected exactly one ECR registry in $REGION"

TMP="$(mktemp -d)"
trap 'rm -r -- "$TMP"' EXIT
cp -R "$ROOT/k8s/base" "$ROOT/k8s/components" "$ROOT/k8s/overlays" "$TMP/"
find "$TMP" -name '*.yaml' -exec sed -i \
  -e "s/ECR_REGISTRY\.invalid/$registries/g" \
  -e "s/RDS_ENDPOINT\.invalid/$RDS_ENDPOINT/g" \
  -e "s/NOT RENDERED\.invalid/true-via-render-script/g" {} +

kubectl kustomize "$TMP/overlays/$OVERLAY" >"$TMP/manifests.yaml" || die "kustomize build failed"

# --- validation of the rendered result ---------------------------------------------------------
if grep -nE '\.invalid|REPLACE_WITH|<[A-Za-z_-]+>' "$TMP/manifests.yaml" >&2; then
  die "unresolved placeholders remain"
fi

bad_images="$(grep -E '^[[:space:]]*(- )?image:' "$TMP/manifests.yaml" | grep -vE '@sha256:[0-9a-f]{64}"?$' || true)"
[[ -z "$bad_images" ]] || die "images without a digest:
$bad_images"

bad_ns="$(grep -E '^  namespace:' "$TMP/manifests.yaml" | grep -vE "namespace: petclinic-$ENVIRONMENT\$" || true)"
[[ -z "$bad_ns" ]] || die "unexpected namespace in output: $bad_ns"

# Every pinned digest must still be what the v1.0.0 tag points to (repositories allow tag changes).
count=0
while read -r repo digest; do
  actual="$(aws ecr describe-images --region "$REGION" --repository-name "$repo" --image-ids "imageTag=$TAG" \
    --query 'imageDetails[0].imageDigest' --output text)" || die "cannot describe $repo:$TAG"
  [[ "$actual" == "$digest" ]] || die "$repo: pinned $digest but $TAG is $actual"
  count=$((count + 1))
done < <(grep -oE "petclinic-$ENVIRONMENT/[a-z-]+@sha256:[0-9a-f]{64}" "$TMP/manifests.yaml" | sort -u | tr '@' ' ')

expected=7
[[ "$WITH_GENAI" == true ]] && expected=8
[[ "$count" -eq "$expected" ]] || die "expected $expected service images, found $count"

mkdir -p "$OUT_DIR"
cp "$TMP/manifests.yaml" "$OUT"
printf '%s\n' '# Generated by scripts/render-k8s.sh. Do not edit.' 'apiVersion: kustomize.config.k8s.io/v1beta1' \
  'kind: Kustomization' 'resources:' '  - manifests.yaml' >"$OUT_DIR/kustomization.yaml"
# The wrapper must not change anything.
kubectl kustomize "$OUT_DIR" | cmp -s - "$OUT" || { rm -f "$OUT" "$OUT_DIR/kustomization.yaml"; die "wrapper output differs from manifests.yaml"; }
(cd "$OUT_DIR" && sha256sum manifests.yaml kustomization.yaml >SHA256SUMS)

echo "Rendered:  ${OUT#"$ROOT/"}"
echo "Images:    $count, digests match $TAG in ECR"
echo "SHA-256:   $(sha256sum "$OUT" | cut -d' ' -f1)"
echo "Deploy:    kubectl apply -k ${OUT_DIR#"$ROOT/"}   (add -l to stage it)"
echo "Review it, then follow docs/kubernetes-deployment.md."
