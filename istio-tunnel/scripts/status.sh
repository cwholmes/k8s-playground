#!/usr/bin/env bash
# Display the status of the Cloud Tunnel Server and all standalone edge kind clusters (istio-tunnel profile)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ISTIO_TUNNEL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${ISTIO_TUNNEL_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kind kubectl

MAIN_CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"

echo ""
log_info "=== Main Cluster Cloud Tunnel Server (namespace: edge-tunnel) ==="
kctl get pods,svc -n edge-tunnel -o wide || true

EDGE_CLUSTERS="$(kind get clusters 2>/dev/null | grep -vx "${MAIN_CLUSTER_NAME}" || true)"
if [[ -z "${EDGE_CLUSTERS}" ]]; then
  echo ""
  log_warn "No standalone edge kind clusters currently exist. Run 'mise run add-edge -- --profile istio-tunnel' to create one."
  exit 0
fi

for cluster in ${EDGE_CLUSTERS}; do
  echo ""
  log_info "=== Standalone Edge Kind Cluster: ${cluster} (context: kind-${cluster}) ==="
  kubectl --context "kind-${cluster}" get nodes -o wide -L workload-tier,k8s-playground.io/edge-pool || true
  kubectl --context "kind-${cluster}" get gateway,httproute -A || true
  kubectl --context "kind-${cluster}" get pods -n istio-system -o wide || true
  kubectl --context "kind-${cluster}" get pods -n istio-ingress -o wide || true
  kubectl --context "kind-${cluster}" get pods -n edge-tunnel -o wide || true
  kubectl --context "kind-${cluster}" get pods -n observability -o wide || true
  kubectl --context "kind-${cluster}" get pods,svc -n default -l "app.kubernetes.io/name=conn-tester" -o wide || true
done
