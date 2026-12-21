#!/usr/bin/env bash
# Helpers for the Sveltos demo scripts. Every script loads this file first
# with "source"; it is not a script to run on its own.
set -euo pipefail

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(dirname "${DEMO_DIR}")"
MANIFEST_DIR="${DEMO_DIR}/manifests"
GENERATED_DIR="${DEMO_DIR}/generated"
# shellcheck source=../versions.env
source "${DEMO_DIR}/versions.env"

# Where saved cluster state goes. kind-ci.sh uploads this folder from CI.
DIAGNOSTICS_DIR="${DIAGNOSTICS_DIR:-${GENERATED_DIR}/diagnostics}"
export DIAGNOSTICS_DIR

# By default the cluster pulls the published app images. After
# load-images.sh has put local copies in the node, use IfNotPresent.
IMAGE_PULL_POLICY="${IMAGE_PULL_POLICY:-Always}"
export IMAGE_PULL_POLICY

# The kubectl context of the demo cluster. kube and kube_helm always pass it,
# so the scripts never act on whatever context is current.
KUBE_CONTEXT="kind-${KIND_CLUSTER_NAME}"

# Fixed names. Keep them in step with manifests/namespaces.yaml,
# manifests/sveltos/values.yaml (the label of the management cluster) and
# manifests/platform/eventtrigger.yaml (the catalog and settings refs).
DEMO_NAMESPACE=demo
PLATFORM_NAMESPACE=sveltos-demo-system
SVELTOS_NAMESPACE=projectsveltos
MGMT_NAMESPACE=mgmt
MGMT_CLUSTER=mgmt
MGMT_CLUSTER_LABEL_KEY=type
MGMT_CLUSTER_LABEL_VALUE=mgmt
CATALOG_CONFIGMAP=platform-api-catalog
SETTINGS_CONFIGMAP=rc-platform-settings
RESOLVER_CONFIGMAP=rc-resolver
PART_OF_LABEL=app.kubernetes.io/part-of=rc-sveltos-demo
# Label that the Lua policy puts on every object it makes for a release.
RELEASE_LABEL=sveltos.demoteam.io/release
# Name of the app Service port that the Lua policy writes.
APP_PORT_NAME=http

# Resources with their API group, so kubectl never has to guess.
RELEASE_RESOURCE=applicationreleases.sveltos.demoteam.io
RCP_RESOURCE=runtimeconditionsprofiles.runtimeconditions.io
RCF_RESOURCE=runtimeconditionsfulfillments.runtimeconditions.io
CLUSTERPROFILE_RESOURCE=clusterprofiles.config.projectsveltos.io
CLUSTERSUMMARY_RESOURCE=clustersummaries.config.projectsveltos.io
SVELTOSCLUSTER_RESOURCE=sveltosclusters.lib.projectsveltos.io
EVENTREPORT_RESOURCE=eventreports.lib.projectsveltos.io

EVENTTRIGGER_FILE="${MANIFEST_DIR}/platform/eventtrigger.yaml"
# Labels that Sveltos puts on each ClusterProfile it makes from an event.
EVENT_NAME_LABEL=eventtrigger.lib.projectsveltos.io/resourcename
EVENT_NAMESPACE_LABEL=eventtrigger.lib.projectsveltos.io/resourcenamespace
# Label that Sveltos puts on each ClusterSummary of a ClusterProfile.
CLUSTERSUMMARY_PROFILE_LABEL=projectsveltos.io/cluster-profile-name

# Messages go to stderr with the time, so they never mix with output that a
# caller reads from stdout.
log() {
  printf '%s sveltos-demo: %s\n' "$(date +%H:%M:%S)" "$*" >&2
}

die() {
  log "ERROR: $*"
  exit 1
}

# Stop unless every named tool is on PATH. Usage: need TOOL...
need() {
  local tool
  for tool in "$@"; do
    command -v "${tool}" >/dev/null 2>&1 || die "this step needs '${tool}', but it is not on PATH"
  done
}

