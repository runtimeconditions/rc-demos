#!/usr/bin/env bash
# Install the platform side of the demo: the ApplicationRelease CRD, the API
# catalog, the platform settings, the rc-resolver Lua policy, the Sveltos
# EventSource and EventTrigger, and the Todos API that the catalog publishes.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

need kubectl

RESOLVER_FILE="${DEMO_DIR}/lua/resolver.lua"
[[ -f "${RESOLVER_FILE}" ]] || die "Lua policy not found: ${RESOLVER_FILE}"

for crd in eventsources.lib.projectsveltos.io eventtriggers.lib.projectsveltos.io; do
  if ! kube get "crd/${crd}" >/dev/null 2>&1; then
    die "Sveltos CRD ${crd} is missing; run 03-install-sveltos.sh first"
  fi
done

kube apply -f "${MANIFEST_DIR}/namespaces.yaml"

log "installing the ApplicationRelease CRD"
kube apply -f "${MANIFEST_DIR}/platform/applicationrelease-crd.yaml"
kube wait --for=condition=Established "crd/${RELEASE_RESOURCE}" --timeout=60s

apply_catalog good

AUTOMATION_REFERENCE="$(eventtrigger_reference)"
log "writing platform settings (Redis ${REDIS_IMAGE}, pull policy ${IMAGE_PULL_POLICY}, automation ${AUTOMATION_REFERENCE})"
kube -n "${PLATFORM_NAMESPACE}" create configmap "${SETTINGS_CONFIGMAP}" \
  --from-literal=redisImage="${REDIS_IMAGE}" \
  --from-literal=imagePullPolicy="${IMAGE_PULL_POLICY}" \
  --from-literal=automationReference="${AUTOMATION_REFERENCE}" \
  --dry-run=client -o yaml |
  kube label --local -f - -o yaml "${PART_OF_LABEL}" |
  apply_server_side

log "publishing the Lua policy ${RESOLVER_FILE#"${REPO_ROOT}/"} as ${PLATFORM_NAMESPACE}/${RESOLVER_CONFIGMAP}"
kube -n "${PLATFORM_NAMESPACE}" create configmap "${RESOLVER_CONFIGMAP}" \
  --from-file=resolver.lua="${RESOLVER_FILE}" \
  --dry-run=client -o yaml |
  kube label --local -f - -o yaml "${PART_OF_LABEL}" |
  kube annotate --local -f - -o yaml projectsveltos.io/lua=ok |
  apply_server_side

log "installing the Sveltos EventSource and EventTrigger"
kube apply -f "${MANIFEST_DIR}/platform/eventsource.yaml"
kube apply -f "${MANIFEST_DIR}/platform/eventtrigger.yaml"

TODOS_API_FILE="${MANIFEST_DIR}/apps/todos-api.yaml"
TODOS_API="$(metadata_name "${TODOS_API_FILE}")"
log "deploying the Todos API"
apply_manifest "${TODOS_API_FILE}"
kube -n "${DEMO_NAMESPACE}" rollout status "deployment/${TODOS_API}" --timeout=180s

log "platform is installed"
