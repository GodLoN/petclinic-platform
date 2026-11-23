#!/usr/bin/env bash
set -euo pipefail

#
# build-push-images.sh — Build linux/arm64 service images from the application repo and push to ECR
#
# Implements PETPLAT-85 (initial manual build and push). CI will replace this for later builds.
#
# What it does, per service:
#   1. ./mvnw -pl spring-petclinic-<svc> package   (jar only; the sibling buildDocker profile is NOT used,
#                                                    because it builds linux/amd64 and tags images locally)
#   2. docker buildx build --platform linux/arm64 --push
#        -f <app-repo>/docker/Dockerfile          (the sibling's Dockerfile, unchanged)
#        build context = <app-repo>/spring-petclinic-<svc>/target
#        --build-arg ARTIFACT_NAME=<jar basename>, EXPOSED_PORT=<docker.exposed.port or 9090>
#        -t <account>.dkr.ecr.<region>.amazonaws.com/petclinic-<env>/<svc>:<tag>
#
# The application source is not modified. Maven writes build output to each module's target/ directory.
#
# Usage:
#   ./scripts/build-push-images.sh --env dev --tag v1.0.0
#   ./scripts/build-push-images.sh --env dev --tag a1b2c3d --services "visits-service vets-service"
#   ./scripts/build-push-images.sh --env dev --tag v1.0.0 --dry-run    # print the plan, build/push nothing
#   ./scripts/build-push-images.sh --env dev --tag v1.0.0 --app-repo /path/to/spring-petclinic-microservices
#
# Options:
#   --env <dev|prod>        Target environment (required). Selects the petclinic-<env>/ repository prefix.
#   --tag <tag>             Image tag (required). Use a commit SHA or semver. "latest" is rejected.
#   --app-repo <path>       Path to spring-petclinic-microservices
#                           (default: $APP_REPO, else ../spring-petclinic-microservices next to this repo)
#   --services "<list>"     Space-separated subset of services (default: all 8)
#   --region <region>       ECR region (default: eu-central-1)
#   --dry-run               Run local prerequisite checks and print every command. Nothing is built, logged in, or pushed.
#   -h, --help              Show this help
#
# Requirements: JDK 17+, Docker with buildx, and an arm64-capable builder
# (native arm64 host, or QEMU binfmt registered for linux/arm64).
# The aws CLI is needed only for a real run (account lookup and ECR login).
#

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLATFORM_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

ALL_SERVICES=(
  config-server
  discovery-server
  api-gateway
  customers-service
  visits-service
  vets-service
  genai-service
  admin-server
)
# EXPOSE port per service. Taken from the effective runtime config (server.port in the
# spring-petclinic-microservices-config repo) and docker-compose.yml published ports.
# The sibling module poms are NOT used: their docker.image.exposed.port values are stale
# (api-gateway pom says 8081, runtime is 8080), and visits-service sets a different property
# that the parent buildDocker profile never reads.
declare -A EXPOSED_PORT_OF=(
  [config-server]=8888
  [discovery-server]=8761
  [api-gateway]=8080
  [customers-service]=8081
  [visits-service]=8082
  [vets-service]=8083
  [genai-service]=8084
  [admin-server]=9090
)

ENV_NAME=""
TAG=""
APP_REPO="${APP_REPO:-$PLATFORM_ROOT/../spring-petclinic-microservices}"
SERVICES_ARG=""
REGION="eu-central-1"
BUILDER="${BUILDER:-petclinic-arm64}"
DRY_RUN=false

