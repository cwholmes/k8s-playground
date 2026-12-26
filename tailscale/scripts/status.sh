#!/usr/bin/env bash
# Display the status of the Headscale control plane, Tailscale Hub, and all standalone edge kind clusters (tailscale profile)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAILSCALE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${TAILSCALE_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kind kubectl

MAIN_CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"

echo ""
log_info "=== Main Cluster Headscale Control Plane & Tailscale Hub (namespace: tailscale) ==="
kctl get pods,svc -n tailscale -o wide || true

echo ""
log_info "=== Headscale Registered Nodes & Approved Subnet Routes ==="
kctl exec -n tailscale deployment/headscale -- headscale nodes list || true
echo ""
kctl exec -n tailscale deployment/headscale -- headscale nodes list-routes || true

echo ""
log_info "=== Tailscale Hub Mesh Status (k8s-main) ==="
kctl exec -n tailscale deployment/tailscale-hub -- tailscale status || true

EDGE_CLUSTERS="$(kind get clusters 2>/dev/null | grep -vx "${MAIN_CLUSTER_NAME}" || true)"
if [[ -z "${EDGE_CLUSTERS}" ]]; then
  echo ""
  log_warn "No standalone edge kind clusters currently exist. Run 'mise run add-edge -- --profile tailscale' to create one."
  exit 0
fi

for cluster in ${EDGE_CLUSTERS}; do
  echo ""
  log_info "=== Standalone Edge Kind Cluster: ${cluster} (context: kind-${cluster}) ==="
  kubectl --context "kind-${cluster}" get nodes -o wide -L workload-tier,k8s-playground.io/edge-pool || true
  kubectl --context "kind-${cluster}" get pods -n tailscale -o wide || true
  kubectl --context "kind-${cluster}" exec -n tailscale deployment/tailscale-spoke -- tailscale status || true
  kubectl --context "kind-${cluster}" get pods -n observability -o wide || true
  kubectl --context "kind-${cluster}" get pods,svc -n default -l "app.kubernetes.io/name=conn-tester" -o wide || true
done
