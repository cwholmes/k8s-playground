#!/usr/bin/env bash
# Tear down all standalone edge kind clusters created by the istio-tunnel profile
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ISTIO_TUNNEL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${ISTIO_TUNNEL_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kind

MAIN_CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"

EDGE_CLUSTERS="$(kind get clusters 2>/dev/null | grep -vx "${MAIN_CLUSTER_NAME}" || true)"
if [[ -n "${EDGE_CLUSTERS}" ]]; then
  for cluster in ${EDGE_CLUSTERS}; do
    log_info "Deleting standalone edge kind cluster '${cluster}'..."
    kind delete cluster --name "${cluster}"
  done
fi
