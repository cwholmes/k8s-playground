#!/usr/bin/env bash
# Display the status of the WireGuard L3 Tunnel Hub and all standalone edge kind clusters (wireguard profile)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WIREGUARD_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${WIREGUARD_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kind kubectl jq

MAIN_CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"
GATEWAY_HTTP_PORT="${GATEWAY_HTTP_PORT:-8080}"

echo ""
log_info "=== Main Cluster WireGuard L3 Tunnel Hub (namespace: wg-tunnel) ==="
kctl get pods,svc -n wg-tunnel -o wide || true

echo ""
log_info "=== WireGuard Hub Live Tunnel & Route Status (wg-tunnel.127.0.0.1.nip.io) ==="
curl -fsS -H "Host: wg-tunnel.127.0.0.1.nip.io" "http://127.0.0.1:${GATEWAY_HTTP_PORT}/status" | jq . || true

EDGE_CLUSTERS="$(kind get clusters 2>/dev/null | grep -vx "${MAIN_CLUSTER_NAME}" || true)"
if [[ -z "${EDGE_CLUSTERS}" ]]; then
  echo ""
  log_warn "No standalone edge kind clusters currently exist. Run 'mise run add-edge -- --profile wireguard' to create one."
  exit 0
fi

for cluster in ${EDGE_CLUSTERS}; do
  echo ""
  log_info "=== Standalone Edge Kind Cluster: ${cluster} (context: kind-${cluster}) ==="
  kubectl --context "kind-${cluster}" get nodes -o wide -L workload-tier,k8s-playground.io/edge-pool || true
  kubectl --context "kind-${cluster}" get pods,svc -n wg-tunnel -o wide || true
  kubectl --context "kind-${cluster}" get pods -n observability -o wide || true
  kubectl --context "kind-${cluster}" get pods,svc -n default -l "app.kubernetes.io/name=conn-tester" -o wide || true
done
