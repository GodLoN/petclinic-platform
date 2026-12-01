#!/usr/bin/env bash
set -euo pipefail

#
# update-image-tags.sh — Point dev at newly built images (PETPLAT-50, PETPLAT-87)
#
# For each named service, in helm-values/dev.yaml:
#   - sets perService.{service}.image.tag
#   - removes perService.{service}.image.digest, because the chart prefers a digest over a tag
# Other services, the service files and prod.yaml are not touched. The tag goes in dev.yaml, not
# helm-values/{service}.yaml: the chart rejects an image tag there, so that one environment cannot
# inherit another's image.
#
# Input, from environment variables. Both are untrusted and validated before use:
#   IMAGE_SHA       seven lowercase hex characters
#   IMAGE_SERVICES  JSON array of service names, e.g. ["vets-service","visits-service"]
#
# Nothing is committed, pushed or deployed. Requires jq and yq (mikefarah, v4).
#

ALLOWED='["config-server","discovery-server","api-gateway","customers-service","visits-service","vets-service","genai-service","admin-server"]'

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VALUES="$ROOT/helm-values/dev.yaml"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

for tool in jq yq; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool not found on PATH"
done

[[ "${IMAGE_SHA:-}" =~ ^[0-9a-f]{7}$ ]] || die "IMAGE_SHA must be seven lowercase hex characters"

jq -e -s --argjson allowed "$ALLOWED" '
  length == 1 and (.[0]
    | type == "array" and length > 0
      and all(.[]; type == "string" and IN($allowed[]))
      and (unique | length) == length)
' <<<"${IMAGE_SERVICES:-}" >/dev/null 2>&1 \
  || die "IMAGE_SERVICES must be a non-empty JSON array of distinct names from: $(jq -r 'join(" ")' <<<"$ALLOWED")"

mapfile -t services < <(jq -r '.[]' <<<"$IMAGE_SERVICES")

for service in "${services[@]}"; do
  # Values reach yq through strenv, never as part of the expression. The tag is quoted so that an
  # all-digit or "1e23456"-style SHA stays a string.
  SERVICE="$service" TAG="$IMAGE_SHA" yq -i '
    .perService[strenv(SERVICE)].image.tag = strenv(TAG) |
    .perService[strenv(SERVICE)].image.tag style="double" |
    del(.perService[strenv(SERVICE)].image.digest)
  ' "$VALUES"
done

# Confirm what the chart will read: the new tag, and no digest to override it.
for service in "${services[@]}"; do
  selected="$(SERVICE="$service" yq '.perService[strenv(SERVICE)].image | (.tag // "") + " " + (.digest // "")' "$VALUES")"
  [[ "$selected" == "$IMAGE_SHA " ]] || die "$service does not select tag $IMAGE_SHA in dev.yaml"
  echo "$service -> petclinic-dev/$service:$IMAGE_SHA"
done

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "services=${services[*]}" >>"$GITHUB_OUTPUT"
fi
