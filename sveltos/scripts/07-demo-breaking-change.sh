#!/usr/bin/env bash
# Show that Sveltos refuses a release whose Profile does not match the
# published API contract. The script publishes a catalog with a breaking
# change (completed becomes a string), posts a second release of the same
# Profile, and waits for the refusal on its ClusterSummary. The running
# request-logger must keep working. At the end the second release is
# removed and the compatible catalog is back; on a failure the trap does the
# same, after it has saved the state of the release for diagnostics.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

need kubectl

STEP="$(basename "$0" .sh)"
RELEASE_FILE="${MANIFEST_DIR}/requests/request-logger-breaking.yaml"
RELEASE="$(metadata_name "${RELEASE_FILE}")"
RUNNING_RELEASE="$(metadata_name "${MANIFEST_DIR}/requests/request-logger.yaml")"
TIMEOUT_SECONDS="${TIMEOUT_SECONDS:-120}"
restored=false

# Remove the breaking release and put the compatible catalog back.
# "strict" stops the script if that does not work; "lenient" only logs it,
# for the trap, which must not hide the first error.
# Usage: restore strict|lenient
restore() {
  local mode="$1" problem=""
  if [[ "${restored}" == true ]]; then
    return 0
  fi
  restored=true
  log "removing release ${RELEASE} and restoring the compatible API catalog"
  kube -n "${DEMO_NAMESPACE}" delete "${RELEASE_RESOURCE}/${RELEASE}" --ignore-not-found --timeout=120s ||
    problem="could not delete release ${RELEASE}"
  # Wait for Sveltos to drop the release's ClusterProfile first, so the
  # release is never deployed with the restored catalog.
  if [[ -z "${problem}" ]] &&
    ! wait_gone - "${CLUSTERPROFILE_RESOURCE}/$(expected_clusterprofile "${RELEASE}")" 120; then
    problem="Sveltos did not remove the ClusterProfile of ${RELEASE}"
  fi
  # The catalog goes back in every case, so the running release recovers.
  apply_catalog good || problem="${problem:+${problem}; }could not restore the compatible catalog"
  if [[ -n "${problem}" ]]; then
    if [[ "${mode}" == strict ]]; then
      die "${problem}"
    fi
    log "cleanup problem: ${problem}"
  fi
}

on_exit() {
  local code=$?
  if ((code != 0)); then
    save_release_state "${STEP}" "${RELEASE}"
  fi
  restore lenient
  exit "${code}"
}
trap on_exit EXIT

apply_catalog breaking

log "posting release ${RELEASE}, which Sveltos should refuse"
apply_manifest "${RELEASE_FILE}"

clusterprofile="$(wait_clusterprofile "${RELEASE}" "${TIMEOUT_SECONDS}")"
log "Sveltos created ClusterProfile ${clusterprofile}; waiting for the refusal"
wait_refusal "${clusterprofile}" "${TIMEOUT_SECONDS}" "API contract validation failed" "response.completed"
expect_nothing_deployed "${RELEASE}"

# The running release reads the same catalog, so its own ClusterSummary now
# fails too. Sveltos keeps what it already deployed, so the app keeps working.
log "checking that the running ${RUNNING_RELEASE} still works"
kube -n "${DEMO_NAMESPACE}" rollout status "deployment/${RUNNING_RELEASE}" --timeout=60s
"${SCRIPT_DIR}/06-smoke-test.sh"

restore strict

running_clusterprofile="$(expected_clusterprofile "${RUNNING_RELEASE}")"
log "waiting for ${running_clusterprofile} to be Provisioned again with the compatible catalog"
wait_feature "${running_clusterprofile}" Provisioned 120 >/dev/null

log "breaking change demo completed"
