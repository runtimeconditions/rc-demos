#!/usr/bin/env bash
# Show that the platform records what it provided as
# RuntimeConditionsFulfillment objects. Fulfillments are only written for
# Conditions that have a name, so the script makes a named copy of the
# Profile (the file in artifacts/ is never changed) and posts a release for
# it. The api Fulfillment appears once the contract check passes; the cache
# Fulfillment appears only after Redis is available. Deleting the release
# removes everything, the Fulfillments included.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

need kubectl

STEP="$(basename "$0" .sh)"
SOURCE_PROFILE="${REPO_ROOT}/artifacts/request-logger-http.profile.yaml"
RELEASE_FILE="${MANIFEST_DIR}/requests/request-logger-named.yaml"
RELEASE="$(metadata_name "${RELEASE_FILE}")"
ENVIRONMENT="$(release_spec_value "${RELEASE_FILE}" environment)"
# The release names its Profile in spec.profileRef.name.
NAMED_PROFILE="$(awk '/^  profileRef:/ { p = 1; next } p && /^  [^ ]/ { p = 0 } p && /^    name:/ { print $2; exit }' "${RELEASE_FILE}")"
[[ -n "${NAMED_PROFILE}" ]] || die "no spec.profileRef.name in ${RELEASE_FILE}"
NAMED_PROFILE_FILE="${GENERATED_DIR}/profiles/${NAMED_PROFILE}.profile.yaml"
API_CONDITION=todos-api
CACHE_CONDITION=cache
API_RCF="${RELEASE}-${API_CONDITION}"
CACHE_RCF="${RELEASE}-${CACHE_CONDITION}"

# On a failure, save what Sveltos made, then remove the release and the
# Profile so the next step starts clean.
on_exit() {
  local code=$?
  if ((code != 0)); then
    save_release_state "${STEP}" "${RELEASE}"
    kube -n "${DEMO_NAMESPACE}" delete "${RELEASE_RESOURCE}/${RELEASE}" --ignore-not-found --timeout=120s ||
      log "cleanup problem: could not delete release ${RELEASE}"
    kube -n "${DEMO_NAMESPACE}" delete "${RCP_RESOURCE}/${NAMED_PROFILE}" --ignore-not-found --timeout=60s ||
      log "cleanup problem: could not delete Profile ${NAMED_PROFILE}"
  fi
  exit "${code}"
}
trap on_exit EXIT

# Write a copy of the Profile with metadata.name set to NAMED_PROFILE and a
# name on the api and the cache Condition. Conditions are found by their
# kind, not by their position in the list.
build_named_profile() {
  local kind
  for kind in api cache; do
    if [[ "$(grep -cE "^ *(- +)?kind: ${kind} *$" "${SOURCE_PROFILE}")" -ne 1 ]]; then
      die "expected exactly one Condition of kind ${kind} in ${SOURCE_PROFILE}"
    fi
  done
  mkdir -p "$(dirname "${NAMED_PROFILE_FILE}")"
  awk -v profile="${NAMED_PROFILE}" -v api="${API_CONDITION}" -v cache="${CACHE_CONDITION}" \
    -v source="${SOURCE_PROFILE#"${REPO_ROOT}/"}" -v writer="sveltos/scripts/$(basename "$0")" '
    # Sibling indent of a "kind:" line: its prefix, with "- " as spaces.
    function sibling_indent(line,   prefix) {
      prefix = line
      sub(/kind:.*/, "", prefix)
      gsub(/[^ ]/, " ", prefix)
      return prefix
    }
    BEGIN {
      print "# Named copy of " source ", written by"
      print "# " writer ". Do not edit."
    }
    header && /^#/ { next }
    { header = 0 }
    /^metadata:/ { in_metadata = 1; print; next }
    in_metadata && /^[^ ]/ { in_metadata = 0 }
    in_metadata && /^ +name:/ && !renamed { sub(/name:.*/, "name: " profile); renamed = 1 }
    /^ *(- +)?kind: api *$/ { print; print sibling_indent($0) "name: " api; next }
    /^ *(- +)?kind: cache *$/ { print; print sibling_indent($0) "name: " cache; next }
    { print }
    END { if (!renamed) exit 2 }
  ' header=1 "${SOURCE_PROFILE}" >"${NAMED_PROFILE_FILE}" ||
    die "could not build ${NAMED_PROFILE_FILE} from ${SOURCE_PROFILE}"
}

# Print one field of a RuntimeConditionsFulfillment.
rcf_field() {
  kube -n "${DEMO_NAMESPACE}" get "${RCF_RESOURCE}/$1" -o "jsonpath=$2"
}

