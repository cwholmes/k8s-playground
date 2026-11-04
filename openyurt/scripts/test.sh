#!/usr/bin/env bash
# Run OpenYurt-specific end-to-end checks (NodePools, edge nodes, and YurtAppSet workload deployment)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENYURT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${OPENYURT_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kubectl

log_info "Checking OpenYurt cluster nodes and NodePools..."
kctl get nodes -L openyurt.io/is-edge-worker,apps.openyurt.io/desired-nodepool
kctl get nodepools

EDGE_COUNT="$(kctl get nodes -l openyurt.io/is-edge-worker=true --no-headers 2>/dev/null | wc -l | tr -d ' ')"
if [[ "${EDGE_COUNT}" -eq 0 ]]; then
  log_warn "No OpenYurt edge nodes currently joined. Run 'mise run add-edge -- --profile openyurt' to add an OpenYurt edge node."
else
  log_ok "Found ${EDGE_COUNT} OpenYurt edge node(s)."
  log_info "Deploying sample OpenYurt YurtAppSet workload to 'edge-pool'..."
  kctl apply -f "${OPENYURT_DIR}/manifests/samples/edge-workload.yaml"
  wait_for_pods "default" "app=edge-sensor-simulator" "120s"
  log_ok "Sample edge workload is running on OpenYurt edge node(s)."
fi