usage() {
  sed -n '3,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env)        [[ $# -ge 2 ]] || die "--env requires a value"; ENV_NAME="$2"; shift 2 ;;
    --tag)        [[ $# -ge 2 ]] || die "--tag requires a value"; TAG="$2"; shift 2 ;;
    --app-repo)   [[ $# -ge 2 ]] || die "--app-repo requires a value"; APP_REPO="$2"; shift 2 ;;
    --services)   [[ $# -ge 2 ]] || die "--services requires a value"; SERVICES_ARG="$2"; shift 2 ;;
    --region)     [[ $# -ge 2 ]] || die "--region requires a value"; REGION="$2"; shift 2 ;;
    --builder)    [[ $# -ge 2 ]] || die "--builder requires a value"; BUILDER="$2"; shift 2 ;;
    --dry-run)    DRY_RUN=true; shift ;;
    -h|--help)    usage; exit 0 ;;
    *)            echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

[[ "$ENV_NAME" == "dev" || "$ENV_NAME" == "prod" ]] || die "--env must be dev or prod"
[[ -n "$TAG" ]] || die "--tag is required"
[[ "$TAG" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]] || die "invalid image tag '$TAG'"
[[ "$TAG" != "latest" ]] || die "tag 'latest' is not allowed (use a commit SHA or semver)"

if [[ -n "$SERVICES_ARG" ]]; then
  read -r -a SERVICES <<<"$SERVICES_ARG"
else
  SERVICES=("${ALL_SERVICES[@]}")
fi
for svc in "${SERVICES[@]}"; do
  valid=false
  for known in "${ALL_SERVICES[@]}"; do [[ "$svc" == "$known" ]] && valid=true; done
  $valid || die "unknown service '$svc' (valid: ${ALL_SERVICES[*]})"
done

# ---------------------------------------------------------------------------
# Prerequisites
# ---------------------------------------------------------------------------

check_prereqs() {
  command -v docker >/dev/null 2>&1 || die "docker not found in PATH"
  docker buildx version >/dev/null 2>&1 || die "docker buildx not available (install the buildx plugin)"

  if ! $DRY_RUN; then
    command -v aws >/dev/null 2>&1 || die "aws CLI not found in PATH (needed for account lookup and ECR login)"
  fi

  command -v java >/dev/null 2>&1 || die "java not found in PATH (JDK 17+ required)"
  local jver
  jver="$(java -version 2>&1 | sed -n 's/.*version "\([0-9]*\).*/\1/p' | head -n1)"
  [[ -n "$jver" ]] || die "could not parse 'java -version' output"
  (( jver >= 17 )) || die "JDK 17+ required (found $jver). The sibling pom sets java.version=17."

  [[ -d "$APP_REPO" ]] || die "application repo not found: $APP_REPO (set --app-repo or APP_REPO)"
  [[ -x "$APP_REPO/mvnw" ]] || die "Maven wrapper not found or not executable: $APP_REPO/mvnw"
  [[ -f "$APP_REPO/docker/Dockerfile" ]] || die "Dockerfile not found: $APP_REPO/docker/Dockerfile"
  for svc in "${SERVICES[@]}"; do
    [[ -d "$APP_REPO/spring-petclinic-$svc" ]] || die "module directory missing: $APP_REPO/spring-petclinic-$svc"
  done

  check_arm64_builder
}

# linux/arm64 needs either a native arm64 host or QEMU binfmt handlers registered with the kernel.
check_arm64_builder() {
  local host_arch
  host_arch="$(uname -m)"
  case "$host_arch" in
    aarch64|arm64)
      echo "Host is $host_arch: native linux/arm64 builds available."
      return 0
      ;;
  esac

  if [[ -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]]; then
    echo "Host is $host_arch: QEMU binfmt for aarch64 is registered."
  else
    die "host is $host_arch and QEMU binfmt for aarch64 is not registered. Run:
       docker run --privileged --rm tonistiigi/binfmt --install arm64
     then re-run this script."
  fi

  # Check the builder this script will use, not whichever builder is active.
  local binfo
  binfo="$(docker buildx inspect "$BUILDER" 2>/dev/null)" \
    || die "buildx builder '$BUILDER' not found. Create it with:
       docker buildx create --name $BUILDER --driver docker-container
       docker buildx inspect --bootstrap $BUILDER"
  grep -q 'Driver:[[:space:]]*docker-container' <<<"$binfo" \
    || die "buildx builder '$BUILDER' must use the docker-container driver"
  grep -q 'linux/arm64' <<<"$binfo" \
    || die "buildx builder '$BUILDER' does not list linux/arm64. Run: docker buildx inspect --bootstrap $BUILDER"
  echo "Builder '$BUILDER' supports linux/arm64."
}

# ---------------------------------------------------------------------------
# Build and push
# ---------------------------------------------------------------------------

build_and_push_service() {
  local svc="$1" registry="$2"
  local module_dir="$APP_REPO/spring-petclinic-$svc"
  local image="$registry/petclinic-$ENV_NAME/$svc:$TAG"
  local port="${EXPOSED_PORT_OF[$svc]}"

  echo ""
  echo "==> $svc"
  echo "    image:        $image"
  echo "    exposed port: $port"

  if $DRY_RUN; then
    echo "    [dry-run] (cd $APP_REPO && ./mvnw -B -DskipTests -pl spring-petclinic-$svc package)"
    echo "    [dry-run] docker buildx build --builder $BUILDER --platform linux/arm64 -f $APP_REPO/docker/Dockerfile \\"
    echo "                --build-arg ARTIFACT_NAME=<jar-basename> --build-arg EXPOSED_PORT=$port \\"
    echo "                -t $image --push $module_dir/target"
    return 0
  fi

  (cd "$APP_REPO" && ./mvnw -B -DskipTests -pl "spring-petclinic-$svc" package)

  local jars=()
  while IFS= read -r -d '' j; do jars+=("$j"); done < <(find "$module_dir/target" -maxdepth 1 -name '*.jar' -print0)
  if (( ${#jars[@]} != 1 )); then
    die "expected exactly one jar in $module_dir/target, found ${#jars[@]}"
  fi
  local jar_path="${jars[0]}"
  local artifact_name
  artifact_name="$(basename "$jar_path" .jar)"

  docker buildx build \
    --builder "$BUILDER" \
    --platform linux/arm64 \
    -f "$APP_REPO/docker/Dockerfile" \
    --build-arg "ARTIFACT_NAME=$artifact_name" \
    --build-arg "EXPOSED_PORT=$port" \
    -t "$image" \
    --push \
    "$module_dir/target"

  echo "    pushed: $image"
}

main() {
  check_prereqs

  local registry
  if $DRY_RUN; then
    registry="<account>.dkr.ecr.$REGION.amazonaws.com"
    echo "Dry run: no build, login or push will happen. Account is shown as <account>."
  else
    local account
    account="$(aws sts get-caller-identity --region "$REGION" --query Account --output text)"
    [[ "$account" =~ ^[0-9]{12}$ ]] || die "could not determine AWS account ID (got '$account')"
    registry="$account.dkr.ecr.$REGION.amazonaws.com"

    # Pre-flight: the target repositories must exist. Creating them is Terraform's job.
    for svc in "${SERVICES[@]}"; do
      aws ecr describe-repositories --region "$REGION" \
        --repository-names "petclinic-$ENV_NAME/$svc" >/dev/null \
        || die "ECR repository petclinic-$ENV_NAME/$svc not found. Apply the ecr module first (PETPLAT-20)."
    done

    # Log in once. ecr-login.sh pipes the password directly into docker login.
    "$SCRIPT_DIR/ecr-login.sh" --region "$REGION"
  fi

  echo "Building linux/arm64 images for env=$ENV_NAME tag=$TAG from $APP_REPO"
  for svc in "${SERVICES[@]}"; do
    build_and_push_service "$svc" "$registry"
  done

  echo ""
  if $DRY_RUN; then
    echo "Dry run complete. No images were built or pushed."
  else
    echo "All ${#SERVICES[@]} image(s) pushed with tag $TAG."
  fi
}

main