expect_equal() {
  if [[ "$2" != "$3" ]]; then
    die "$1 is '$2', expected '$3'"
  fi
}

build_named_profile
log "posting the named Profile copy ${NAMED_PROFILE_FILE#"${REPO_ROOT}/"}"
kube -n "${DEMO_NAMESPACE}" apply -f "${NAMED_PROFILE_FILE}"

log "posting release ${RELEASE}"
apply_manifest "${RELEASE_FILE}"

clusterprofile="$(wait_clusterprofile "${RELEASE}" 120)"
log "Sveltos created ClusterProfile ${clusterprofile}; waiting for it to be Provisioned"
wait_feature "${clusterprofile}" Provisioned 300 FailedNonRetriable >/dev/null

log "waiting for the api Fulfillment ${API_RCF}"
wait_rcf "${DEMO_NAMESPACE}" "${API_RCF}" 120
expect_equal "${API_RCF} profileName" "$(rcf_field "${API_RCF}" '{.spec.profileName}')" "${NAMED_PROFILE}"
expect_equal "${API_RCF} condition" "$(rcf_field "${API_RCF}" '{.spec.condition}')" "${API_CONDITION}"
expect_equal "${API_RCF} environment" "$(rcf_field "${API_RCF}" '{.spec.environment}')" "${ENVIRONMENT}"
expect_equal "${API_RCF} automation tool" "$(rcf_field "${API_RCF}" '{.spec.resources[0].automation.tool}')" sveltos
log "${API_RCF} records the api Condition"

# Read the Fulfillment first and Redis second. Redis only becomes more
# available during this step, so a cache Fulfillment next to an unavailable
# Redis is a real error.
cache_rcf_found="$(kube -n "${DEMO_NAMESPACE}" get "${RCF_RESOURCE}/${CACHE_RCF}" --ignore-not-found -o name)"
available="$(kube -n "${DEMO_NAMESPACE}" get "deployment/${RELEASE}-cache" -o jsonpath='{.status.availableReplicas}')"
if ((${available:-0} < 1)); then
  if [[ -n "${cache_rcf_found}" ]]; then
    die "${CACHE_RCF} exists while Redis is not available yet"
  fi
  log "Redis is not available yet and ${CACHE_RCF} does not exist yet, as expected"
else
  log "Redis was already available, so ${CACHE_RCF} may already exist"
fi

kube -n "${DEMO_NAMESPACE}" rollout status "deployment/${RELEASE}-cache" --timeout=180s
log "waiting for the cache Fulfillment ${CACHE_RCF}"
wait_rcf "${DEMO_NAMESPACE}" "${CACHE_RCF}" 180
expect_equal "${CACHE_RCF} condition" "$(rcf_field "${CACHE_RCF}" '{.spec.condition}')" "${CACHE_CONDITION}"
expect_equal "${CACHE_RCF} resource kinds" "$(rcf_field "${CACHE_RCF}" '{.spec.resources[*].kind}')" "Deployment Service"
log "${CACHE_RCF} records the cache Condition"
kube -n "${DEMO_NAMESPACE}" get "${RCF_RESOURCE}" -l "${RELEASE_LABEL}=${RELEASE}"

log "deleting release ${RELEASE}; everything it caused must go away"
kube -n "${DEMO_NAMESPACE}" delete "${RELEASE_RESOURCE}/${RELEASE}" --timeout=120s
deadline=$((SECONDS + 180))
for resource in \
  "-|${CLUSTERPROFILE_RESOURCE}/${clusterprofile}" \
  "${DEMO_NAMESPACE}|deployment/${RELEASE}" \
  "${DEMO_NAMESPACE}|deployment/${RELEASE}-cache" \
  "${DEMO_NAMESPACE}|${RCF_RESOURCE}/${API_RCF}" \
  "${DEMO_NAMESPACE}|${RCF_RESOURCE}/${CACHE_RCF}" \
  "${DEMO_NAMESPACE}|configmap/${RELEASE}-resolution"; do
  remaining=$((deadline - SECONDS))
  ((remaining > 0)) || remaining=1
  wait_gone "${resource%%|*}" "${resource#*|}" "${remaining}" ||
    die "${resource#*|} was not removed after release ${RELEASE} was deleted"
done
log "the ClusterProfile, both Deployments, both Fulfillments and the resolution ConfigMap are gone"

kube -n "${DEMO_NAMESPACE}" delete "${RCP_RESOURCE}/${NAMED_PROFILE}" --timeout=60s
log "Fulfillment demo completed"
