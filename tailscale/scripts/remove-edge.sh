#!/usr/bin/env bash
# Remove a standalone edge kind cluster deployed by the tailscale profile and deregister its node from Headscale
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAILSCALE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${TAILSCALE_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kind kubectl jq

EDGE_CLUSTER_NAME="${NODE_NAME:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--name)
      EDGE_CLUSTER_NAME="$2"
      shift 2
      ;;
    *)
      if [[ -z "${EDGE_CLUSTER_NAME}" ]]; then
        EDGE_CLUSTER_NAME="$1"
      fi
      shift
      ;;
  esac
done

if [[ -z "${EDGE_CLUSTER_NAME}" ]]; then
  log_err "Usage: $0 --name <edge-cluster-name>"
  exit 1
fi

# Best-effort deregistration of the edge node from the main cluster Headscale control plane
if kctl get deployment -n tailscale headscale >/dev/null 2>&1; then
  NODE_IDS="$(kctl exec -n tailscale deployment/headscale -- headscale nodes list -o json 2>/dev/null \
    | jq -r --arg n "${EDGE_CLUSTER_NAME}" '. // [] | .[] | select(.given_name == $n or .name == $n) | .id' || true)"
  for node_id in ${NODE_IDS}; do
    log_info "Deregistering node '${EDGE_CLUSTER_NAME}' (id=${node_id}) from Headscale..."
    kctl exec -n tailscale deployment/headscale -- headscale nodes delete --identifier "${node_id}" --force >/dev/null 2>&1 || true
  done
fi

log_info "Deleting standalone edge kind cluster '${EDGE_CLUSTER_NAME}'..."
kind delete cluster --name "${EDGE_CLUSTER_NAME}"
kubectl config use-context "$(kube_context)" >/dev/null 2>&1 || true
log_ok "Standalone edge kind cluster '${EDGE_CLUSTER_NAME}' removed."
