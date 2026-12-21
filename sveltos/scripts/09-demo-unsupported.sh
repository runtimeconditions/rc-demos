#!/usr/bin/env bash
# Show that Sveltos refuses a Profile this platform cannot fulfill. The
# Profile asks for a memcached cache, but the platform only offers Redis.
# Nothing may be deployed. At the end the release and the Profile are
# removed and Sveltos must drop the ClusterProfile; on a failure the trap
# removes them too, after it has saved the state for diagnostics.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

need kubectl

STEP="$(basename "$0" .sh)"
RELEASE_FILE="${MANIFEST_DIR}/requests/request-logger-unsupported.yaml"
RELEASE="$(metadata_name "${RELEASE_FILE}")"
PROFILE_FILE="${MANIFEST_DIR}/profiles/request-logger-unsupported.profile.yaml"
PROFILE_NAME="$(metadata_name "${PROFILE_FILE}")"
TIMEOUT_SECONDS="${TIMEOUT_SECONDS:-120}"

remove_objects() {
  log "removing release ${RELEASE} and Profile ${PROFILE_NAME}"
  kube -n "${DEMO_NAMESPACE}" delete "${RELEASE_RESOURCE}/${RELEASE}" --ignore-not-found --timeout=120s
  kube -n "${DEMO_NAMESPACE}" delete "${RCP_RESOURCE}/${PROFILE_NAME}" --ignore-not-found --timeout=60s
}

on_exit() {
  local code=$?
  if ((code != 0)); then
    save_release_state "${STEP}" "${RELEASE}"
    remove_objects || log "cleanup problem: could not remove ${RELEASE} or ${PROFILE_NAME}"
  fi
  exit "${code}"
}
trap on_exit EXIT

log "posting the Profile ${PROFILE_FILE#"${REPO_ROOT}/"}, which asks for a memcached cache"
kube -n "${DEMO_NAMESPACE}" apply -f "${PROFILE_FILE}"

log "posting release ${RELEASE}, which Sveltos should refuse"
apply_manifest "${RELEASE_FILE}"

clusterprofile="$(wait_clusterprofile "${RELEASE}" "${TIMEOUT_SECONDS}")"
log "Sveltos created ClusterProfile ${clusterprofile}; waiting for the refusal"
wait_refusal "${clusterprofile}" "${TIMEOUT_SECONDS}" "Unsupported Runtime Conditions" "memcached"
expect_nothing_deployed "${RELEASE}"

remove_objects
wait_gone - "${CLUSTERPROFILE_RESOURCE}/${clusterprofile}" 120 ||
  die "Sveltos did not remove ClusterProfile ${clusterprofile} after the release was deleted"
log "unsupported Profile demo completed"
