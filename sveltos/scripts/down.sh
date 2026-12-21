#!/usr/bin/env bash
# Remove the demo by deleting its kind cluster. Files that the scripts wrote
# under sveltos/generated/ stay; delete that folder yourself if you like.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

need kind

if ! cluster_present; then
  log "there is no kind cluster named ${KIND_CLUSTER_NAME}; nothing to remove"
  exit 0
fi
kind delete cluster --name "${KIND_CLUSTER_NAME}"
log "kind cluster ${KIND_CLUSTER_NAME} is gone"
