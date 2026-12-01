#!/usr/bin/env bash
set -euo pipefail

#
# render-argocd-apps.sh — Add run-time Helm parameters to the committed Argo CD Applications.
#
# The Applications in k8s/argocd/applications/ hold no image registry or database host, so that no AWS
# account ID or database address is in Git. This script copies them to
# k8s/.rendered/argocd/{env}/ (gitignored) with those values as spec.source.helm.parameters.
# It applies nothing and reads no secret values. Guide: docs/argocd-guide.md
#
# Values come from Terraform outputs (ecr_repository_urls, rds_endpoint) unless given as flags.
#
# Usage:
#   ./scripts/render-argocd-apps.sh --env dev [--manual-sync] [--hold SERVICE ...] [--with-genai]
#                                   [--registry HOST] [--db-host HOST]
#
#   --manual-sync   leave out "syncPolicy.automated" (first activation of dev)
#   --hold SERVICE  keep the image digest SERVICE runs now (repeatable; "all" for every service).
#                   Reads the live Deployment. A digest wins over the tag in the values file.
#   --with-genai    include genai-service; needs a Ready ExternalSecret openai-api-key
#

ENVIRONMENT=""
MANUAL=false
WITH_GENAI=false
REGISTRY=""
DB_HOST=""
HOLD=()
REGION="eu-central-1"
SERVICES=(config-server discovery-server api-gateway customers-service visits-service vets-service genai-service admin-server)
DB_SERVICES=" customers-service visits-service vets-service "

die() { echo "ERROR: $*" >&2; exit 1; }
usage() { sed -n '/^# Usage:/,/^$/p' "$0" | sed 's/^# \{0,1\}//'; }
need_value() { [[ $# -ge 2 && -n "$2" ]] || die "$1 needs a value"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) need_value "$@"; ENVIRONMENT="$2"; shift 2 ;;
    --manual-sync) MANUAL=true; shift ;;
    --hold) need_value "$@"; HOLD+=("$2"); shift 2 ;;
    --with-genai) WITH_GENAI=true; shift ;;
    --registry) need_value "$@"; REGISTRY="$2"; shift 2 ;;
    --db-host) need_value "$@"; DB_HOST="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
done

[[ "$ENVIRONMENT" == "dev" || "$ENVIRONMENT" == "prod" ]] || die "--env must be dev or prod"
command -v python3 >/dev/null || die "python3 not found"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/k8s/argocd/applications/$ENVIRONMENT"
OUT="$ROOT/k8s/.rendered/argocd/$ENVIRONMENT"
TF_DIR="$ROOT/terraform/environments/$ENVIRONMENT"

for held in ${HOLD[@]+"${HOLD[@]}"}; do
  [[ "$held" == "all" || " ${SERVICES[*]} " == *" $held "* ]] || die "--hold: unknown service $held"
  [[ "$ENVIRONMENT" == "dev" ]] || die "--hold is for dev only"
done

if [[ "$WITH_GENAI" == true ]]; then
  ready="$(kubectl -n "petclinic-$ENVIRONMENT" get externalsecret openai-api-key \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" || ready=""
  [[ "$ready" == "True" ]] || die "ExternalSecret openai-api-key is not Ready. genai-service stays excluded."
fi

if [[ -z "$REGISTRY" ]]; then
  repo_urls="$(terraform -chdir="$TF_DIR" output -json ecr_repository_urls)" ||
    die "terraform output ecr_repository_urls failed (or pass --registry)"
  REGISTRY="$(python3 -I -c 'import json,sys; print("\n".join(sorted({u.split("/")[0] for u in json.load(sys.stdin).values()})))' <<<"$repo_urls")"
fi
[[ "$REGISTRY" =~ ^[0-9]{12}\.dkr\.ecr\.${REGION}\.amazonaws\.com$ ]] || die "expected exactly one ECR registry in $REGION"

if [[ -z "$DB_HOST" ]]; then
  DB_HOST="$(terraform -chdir="$TF_DIR" output -raw rds_endpoint)" ||
    die "terraform output rds_endpoint failed (or pass --db-host)"
fi
[[ "$DB_HOST" =~ ^petclinic-${ENVIRONMENT}-mysql\.[a-z0-9.-]+\.rds\.amazonaws\.com$ ]] ||
  die "database host must be the petclinic-$ENVIRONMENT-mysql RDS address"

rm -rf -- "$OUT" # never leave a stale file to apply
mkdir -p "$OUT"

count=0
for service in "${SERVICES[@]}"; do
  [[ "$service" != "genai-service" || "$WITH_GENAI" == true ]] || continue
  digest=""
  if [[ " ${HOLD[*]-} " == *" all "* || " ${HOLD[*]-} " == *" $service "* ]]; then
    image="$(kubectl -n "petclinic-$ENVIRONMENT" get deployment "$service" \
      -o jsonpath='{.spec.template.spec.containers[0].image}')" || die "cannot read the live $service image"
    [[ "$image" == "$REGISTRY/petclinic-$ENVIRONMENT/$service@sha256:"* ]] ||
      die "$service does not run a digest from this registry; it cannot be held"
    digest="${image#*@}"
    [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || die "unexpected digest for $service"
  fi
  db=""
  [[ "$DB_SERVICES" != *" $service "* ]] || db="$DB_HOST"

  REGISTRY="$REGISTRY" DB="$db" DIGEST="$digest" SERVICE="$service" MANUAL="$MANUAL" \
    python3 -I - "$SRC/$service.yaml" "$OUT/$service.yaml" <<'PY'
import os, sys, yaml
app = yaml.safe_load(open(sys.argv[1]))
env = os.environ
params = [("image.registry", env["REGISTRY"])]
if env["DB"]:
    params.append(("database.host", env["DB"]))
if env["DIGEST"]:
    params.append((f"perService.{env['SERVICE']}.image.digest", env["DIGEST"]))
app["spec"]["source"]["helm"]["parameters"] = [{"name": n, "value": v, "forceString": True} for n, v in params]
if env["MANUAL"] == "true":
    app["spec"]["syncPolicy"].pop("automated", None)
with open(sys.argv[2], "w") as out:
    yaml.safe_dump(app, out, sort_keys=False)
PY
  sync="manual"
  grep -q 'automated:' "$OUT/$service.yaml" && sync="automated"
  echo "$service-$ENVIRONMENT: sync $sync${digest:+, image held at its live digest}"
  count=$((count + 1))
done

echo "Rendered $count Applications to ${OUT#"$ROOT/"}. Nothing was applied."
echo "Apply one at a time: kubectl apply -f ${OUT#"$ROOT/"}/{service}.yaml"
