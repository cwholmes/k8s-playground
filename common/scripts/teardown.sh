#!/usr/bin/env bash
# Tear down any remaining edge node containers and delete the main kind cluster
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${COMMON_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

PROVIDER="$(cluster_provider)"
CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"

if [[ "${PROVIDER}" == "lima" ]]; then
  require_tools limactl
  if lima_vm_exists "${CLUSTER_NAME}"; then
    log_info "Deleting main Lima VM cluster '${CLUSTER_NAME}'..."
    limactl delete -f "${CLUSTER_NAME}"
  fi
  remove_lima_kubeconfig "lima-${CLUSTER_NAME}"
  log_ok "Lima main VM cluster '${CLUSTER_NAME}' has been torn down."
  exit 0
fi

require_tools kind

RUNTIME="$(detect_container_runtime)"

log_info "Removing any remaining edge node containers for cluster '${CLUSTER_NAME}'..."
EDGE_CONTAINERS="$("${RUNTIME}" ps -a \
  --filter "label=io.x-k8s.kind.cluster=${CLUSTER_NAME}" \
  --filter "label=k8s-playground.io/edge-node=true" \
  --format '{{.Names}}' 2>/dev/null || true)"

if [[ -n "${EDGE_CONTAINERS}" ]]; then
  for container in ${EDGE_CONTAINERS}; do
    log_info "Removing edge node container '${container}'..."
    "${RUNTIME}" rm -f "${container}" >/dev/null
  done
fi

log_info "Deleting main kind cluster '${CLUSTER_NAME}'..."
kind delete cluster --name "${CLUSTER_NAME}"
log_ok "Cluster '${CLUSTER_NAME}' and all attached edge nodes have been torn down."
