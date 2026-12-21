#!/usr/bin/env bash
# First step: make sure the tools this demo calls are here, that Docker
# answers, and that the app image tag is a fixed one. It changes nothing.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

need docker kind kubectl helm curl awk sed
if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
  die "this step needs 'sha256sum' or 'shasum', but neither is on PATH"
fi
if ! docker info >/dev/null 2>&1; then
  die "docker is installed, but the Docker daemon does not answer; start Docker and run this again"
fi
check_app_image_tag

# One line per tool. sed reads all input, so no tool is cut off by a closed pipe.
printf '%-8s %s\n' \
  docker "$(docker version --format '{{.Server.Version}} on {{.Server.Os}}/{{.Server.Arch}}')" \
  kind "$(kind version)" \
  kubectl "$(kubectl version --client=true 2>/dev/null | sed -n 1p)" \
  helm "$(helm version --short)" \
  curl "$(curl --version | sed -n 1p)"

log "cluster ${KIND_CLUSTER_NAME} on ${KIND_NODE_IMAGE}, Sveltos chart ${SVELTOS_CHART_VERSION}, apps ${APP_IMAGE_REGISTRY}/*:${APP_IMAGE_TAG}"
log "all tools found"
