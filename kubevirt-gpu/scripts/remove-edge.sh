#!/usr/bin/env bash
# Deregister and delete a real VM edge cluster (Lima VM + optional workers)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROFILE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${PROFILE_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

export CLUSTER_PROVIDER="${CLUSTER_PROVIDER:-lima}"
require_tools limactl kubectl

KARMADA_KUBECONFIG="${KARMADA_KUBECONFIG:-${HOME}/.kube/karmada-apiserver.config}"
GATEWAY_HTTP_PORT="${GATEWAY_HTTP_PORT:-8080}"
EDGE_CLUSTER_NAME=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--name)
      EDGE_CLUSTER_NAME="$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done

if [[ -z "${EDGE_CLUSTER_NAME}" ]]; then
  log_err "Usage: $0 --name <edge-cluster-name>"
  exit 1
fi

log_info "Deregistering '${EDGE_CLUSTER_NAME}' from vm-failover-router, Karmada, and WireGuard Hub..."
curl -fsS -X DELETE \
  -H "Host: gpu-router.127.0.0.1.nip.io" \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/targets?cluster=${EDGE_CLUSTER_NAME}" >/dev/null 2>&1 || true

curl -fsS -X DELETE \
  -H "Host: wg-tunnel.127.0.0.1.nip.io" \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/peers?name=${EDGE_CLUSTER_NAME}" >/dev/null 2>&1 || true

if [[ -f "${KARMADA_KUBECONFIG}" ]]; then
  kubectl --kubeconfig="${KARMADA_KUBECONFIG}" delete cluster "${EDGE_CLUSTER_NAME}" --ignore-not-found >/dev/null 2>&1 || true
  kubectl --kubeconfig="${KARMADA_KUBECONFIG}" delete secret -n karmada-cluster "${EDGE_CLUSTER_NAME}" --ignore-not-found >/dev/null 2>&1 || true
fi

for vm in $(limactl list -q 2>/dev/null | grep -E "^${EDGE_CLUSTER_NAME}(-worker-[0-9]+)?$" || true); do
  log_info "Deleting Lima VM '${vm}'..."
  limactl delete -f "${vm}"
done

remove_lima_kubeconfig "lima-${EDGE_CLUSTER_NAME}"
log_ok "Edge VM cluster '${EDGE_CLUSTER_NAME}' removed."
