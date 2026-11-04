#!/usr/bin/env bash
# Tear down any remaining edge node containers and delete the main kind cluster
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${COMMON_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kind

RUNTIME="$(detect_container_runtime)"
CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"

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
