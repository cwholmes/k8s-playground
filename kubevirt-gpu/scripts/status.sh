#!/usr/bin/env bash
# Display status of Lima VMs, Karmada fleet clusters, WireGuard Hub, VM Failover Router,
# edge node GPU capacities, and KubeVirt VirtualMachines.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROFILE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${PROFILE_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

export CLUSTER_PROVIDER="${CLUSTER_PROVIDER:-lima}"
require_tools limactl kubectl jq

KARMADA_KUBECONFIG="${KARMADA_KUBECONFIG:-${HOME}/.kube/karmada-apiserver.config}"
GATEWAY_HTTP_PORT="${GATEWAY_HTTP_PORT:-8080}"

echo ""
log_info "=== Lima VM Instances (Real VM Kubernetes Nodes) ==="
limactl list || true

echo ""
log_info "=== WireGuard Hub Status (k8s-main) ==="
curl -fsS -H "Host: wg-tunnel.127.0.0.1.nip.io" "http://127.0.0.1:${GATEWAY_HTTP_PORT}/status" | jq '{role, address, mode, peer_count: (.peers | length), peers: [.peers[] | {name, tunnel_ip, endpoint, allowed_ips}]}' 2>/dev/null || log_warn "WireGuard Hub API not reachable."

echo ""
log_info "=== Control-Plane VM Failover Router Status ==="
curl -fsS -H "Host: gpu-router.127.0.0.1.nip.io" "http://127.0.0.1:${GATEWAY_HTTP_PORT}/status" | jq . 2>/dev/null || log_warn "VM Failover Router API not reachable."

echo ""
log_info "=== Control-Plane Service Endpoints (default/gpu-vm-edge) ==="
kctl get endpoints gpu-vm-edge -n default -o wide 2>/dev/null || true

if [[ -f "${KARMADA_KUBECONFIG}" ]]; then
  echo ""
  log_info "=== Karmada Member Edge Clusters & GPU VM Bindings ==="
  kubectl --kubeconfig="${KARMADA_KUBECONFIG}" get clusters -o wide 2>/dev/null || true
  kubectl --kubeconfig="${KARMADA_KUBECONFIG}" get propagationpolicies,resourcebindings -n default 2>/dev/null || true
fi

for edge_vm in $(limactl list -q 2>/dev/null | grep -E '^k8s-edge-' | grep -vE -- '-worker-[0-9]+$' || true); do
  ctx="lima-${edge_vm}"
  echo ""
  log_info "=== Edge Cluster '${edge_vm}' (GPU Capacity & KubeVirt VMs) ==="
  kubectl --context "${ctx}" get nodes \
    -o custom-columns="NAME:.metadata.name,STATUS:.status.conditions[?(@.type=='Ready')].status,POOL:.metadata.labels.k8s-playground\.io/edge-pool,GPU_CAP:.status.capacity.nvidia\.com/gpu,GPU_ALLOC:.status.allocatable.nvidia\.com/gpu" \
    2>/dev/null || log_warn "Edge cluster '${edge_vm}' is currently unreachable/offline."
  kubectl --context "${ctx}" get vm,vmi,pods -n default -o wide 2>/dev/null || true
done
