#!/usr/bin/env bash
# Start the kind cluster for this demo, or reuse it if it is already there,
# and add the demo namespaces.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

need kind kubectl

if ! cluster_present; then
  log "starting kind cluster ${KIND_CLUSTER_NAME} (${KIND_NODE_IMAGE})"
  kind create cluster --name "${KIND_CLUSTER_NAME}" --image "${KIND_NODE_IMAGE}" --wait 2m
else
  log "reusing the kind cluster ${KIND_CLUSTER_NAME} as it is"
  # The cluster may have been made from another shell with another
  # kubeconfig. Write its context here only when it is missing, because
  # "kind export kubeconfig" also switches the current context.
  contexts="$(kubectl config get-contexts -o name 2>/dev/null || true)"
  if [[ $'\n'"${contexts}"$'\n' != *$'\n'"${KUBE_CONTEXT}"$'\n'* ]]; then
    kind export kubeconfig --name "${KIND_CLUSTER_NAME}"
  fi
fi

kube wait --for=condition=Ready nodes --all --timeout=120s
kube apply -f "${MANIFEST_DIR}/namespaces.yaml"
log "cluster ready; every script uses the kubectl context ${KUBE_CONTEXT}"
