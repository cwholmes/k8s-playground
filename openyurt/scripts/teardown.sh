#!/usr/bin/env bash
# Tear down all OpenYurt edge node containers for the main cluster
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENYURT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${OPENYURT_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

RUNTIME="$(detect_container_runtime)"
CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"

log_info "Removing any OpenYurt edge node containers for cluster '${CLUSTER_NAME}'..."
EDGE_CONTAINERS="$("${RUNTIME}" ps -a \
  --filter "label=io.x-k8s.kind.cluster=${CLUSTER_NAME}" \
  --filter "label=openyurt.io/edge-node=true" \
  --format '{{.Names}}' 2>/dev/null || true)"

if [[ -n "${EDGE_CONTAINERS}" ]]; then
  for container in ${EDGE_CONTAINERS}; do
    log_info "Removing OpenYurt edge node container '${container}'..."
    "${RUNTIME}" rm -f "${container}" >/dev/null
  done
fi
