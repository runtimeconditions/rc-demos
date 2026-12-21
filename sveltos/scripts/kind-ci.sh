#!/usr/bin/env bash
# CI entry point. It makes a new kind cluster, runs every demo step on it in
# order, saves diagnostics, and deletes the cluster again, pass or fail.
# kubectl and kind only use a private kubeconfig in a temp folder, so your
# own kubeconfig is never read or changed. You can run it locally too.
#
# Usage: sveltos/scripts/kind-ci.sh
set -euo pipefail

export KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-sveltos-ci}"
# The images are built from apps/ and loaded into the node, so never pull.
export IMAGE_PULL_POLICY=IfNotPresent

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

# The steps, in the order a person would run them.
STEPS=(
  00-check-prereqs
  01-create-cluster
  02-install-rc-crds
  03-install-sveltos
  load-images
  04-install-platform
  05-deploy-application
  06-smoke-test
  07-demo-breaking-change
  08-demo-fulfillments
  09-demo-unsupported
)

if (($# > 0)); then
  die "kind-ci.sh takes no arguments"
fi
need kind kubectl docker
if cluster_present; then
  die "a kind cluster named ${KIND_CLUSTER_NAME} already exists; this script only runs on a new one"
fi

KUBE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/rc-sveltos-ci.XXXXXX")"
export KUBECONFIG="${KUBE_DIR}/config"
current_step=setup

# Run a command and write its output to DIAGNOSTICS_DIR/FILE. A failure is
# written to the file too and never stops the collection.
# Usage: dump FILE COMMAND...
dump() {
  local file="${DIAGNOSTICS_DIR}/$1"
  shift
  "$@" >"${file}" 2>&1 || true
}

save_diagnostics() {
  local namespace deployment
  mkdir -p "${DIAGNOSTICS_DIR}"
  log "saving diagnostics to ${DIAGNOSTICS_DIR}"
  dump nodes-and-pods.txt kube get nodes,pods -A -o wide
  dump events.txt kube get events -A --sort-by=.lastTimestamp
  dump sveltos-clusters.yaml kube get "${SVELTOSCLUSTER_RESOURCE}" -A -o yaml
  dump sveltos-events.yaml kube get eventsources.lib.projectsveltos.io,eventtriggers.lib.projectsveltos.io -o yaml
  dump sveltos-eventreports.yaml kube get "${EVENTREPORT_RESOURCE}" -A -o yaml
  dump sveltos-clusterprofiles.yaml kube get "${CLUSTERPROFILE_RESOURCE}" -o yaml
  dump sveltos-clustersummaries.yaml kube get "${CLUSTERSUMMARY_RESOURCE}" -A -o yaml
  dump demo-objects.yaml kube -n "${DEMO_NAMESPACE}" get \
    "${RELEASE_RESOURCE},${RCP_RESOURCE},${RCF_RESOURCE},deployments,services,configmaps" -o yaml
  dump platform-configmaps.yaml kube -n "${PLATFORM_NAMESPACE}" get configmaps -o yaml
  # Logs of every Deployment of Sveltos (its agent included) and of the demo.
  while read -r namespace deployment; do
    case "${namespace}/${deployment}" in
      "${SVELTOS_NAMESPACE}"/* | "${DEMO_NAMESPACE}"/* | */sveltos-agent*)
        dump "logs-${namespace}-${deployment}.txt" \
          kube -n "${namespace}" logs "deployment/${deployment}" --all-containers=true --tail=500
        ;;
    esac
  done < <(kube get deployments -A \
    -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
}

on_exit() {
  local code=$?
  trap - EXIT
  save_diagnostics
  if cluster_present; then
    kind delete cluster --name "${KIND_CLUSTER_NAME}" || log "could not delete kind cluster ${KIND_CLUSTER_NAME}"
  fi
  rm -rf "${KUBE_DIR}"
  if ((code == 0)); then
    log "every step passed on the throwaway cluster"
  else
    log "the run stopped in ${current_step} with exit code ${code}; see ${DIAGNOSTICS_DIR}"
  fi
  exit "${code}"
}
trap on_exit EXIT

for current_step in "${STEPS[@]}"; do
  started=${SECONDS}
  log ">>> ${current_step}"
  "${SCRIPT_DIR}/${current_step}.sh"
  log "<<< ${current_step} passed in $((SECONDS - started))s"
done
current_step=done
