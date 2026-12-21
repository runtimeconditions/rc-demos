#!/usr/bin/env bash
# Ask the running request-logger to call its two dependencies, the Todos API
# and Redis, and check that both answer "ok". The calls go through the
# Kubernetes API server's service proxy, so no local port is opened.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

need kubectl

RELEASE_FILE="${MANIFEST_DIR}/requests/request-logger.yaml"
RELEASE="$(metadata_name "${RELEASE_FILE}")"
READY_PATH="$(release_spec_value "${RELEASE_FILE}" readinessPath)"
WAIT_SECONDS="${WAIT_SECONDS:-60}"
# The Lua policy names the app Service after the release and its port APP_PORT_NAME.
PROXY="/api/v1/namespaces/${DEMO_NAMESPACE}/services/${RELEASE}:${APP_PORT_NAME}/proxy"

log "waiting for ${RELEASE} to answer ${READY_PATH} through the API server"
deadline=$((SECONDS + WAIT_SECONDS))
until kube get --raw "${PROXY}${READY_PATH}" >/dev/null 2>&1; do
  if ((SECONDS >= deadline)); then
    kube -n "${DEMO_NAMESPACE}" get pods -l "${RELEASE_LABEL}=${RELEASE}" -o wide >&2 || true
    die "${RELEASE} did not answer ${READY_PATH} within ${WAIT_SECONDS}s"
  fi
  sleep 2
done

answer="$(kube get --raw "${PROXY}/demo")" || die "${RELEASE} answered /demo with an error"
printf '%s\n' "${answer}"

for check in todosApi cache; do
  if [[ "${answer}" != *"\"${check}\":\"ok\""* ]]; then
    die "${RELEASE} reports that its ${check} check failed"
  fi
done
log "smoke test passed: ${RELEASE} reaches the Todos API and Redis"
