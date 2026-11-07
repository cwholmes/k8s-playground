#!/usr/bin/env bash
# Remove a standalone edge kind cluster deployed by the wireguard profile and deregister its peer
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WIREGUARD_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${WIREGUARD_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kind kubectl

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

# Best-effort deregistration of the edge peer from the main cluster WireGuard Hub API
GATEWAY_HTTP_PORT="${GATEWAY_HTTP_PORT:-8080}"
curl -fsS -X DELETE \
  -H "Host: wg-tunnel.127.0.0.1.nip.io" \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/peers?name=${EDGE_CLUSTER_NAME}" >/dev/null 2>&1 || true

log_info "Deleting standalone edge kind cluster '${EDGE_CLUSTER_NAME}'..."
kind delete cluster --name "${EDGE_CLUSTER_NAME}"
kubectl config use-context "$(kube_context)" >/dev/null 2>&1 || true
log_ok "Standalone edge kind cluster '${EDGE_CLUSTER_NAME}' removed."