kube() {
  kubectl --context "${KUBE_CONTEXT}" "$@"
}

kube_helm() {
  helm --kube-context "${KUBE_CONTEXT}" "$@"
}

# True when kind knows a cluster named KIND_CLUSTER_NAME.
cluster_present() {
  local name
  while IFS= read -r name; do
    if [[ "${name}" == "${KIND_CLUSTER_NAME}" ]]; then
      return 0
    fi
  done < <(kind get clusters 2>/dev/null || true)
  return 1
}

# Print the sha256 of a file. Usage: file_sha256 FILE
file_sha256() {
  local line
  if command -v sha256sum >/dev/null 2>&1; then
    line="$(sha256sum "$1")"
  else
    line="$(shasum -a 256 "$1")"
  fi
  printf '%s\n' "${line%% *}"
}

# Stop if APP_IMAGE_TAG is empty or "latest". Call it as its own command,
# never inside $(...), or the stop does not reach the script.
check_app_image_tag() {
  case "${APP_IMAGE_TAG}" in
    "" | latest) die "APP_IMAGE_TAG must be a fixed tag such as v0.1.0, not '${APP_IMAGE_TAG}'" ;;
  esac
}

# "linux/<cpu>" of the Docker host, which is also the platform of kind nodes.
docker_platform() {
  printf 'linux/%s\n' "$(docker version --format '{{.Server.Arch}}')"
}

# Print metadata.name of a one-object YAML file. Usage: metadata_name FILE
metadata_name() {
  local name
  name="$(awk '/^metadata:/ { m = 1; next } m && /^[^ #]/ { m = 0 } m && /^  name:/ { print $2; exit }' "$1")"
  [[ -n "${name}" ]] || die "no metadata.name in $1"
  printf '%s\n' "${name}"
}

# Print a plain value from the spec of a release request.
# Usage: release_spec_value FILE KEY
release_spec_value() {
  local value
  value="$(awk -v key="$2:" '/^spec:/ { s = 1; next } s && /^[^ #]/ { s = 0 } s && $1 == key { print $2; exit }' "$1")"
  [[ -n "${value}" ]] || die "no spec.$2 in $1"
  printf '%s\n' "${value}"
}

# Print a manifest with the demo's image settings: every image from
# APP_IMAGE_REGISTRY gets APP_IMAGE_TAG, and "imagePullPolicy: Always"
# becomes IMAGE_PULL_POLICY. Usage: render_manifest FILE
render_manifest() {
  local registry="${APP_IMAGE_REGISTRY//./\\.}"
  sed \
    -e "s|\(${registry}/[a-z0-9-]*\):[A-Za-z0-9._-]*|\1:${APP_IMAGE_TAG}|g" \
    -e "s|^\( *imagePullPolicy:\) Always *$|\1 ${IMAGE_PULL_POLICY}|" \
    "$1"
}

# Apply a manifest after render_manifest. Usage: apply_manifest FILE
apply_manifest() {
  check_app_image_tag
  render_manifest "$1" | kube apply -f -
}

# Server-side apply from stdin. Large ConfigMaps, such as the one with the
# Lua policy, then do not get a last-applied annotation.
apply_server_side() {
  kube apply --server-side --force-conflicts --field-manager=rc-sveltos-demo -f -
}

# Put local Docker images into the kind node. All images go into one archive
# that holds only the node's platform, and kind imports that archive. Docker
# before version 28 has no "save --platform"; it saves one platform anyway.
# Usage: load_into_kind IMAGE...
load_into_kind() (
  workdir="$(mktemp -d "${TMPDIR:-/tmp}/rc-sveltos-images.XXXXXX")"
  trap 'rm -rf "${workdir}"' EXIT
  if ! docker save --platform "$(docker_platform)" -o "${workdir}/images.tar" "$@" 2>/dev/null; then
    docker save -o "${workdir}/images.tar" "$@"
  fi
  kind load image-archive "${workdir}/images.tar" --name "${KIND_CLUSTER_NAME}"
)

