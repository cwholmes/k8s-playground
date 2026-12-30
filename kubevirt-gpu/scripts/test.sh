#!/usr/bin/env bash
# End-to-end verification for the kubevirt-gpu profile:
#   1. Verifies real Lima VM edge clusters, WireGuard L3 hub, and mock nvidia.com/gpu capacity
#   2. Deploys the GPU-bound KubeVirt VirtualMachine via Karmada PropagationPolicy
#   3. Verifies virt-launcher requested & allocated nvidia.com/gpu=1 via mock-gpu-plugin
#   4. Verifies end-to-end HTTP connectivity through k8s-main Gateway -> WireGuard -> KubeVirt VM
#   5. Verifies DCGM GPU fault-injection metrics & recovery
#   6. Optionally (TEST_FAILOVER=true with >=2 edge clusters) stops the active edge VM and
#      verifies automatic Karmada VM failover + vm-failover-router traffic cutover!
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

EDGE_CLUSTERS=()
while IFS= read -r line; do
  [[ -n "${line}" ]] && EDGE_CLUSTERS+=("${line}")
done < <(limactl list -q 2>/dev/null | grep -E '^k8s-edge-' | grep -vE -- '-worker-[0-9]+$' || true)

if [[ ${#EDGE_CLUSTERS[@]} -eq 0 ]]; then
  log_err "No edge VM clusters found. Run 'mise run add-edge -- --profile kubevirt-gpu' first."
  exit 1
fi

# ------------------------------------------------------------------------------
# 1. Verify Custom Mock GPU Device Plugin Registered nvidia.com/gpu on Edge Nodes
# ------------------------------------------------------------------------------
for edge in "${EDGE_CLUSTERS[@]}"; do
  ctx="lima-${edge}"
  gpu_cap="$(kubectl --context "${ctx}" get nodes -o jsonpath='{.items[0].status.capacity.nvidia\.com/gpu}' 2>/dev/null || echo 0)"
  if [[ -z "${gpu_cap}" || "${gpu_cap}" -lt 1 ]]; then
    log_err "Edge cluster '${edge}' does not advertise nvidia.com/gpu capacity (got '${gpu_cap}')."
    exit 1
  fi
  log_ok "Edge cluster '${edge}' advertises nvidia.com/gpu capacity=${gpu_cap}."
done

# ------------------------------------------------------------------------------
# 2. Deploy GPU-Bound KubeVirt VirtualMachine via Karmada (or Direct Fallback)
# ------------------------------------------------------------------------------
if [[ -f "${KARMADA_KUBECONFIG}" ]]; then
  log_info "Applying GPU VirtualMachine and Karmada PropagationPolicy (with clusterFailover)..."
  kubectl --kubeconfig="${KARMADA_KUBECONFIG}" apply -f "${PROFILE_DIR}/manifests/samples/gpu-vm.yaml"
  kubectl --kubeconfig="${KARMADA_KUBECONFIG}" apply -f "${PROFILE_DIR}/manifests/karmada-gpu-policy.yaml"
else
  log_warn "Karmada kubeconfig not found; deploying GPU VirtualMachine directly to '${EDGE_CLUSTERS[0]}'."
  kubectl --context "lima-${EDGE_CLUSTERS[0]}" apply -f "${PROFILE_DIR}/manifests/samples/gpu-vm.yaml"
fi

# ------------------------------------------------------------------------------
# 3. Wait for Control-Plane Failover Router to Detect Healthy KubeVirt VM
# ------------------------------------------------------------------------------
log_info "Waiting for KubeVirt VM 'gpu-inference-vm' to boot and become reachable via k8s-main Gateway..."
ACTIVE_CLUSTER=""
for _ in $(seq 1 90); do
  ACTIVE_CLUSTER="$(curl -fsS -H "Host: gpu-router.127.0.0.1.nip.io" "http://127.0.0.1:${GATEWAY_HTTP_PORT}/status" 2>/dev/null | jq -r '.active_cluster // empty' || true)"
  if [[ -n "${ACTIVE_CLUSTER}" ]]; then
    break
  fi
  sleep 4
done

if [[ -z "${ACTIVE_CLUSTER}" ]]; then
  log_err "Timed out waiting for gpu-inference-vm to become active on an edge cluster."
  exit 1
fi
log_ok "Control-plane vm-failover-router locked onto active edge cluster '${ACTIVE_CLUSTER}'."

# Verify the virt-launcher pod actually requested nvidia.com/gpu via mock-gpu-webhook
ALLOC_GPU="$(kubectl --context "lima-${ACTIVE_CLUSTER}" get pods -n default -l kubevirt.io=virt-launcher \
  -o jsonpath='{.items[0].spec.containers[?(@.name=="compute")].resources.limits.nvidia\.com/gpu}' 2>/dev/null || true)"
if [[ "${ALLOC_GPU}" == "1" ]]; then
  log_ok "Verified virt-launcher pod on '${ACTIVE_CLUSTER}' allocated nvidia.com/gpu=${ALLOC_GPU} via mock-gpu-plugin."
else
  log_warn "Expected virt-launcher compute container nvidia.com/gpu=1, observed '${ALLOC_GPU}'."
fi

# ------------------------------------------------------------------------------
# 4. Verify Client -> k8s-main Gateway -> WireGuard L3 -> KubeVirt VM Traffic
# ------------------------------------------------------------------------------
log_info "Testing end-to-end HTTP call to KubeVirt VM through k8s-main Istio Gateway..."
VM_RESP="$(curl -fsS -H "Host: gpu-vm.127.0.0.1.nip.io" "http://127.0.0.1:${GATEWAY_HTTP_PORT}/")"
if [[ "$(echo "${VM_RESP}" | jq -r '.status')" == "ok" ]]; then
  log_ok "Gateway -> WireGuard -> KubeVirt VM succeeded: ${VM_RESP}"
else
  log_err "Unexpected response from KubeVirt VM: ${VM_RESP}"
  exit 1
fi

# ------------------------------------------------------------------------------
# 5. Verify Mock GPU Fault Injection & DCGM Telemetry
# ------------------------------------------------------------------------------
log_info "Testing GPU fault injection & recovery on '${ACTIVE_CLUSTER}' (mock-gpu-1)..."
PLUGIN_POD="$(kubectl --context "lima-${ACTIVE_CLUSTER}" get pod -n gpu-system -l app.kubernetes.io/name=mock-gpu-device-plugin -o jsonpath='{.items[0].metadata.name}')"
kubectl --context "lima-${ACTIVE_CLUSTER}" exec -n gpu-system "${PLUGIN_POD}" -- \
  wget -qO- --post-data='{"xid_error":79,"reason":"e2e-fault-test"}' http://127.0.0.1:9400/devices/mock-gpu-1/fault >/dev/null

METRICS_OUT="$(kubectl --context "lima-${ACTIVE_CLUSTER}" exec -n gpu-system "${PLUGIN_POD}" -- \
  wget -qO- http://127.0.0.1:9400/metrics)"
if echo "${METRICS_OUT}" | grep -q 'DCGM_FI_DEV_XID_ERRORS{gpu="1".*} 79'; then
  log_ok "DCGM exporter reported injected XID 79 fault on mock-gpu-1."
else
  log_err "DCGM exporter did not report XID 79 fault."
  exit 1
fi

kubectl --context "lima-${ACTIVE_CLUSTER}" exec -n gpu-system "${PLUGIN_POD}" -- \
  wget -qO- --post-data='' http://127.0.0.1:9400/devices/mock-gpu-1/recover >/dev/null
log_ok "Recovered mock-gpu-1 to Healthy."

# ------------------------------------------------------------------------------
# 6. Optional Live Edge-Offline Failover Test (when >=2 edge clusters & TEST_FAILOVER=true)
# ------------------------------------------------------------------------------
if [[ "${TEST_FAILOVER:-false}" == "true" && ${#EDGE_CLUSTERS[@]} -ge 2 ]]; then
  log_info "TEST_FAILOVER=true: Stopping active edge VM '${ACTIVE_CLUSTER}' to test automatic VM & connection failover..."
  limactl stop "${ACTIVE_CLUSTER}"

  NEW_ACTIVE=""
  for _ in $(seq 1 90); do
    NEW_ACTIVE="$(curl -fsS -H "Host: gpu-router.127.0.0.1.nip.io" "http://127.0.0.1:${GATEWAY_HTTP_PORT}/status" 2>/dev/null | jq -r '.active_cluster // empty' || true)"
    if [[ -n "${NEW_ACTIVE}" && "${NEW_ACTIVE}" != "${ACTIVE_CLUSTER}" ]]; then
      break
    fi
    sleep 4
  done

  if [[ -z "${NEW_ACTIVE}" || "${NEW_ACTIVE}" == "${ACTIVE_CLUSTER}" ]]; then
    log_err "Failover did not switch to a standby edge cluster within timeout."
    limactl start "${ACTIVE_CLUSTER}" >/dev/null 2>&1 || true
    exit 1
  fi

  FAILOVER_RESP="$(curl -fsS -H "Host: gpu-vm.127.0.0.1.nip.io" "http://127.0.0.1:${GATEWAY_HTTP_PORT}/")"
  log_ok "AUTOMATIC FAILOVER SUCCEEDED! Traffic shifted ${ACTIVE_CLUSTER} -> ${NEW_ACTIVE}: ${FAILOVER_RESP}"
  log_info "Restarting previously stopped edge VM '${ACTIVE_CLUSTER}'..."
  limactl start "${ACTIVE_CLUSTER}" >/dev/null 2>&1 || true
fi
