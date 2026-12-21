#!/usr/bin/env bash
# Post the app's Runtime Conditions Profile, unchanged, and a release request
# for it. Sveltos runs the rc-resolver Lua policy, which checks the Profile
# against the API catalog and deploys Redis and the app with the right
# environment variables.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

need kubectl

RELEASE_FILE="${MANIFEST_DIR}/requests/request-logger.yaml"
RELEASE="$(metadata_name "${RELEASE_FILE}")"
PROFILE_FILE="${REPO_ROOT}/artifacts/request-logger-http.profile.yaml"
EXPECTED_ENV="TODOS_API_URL REDIS_HOST REDIS_PORT"

log "posting the Profile ${PROFILE_FILE#"${REPO_ROOT}/"}"
kube -n "${DEMO_NAMESPACE}" apply -f "${PROFILE_FILE}"

log "posting the release request ${RELEASE}"
apply_manifest "${RELEASE_FILE}"

clusterprofile="$(wait_clusterprofile "${RELEASE}" 120)"
log "Sveltos created ClusterProfile ${clusterprofile}; waiting for it to be Provisioned"
# Plain Failed can pass while Sveltos retries; FailedNonRetriable never does.
wait_feature "${clusterprofile}" Provisioned 300 FailedNonRetriable >/dev/null

kube -n "${DEMO_NAMESPACE}" rollout status "deployment/${RELEASE}-cache" --timeout=180s
kube -n "${DEMO_NAMESPACE}" rollout status "deployment/${RELEASE}" --timeout=180s

env_names="$(kube -n "${DEMO_NAMESPACE}" get "deployment/${RELEASE}" \
  -o jsonpath='{.spec.template.spec.containers[?(@.name=="app")].env[*].name}')"
if [[ "${env_names}" != "${EXPECTED_ENV}" ]]; then
  die "the app container has env '${env_names}', expected '${EXPECTED_ENV}'"
fi
log "the app container gets ${env_names}"

message="$(kube -n "${DEMO_NAMESPACE}" get "configmap/${RELEASE}-resolution" -o jsonpath='{.data.message}')"
summary="$(kube -n "${DEMO_NAMESPACE}" get "configmap/${RELEASE}-resolution" -o jsonpath='{.data.resolvedConditions\.json}')"
if [[ "${message}" != "Application release resolved" ]]; then
  die "configmap/${RELEASE}-resolution has message '${message}'"
fi
if [[ "${summary}" != *'"unnamedConditions":2'* || "${summary}" != *'"fulfillments":[]'* ]]; then
  die "configmap/${RELEASE}-resolution does not show 2 unnamed Conditions and no Fulfillments: ${summary}"
fi
log "resolution summary: ${summary}"

fulfillments="$(kube -n "${DEMO_NAMESPACE}" get "${RCF_RESOURCE}" -o name)"
if [[ -n "${fulfillments}" ]]; then
  die "expected no RuntimeConditionsFulfillment for a Profile with unnamed Conditions, found: ${fulfillments}"
fi

kube -n "${DEMO_NAMESPACE}" get deployments,services,configmaps -l "${RELEASE_LABEL}=${RELEASE}"
log "${RELEASE} is deployed and wired by Sveltos"