# Publish the API catalog as the ConfigMap CATALOG_CONFIGMAP. Each file in
# catalog/apis/ becomes one key with its file name. "good" uses every file
# whose name does not end in .breaking.yaml. "breaking" keeps the same keys,
# but X.yaml gets the content of X.breaking.yaml when that file exists.
# Usage: apply_catalog good|breaking
apply_catalog() {
  local variant="$1"
  local file key src swapped=0
  local -a from_files=()
  case "${variant}" in
    good | breaking) ;;
    *) die "apply_catalog: unknown catalog variant '${variant}', use good or breaking" ;;
  esac
  for file in "${REPO_ROOT}"/catalog/apis/*.yaml; do
    key="$(basename "${file}")"
    if [[ "${key}" == *.breaking.yaml ]]; then
      continue
    fi
    src="${file}"
    if [[ "${variant}" == breaking && -f "${file%.yaml}.breaking.yaml" ]]; then
      src="${file%.yaml}.breaking.yaml"
      swapped=$((swapped + 1))
    fi
    from_files+=("--from-file=${key}=${src}")
  done
  if [[ "${#from_files[@]}" -eq 0 ]]; then
    die "no catalog files found in ${REPO_ROOT}/catalog/apis"
  fi
  if [[ "${variant}" == breaking && "${swapped}" -eq 0 ]]; then
    die "no *.breaking.yaml file found in ${REPO_ROOT}/catalog/apis"
  fi
  log "publishing the ${variant} API catalog as ${PLATFORM_NAMESPACE}/${CATALOG_CONFIGMAP}"
  kube -n "${PLATFORM_NAMESPACE}" create configmap "${CATALOG_CONFIGMAP}" "${from_files[@]}" \
    --dry-run=client -o yaml |
    kube label --local -f - -o yaml \
      "${PART_OF_LABEL}" \
      "sveltos.demoteam.io/catalog-variant=${variant}" |
    apply_server_side
}

# Print "<kind>/<name>" of the EventTrigger in manifests/platform.
eventtrigger_reference() {
  local kind name
  kind="$(sed -n 's/^kind: *\([A-Za-z]*\) *$/\1/p' "${EVENTTRIGGER_FILE}")"
  name="$(metadata_name "${EVENTTRIGGER_FILE}")"
  [[ -n "${kind}" ]] || die "no kind in ${EVENTTRIGGER_FILE}"
  printf '%s/%s\n' "${kind}" "${name}"
}

# Print the ClusterProfile name that the EventTrigger's profileNameFormat
# gives for a release in the demo namespace. Usage: expected_clusterprofile RELEASE
expected_clusterprofile() {
  local format
  format="$(sed -n 's/^ *profileNameFormat: *"\(.*\)" *$/\1/p' "${EVENTTRIGGER_FILE}")"
  if [[ -z "${format}" ]]; then
    die "could not read profileNameFormat from ${EVENTTRIGGER_FILE}"
  fi
  format="${format//'{{ .MatchingResource.Namespace }}'/${DEMO_NAMESPACE}}"
  format="${format//'{{ .MatchingResource.Name }}'/$1}"
  printf '%s\n' "${format}"
}

# Print the name of the ClusterProfile that Sveltos created for a release in
# the demo namespace, or nothing. Usage: clusterprofile_for RELEASE
clusterprofile_for() {
  kube get "${CLUSTERPROFILE_RESOURCE}" \
    -l "${EVENT_NAME_LABEL}=$1,${EVENT_NAMESPACE_LABEL}=${DEMO_NAMESPACE}" \
    -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true
}

# Wait until Sveltos has created the ClusterProfile for a release, check its
# name, and print it. Usage: wait_clusterprofile RELEASE TIMEOUT_SECONDS
wait_clusterprofile() {
  local release="$1" timeout="$2"
  local expected name deadline
  expected="$(expected_clusterprofile "${release}")"
  deadline=$((SECONDS + timeout))
  while :; do
    name="$(clusterprofile_for "${release}")"
    if [[ -n "${name}" ]]; then
      if [[ "${name}" != "${expected}" ]]; then
        die "the ClusterProfile for release ${release} is '${name}', expected '${expected}'"
      fi
      printf '%s\n' "${name}"
      return 0
    fi
    if ((SECONDS >= deadline)); then
      die "Sveltos did not create a ClusterProfile for release ${release} within ${timeout}s"
    fi
    sleep 3
  done
}

# Print one field of the Resources feature on the ClusterSummary of a
# ClusterProfile, or nothing if it is not there yet.
# Usage: feature_field CLUSTERPROFILE status|failureMessage
feature_field() {
  local clusterprofile="$1" field="$2"
  case "${field}" in
    status | failureMessage) ;;
    *) die "feature_field: unknown field '${field}', use status or failureMessage" ;;
  esac
  kube -n "${MGMT_NAMESPACE}" get "${CLUSTERSUMMARY_RESOURCE}" \
    -l "${CLUSTERSUMMARY_PROFILE_LABEL}=${clusterprofile}" \
    -o jsonpath="{range .items[*]}{.status.featureSummaries[?(@.featureID==\"Resources\")].${field}}{end}" \
    2>/dev/null || true
}

# True when STATUS is one of the "|"-separated values in LIST.
status_in() {
  local status="$1" item
  local -a items
  IFS='|' read -r -a items <<<"$2"
  for item in "${items[@]}"; do
    if [[ "${status}" == "${item}" ]]; then
      return 0
    fi
  done
  return 1
}

# Wait until the Resources feature of a ClusterProfile reaches one of the
# WANTED statuses, and print that status. Stop at once if it reaches one of
# the FORBIDDEN statuses. Both are "|"-separated lists, for example
# "Failed|FailedNonRetriable".
# Usage: wait_feature CLUSTERPROFILE WANTED TIMEOUT_SECONDS [FORBIDDEN]
wait_feature() {
  local clusterprofile="$1" wanted="$2" timeout="$3" forbidden="${4:-}"
  local status deadline
  deadline=$((SECONDS + timeout))
  while :; do
    status="$(feature_field "${clusterprofile}" status)"
    if [[ -n "${status}" && -n "${forbidden}" ]] && status_in "${status}" "${forbidden}"; then
      log "failureMessage: $(feature_field "${clusterprofile}" failureMessage)"
      die "ClusterProfile ${clusterprofile} reached ${status}, which this step must never see"
    fi
    if [[ -n "${status}" ]] && status_in "${status}" "${wanted}"; then
      printf '%s\n' "${status}"
      return 0
    fi
    if ((SECONDS >= deadline)); then
      log "status: ${status:-<none>}"
      log "failureMessage: $(feature_field "${clusterprofile}" failureMessage)"
      die "ClusterProfile ${clusterprofile} did not reach ${wanted} within ${timeout}s"
    fi
    sleep 3
  done
}

# Wait until Sveltos refuses a ClusterProfile with a failureMessage that
# holds every TEXT, then print the message. Stop at once on Provisioned.
# Usage: wait_refusal CLUSTERPROFILE TIMEOUT_SECONDS TEXT...
wait_refusal() {
  local clusterprofile="$1" timeout="$2"
  shift 2
  local deadline message status text missing remaining
  deadline=$((SECONDS + timeout))
  while :; do
    remaining=$((deadline - SECONDS))
    ((remaining > 0)) || remaining=1
    status="$(wait_feature "${clusterprofile}" 'Failed|FailedNonRetriable' "${remaining}" Provisioned)"
    message="$(feature_field "${clusterprofile}" failureMessage)"
    missing=""
    for text in "$@"; do
      if [[ "${message}" != *"${text}"* ]]; then
        missing="${text}"
        break
      fi
    done
    if [[ -z "${missing}" ]]; then
      log "Sveltos refused ${clusterprofile} as expected (${status})"
      printf '%s\n' "${message}"
      return 0
    fi
    if ((SECONDS >= deadline)); then
      log "failureMessage: ${message}"
      die "${clusterprofile} is ${status}, but its failureMessage does not mention '${missing}'"
    fi
    sleep 3
  done
}

# Stop if the release has a Deployment. A refused release must have none.
# Usage: expect_nothing_deployed RELEASE
expect_nothing_deployed() {
  local found
  found="$(kube -n "${DEMO_NAMESPACE}" get deployments -l "${RELEASE_LABEL}=$1" -o name)"
  if [[ -n "${found}" ]]; then
    die "release $1 was refused, but it has ${found//$'\n'/ }"
  fi
  log "nothing was deployed for release $1"
}

# Wait until a resource no longer exists. Use "-" as NAMESPACE for a
# cluster-scoped resource. Returns 1 (and logs why) on timeout, so the
# caller decides whether that stops the script.
# Usage: wait_gone NAMESPACE RESOURCE TIMEOUT_SECONDS
wait_gone() {
  local namespace="$1" resource="$2" timeout="$3"
  local found deadline
  local -a scope=()
  if [[ "${namespace}" != - ]]; then
    scope=(-n "${namespace}")
  fi
  deadline=$((SECONDS + timeout))
  while :; do
    if ! found="$(kube ${scope[@]+"${scope[@]}"} get "${resource}" --ignore-not-found -o name)"; then
      log "could not read ${resource}"
      return 1
    fi
    if [[ -z "${found}" ]]; then
      return 0
    fi
    if ((SECONDS >= deadline)); then
      log "${resource} still exists after ${timeout}s"
      return 1
    fi
    sleep 3
  done
}

# Wait until a RuntimeConditionsFulfillment exists.
# Usage: wait_rcf NAMESPACE NAME TIMEOUT_SECONDS
wait_rcf() {
  local namespace="$1" name="$2" timeout="$3"
  local deadline
  deadline=$((SECONDS + timeout))
  while :; do
    if [[ -n "$(kube -n "${namespace}" get "${RCF_RESOURCE}" "${name}" --ignore-not-found -o name 2>/dev/null)" ]]; then
      return 0
    fi
    if ((SECONDS >= deadline)); then
      die "RuntimeConditionsFulfillment ${namespace}/${name} did not appear within ${timeout}s"
    fi
    sleep 3
  done
}

# Save what Sveltos made for a release (the release, its ClusterProfile, the
# ClusterSummary and the EventReports) to DIAGNOSTICS_DIR. The step scripts
# call it when they fail, before their cleanup deletes the release.
# Usage: save_release_state STEP RELEASE
save_release_state() {
  local step="$1" release="$2" clusterprofile file
  clusterprofile="$(expected_clusterprofile "${release}")"
  file="${DIAGNOSTICS_DIR}/${step}-${release}.yaml"
  mkdir -p "${DIAGNOSTICS_DIR}"
  {
    printf '# State of release %s when step %s failed\n' "${release}" "${step}"
    kube -n "${DEMO_NAMESPACE}" get "${RELEASE_RESOURCE}/${release}" -o yaml
    printf -- '---\n'
    kube get "${CLUSTERPROFILE_RESOURCE}/${clusterprofile}" -o yaml
    printf -- '---\n'
    kube -n "${MGMT_NAMESPACE}" get "${CLUSTERSUMMARY_RESOURCE}" \
      -l "${CLUSTERSUMMARY_PROFILE_LABEL}=${clusterprofile}" -o yaml
    printf -- '---\n'
    kube get "${EVENTREPORT_RESOURCE}" -A -o yaml
    printf -- '---\n'
    kube -n "${DEMO_NAMESPACE}" get deployments,services,configmaps,"${RCF_RESOURCE}" \
      -l "${RELEASE_LABEL}=${release}" -o yaml
  } >"${file}" 2>&1 || true
  log "saved the state of release ${release} to ${file}"
}
