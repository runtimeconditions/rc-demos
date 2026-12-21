#!/usr/bin/env bash
# Install Project Sveltos from its pinned Helm chart. The chart file is
# downloaded once and checked against SVELTOS_CHART_SHA256 before it is used.
# The chart registers this cluster as the SveltosCluster mgmt/mgmt; the demo
# values give it the label that the EventTrigger selects.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

need curl helm kubectl

CHART_DIR="${GENERATED_DIR}/charts"
CHART_FILE="${CHART_DIR}/projectsveltos-${SVELTOS_CHART_VERSION}.tgz"
CLUSTER_REF="${SVELTOSCLUSTER_RESOURCE}/${MGMT_CLUSTER}"
TIMEOUT_SECONDS="${TIMEOUT_SECONDS:-300}"

chart_hash_ok() {
  [[ -f "${CHART_FILE}" && "$(file_sha256 "${CHART_FILE}")" == "${SVELTOS_CHART_SHA256}" ]]
}

mkdir -p "${CHART_DIR}"
if chart_hash_ok; then
  log "using the downloaded Sveltos chart ${CHART_FILE}"
else
  log "downloading Sveltos chart ${SVELTOS_CHART_VERSION} from ${SVELTOS_CHART_URL}"
  curl -fsSL --retry 3 -o "${CHART_FILE}" "${SVELTOS_CHART_URL}"
  if ! chart_hash_ok; then
    rm -f "${CHART_FILE}"
    die "the Sveltos chart does not have the sha256 SVELTOS_CHART_SHA256 from versions.env; the file was deleted"
  fi
  log "the chart sha256 matches SVELTOS_CHART_SHA256"
fi

log "installing Sveltos chart ${SVELTOS_CHART_VERSION} in namespace ${SVELTOS_NAMESPACE}"
kube_helm upgrade --install projectsveltos "${CHART_FILE}" \
  --namespace "${SVELTOS_NAMESPACE}" \
  --create-namespace \
  --values "${MANIFEST_DIR}/sveltos/values.yaml" \
  --wait \
  --timeout 10m

kube -n "${SVELTOS_NAMESPACE}" wait deployment --all --for=condition=Available --timeout="${TIMEOUT_SECONDS}s"

log "waiting for the SveltosCluster ${MGMT_NAMESPACE}/${MGMT_CLUSTER} to be ready"
kube -n "${MGMT_NAMESPACE}" wait --for=create "${CLUSTER_REF}" --timeout="${TIMEOUT_SECONDS}s"
kube -n "${MGMT_NAMESPACE}" wait "${CLUSTER_REF}" --for=jsonpath='{.status.ready}'=true --timeout="${TIMEOUT_SECONDS}s"

cluster_label() {
  kube -n "${MGMT_NAMESPACE}" get "${CLUSTER_REF}" -o "jsonpath={.metadata.labels['$1']}" 2>/dev/null || true
}

if [[ "$(cluster_label "${MGMT_CLUSTER_LABEL_KEY}")" != "${MGMT_CLUSTER_LABEL_VALUE}" ]]; then
  log "the chart did not set the label ${MGMT_CLUSTER_LABEL_KEY}=${MGMT_CLUSTER_LABEL_VALUE}; adding it with kubectl label"
  kube -n "${MGMT_NAMESPACE}" label --overwrite "${CLUSTER_REF}" \
    "${MGMT_CLUSTER_LABEL_KEY}=${MGMT_CLUSTER_LABEL_VALUE}"
fi

# The EventTrigger needs only the label above. The Sveltos agent must run,
# because it reports the ApplicationRelease events.
agent=""
deadline=$((SECONDS + TIMEOUT_SECONDS))
until [[ -n "${agent}" ]]; do
  agent="$(kube get deployments -A \
    -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' |
    awk '$2 ~ /^sveltos-agent/ { print; exit }')"
  if [[ -z "${agent}" ]]; then
    if ((SECONDS >= deadline)); then
      die "no sveltos-agent Deployment appeared within ${TIMEOUT_SECONDS}s"
    fi
    sleep 3
  fi
done
read -r agent_namespace agent_name <<<"${agent}"
log "sveltos-agent runs as Deployment ${agent_namespace}/${agent_name}"
kube -n "${agent_namespace}" wait "deployment/${agent_name}" --for=condition=Available --timeout="${TIMEOUT_SECONDS}s"

# Sveltos also marks the cluster with sveltos-agent=present once its agent
# runs. The demo does not depend on it, so this is only shown.
if [[ "$(cluster_label sveltos-agent)" != present ]]; then
  log "note: the SveltosCluster has no sveltos-agent=present label yet; the demo does not need it"
fi

kube -n "${MGMT_NAMESPACE}" get "${SVELTOSCLUSTER_RESOURCE}" --show-labels
log "Sveltos ${SVELTOS_CHART_VERSION} is installed and manages this cluster as ${MGMT_NAMESPACE}/${MGMT_CLUSTER}"
