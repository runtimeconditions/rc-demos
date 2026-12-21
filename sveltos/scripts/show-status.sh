#!/usr/bin/env bash
# Print the state of the demo without changing anything: the managed
# cluster, the ClusterProfiles that Sveltos made from releases, the result of
# each ClusterSummary, and the demo objects.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

need kubectl

section() {
  printf '\n== %s ==\n' "$*"
}

section "SveltosCluster ${MGMT_NAMESPACE}/${MGMT_CLUSTER}"
kube -n "${MGMT_NAMESPACE}" get "${SVELTOSCLUSTER_RESOURCE}" --show-labels || true

section "ClusterProfiles made from ApplicationReleases"
kube get "${CLUSTERPROFILE_RESOURCE}" -l "${EVENT_NAME_LABEL}" \
  -L "${EVENT_NAMESPACE_LABEL},${EVENT_NAME_LABEL}" || true

section "ClusterSummaries in ${MGMT_NAMESPACE} (Resources feature)"
kube -n "${MGMT_NAMESPACE}" get "${CLUSTERSUMMARY_RESOURCE}" \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}  status: {.status.featureSummaries[?(@.featureID=="Resources")].status}{"\n"}  failureMessage: {.status.featureSummaries[?(@.featureID=="Resources")].failureMessage}{"\n"}{end}' ||
  true

section "API catalog variant"
kube -n "${PLATFORM_NAMESPACE}" get configmap "${CATALOG_CONFIGMAP}" -L sveltos.demoteam.io/catalog-variant || true

section "Releases, Profiles and Fulfillments in ${DEMO_NAMESPACE}"
kube -n "${DEMO_NAMESPACE}" get "${RELEASE_RESOURCE},${RCP_RESOURCE},${RCF_RESOURCE}" || true

section "Deployments and Services in ${DEMO_NAMESPACE}"
kube -n "${DEMO_NAMESPACE}" get deployments,services -o wide || true

section "Resolution ConfigMaps in ${DEMO_NAMESPACE}"
kube -n "${DEMO_NAMESPACE}" get configmaps -l app.kubernetes.io/component=resolution \
  -o jsonpath='{range .items[*]}{.metadata.name}: {.data.message}{"\n"}  {.data.resolvedConditions\.json}{"\n"}{end}' ||
  true
