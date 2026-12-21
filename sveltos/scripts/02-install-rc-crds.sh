#!/usr/bin/env bash
# Install the RuntimeConditionsProfile and RuntimeConditionsFulfillment CRDs
# from their pinned Helm chart.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

need helm kubectl

log "installing Runtime Conditions CRDs chart ${RC_CRD_CHART_VERSION}"
kube_helm upgrade --install runtime-conditions-crd "${RC_CRD_CHART}" \
  --namespace "${PLATFORM_NAMESPACE}" \
  --create-namespace \
  --version "${RC_CRD_CHART_VERSION}" \
  --wait \
  --timeout 5m

for crd in "${RCP_RESOURCE}" "${RCF_RESOURCE}"; do
  kube wait --for=create "crd/${crd}" --timeout=60s
  kube wait --for=condition=Established "crd/${crd}" --timeout=60s
done
log "Runtime Conditions CRDs are installed"
