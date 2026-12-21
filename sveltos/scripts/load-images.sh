#!/usr/bin/env bash
# Give the kind node its images without a registry: build request-logger and
# todos-api from apps/, pull Redis, and import the three images into the
# node as one archive. Afterwards run the next steps with
# IMAGE_PULL_POLICY=IfNotPresent, so the node uses these copies.
#
# The published images are amd64 only, so hosts with another CPU (for example
# Apple silicon) need this step. CI runs it as well.
#
# Usage: sveltos/scripts/load-images.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

need docker kind
check_app_image_tag
cluster_present || die "there is no kind cluster named ${KIND_CLUSTER_NAME}; run 01-create-cluster.sh first"

# Image name, then the folder under apps/ that builds it.
APPS=(
  "todos-api todos-api"
  "request-logger request-logger-http"
)

platform="$(docker_platform)"
images=()
for entry in "${APPS[@]}"; do
  read -r image_name app_dir <<<"${entry}"
  image="${APP_IMAGE_REGISTRY}/${image_name}:${APP_IMAGE_TAG}"
  log "building ${image} from apps/${app_dir}"
  docker build --quiet --tag "${image}" "${REPO_ROOT}/apps/${app_dir}" >/dev/null
  images+=("${image}")
done

log "pulling ${REDIS_IMAGE} for ${platform}"
docker pull --quiet --platform "${platform}" "${REDIS_IMAGE}" >/dev/null
images+=("${REDIS_IMAGE}")

log "importing ${#images[@]} images into kind cluster ${KIND_CLUSTER_NAME}"
load_into_kind "${images[@]}"
log "images are in the node; use IMAGE_PULL_POLICY=IfNotPresent for the next steps"
