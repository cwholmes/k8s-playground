#!/usr/bin/env bash
# Deploy the KubeVirt GPU Edge Control Plane on the main Lima VM cluster (k8s-main):
#   1. WireGuard L3 Hub (wg-tunnel-hub)
#   2. Control-Plane VM Failover Router (vm-failover-router) + Istio Gateway routes & DestinationRule
#   3. Karmada Multi-Cluster Control Plane (with KubeVirt VirtualMachine CRD registered)
#   4. Hub Failover Metrics Scraper & Grafana GPU/VM/Edge Fleet Dashboard
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROFILE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${PROFILE_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

export CLUSTER_PROVIDER="${CLUSTER_PROVIDER:-lima}"
require_tools limactl kubectl helm jq

MAIN_CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"
KUBEVIRT_VERSION="${KUBEVIRT_VERSION:-v1.4.0}"
KARMADA_VERSION="${KARMADA_VERSION:-1.12.2}"
KARMADA_KUBECONFIG="${KARMADA_KUBECONFIG:-${HOME}/.kube/karmada-apiserver.config}"
GATEWAY_HTTP_PORT="${GATEWAY_HTTP_PORT:-8080}"

if ! lima_vm_exists "${MAIN_CLUSTER_NAME}"; then
  log_err "Main Lima VM '${MAIN_CLUSTER_NAME}' does not exist."
  log_err "Run 'mise run setup-main -- --profile kubevirt-gpu' first."
  exit 1
fi

# ------------------------------------------------------------------------------
# 1. Build & Load Custom Images into the Main Lima VM
# ------------------------------------------------------------------------------
ensure_wg_tunnel_image_loaded "${MAIN_CLUSTER_NAME}"
ensure_mock_gpu_plugin_image_loaded "${MAIN_CLUSTER_NAME}"

# ------------------------------------------------------------------------------
# 2. Deploy WireGuard Hub, VM Failover Router & Istio Gateway Routes
# ------------------------------------------------------------------------------
log_info "Deploying WireGuard L3 Hub, VM Failover Router, and Istio Gateway routes on '${MAIN_CLUSTER_NAME}'..."
kctl apply -f "${PROFILE_DIR}/manifests/cloud-hub-network.yaml"
kctl apply -f "${PROFILE_DIR}/manifests/hub-otel-scraper.yaml"

kctl rollout restart deployment/wg-tunnel-hub -n wg-tunnel >/dev/null 2>&1 || true
kctl rollout restart deployment/vm-failover-router -n kubevirt-hub >/dev/null 2>&1 || true

wait_for_pods "wg-tunnel" "app.kubernetes.io/name=wg-tunnel,app.kubernetes.io/component=hub" "180s"
wait_for_pods "kubevirt-hub" "app.kubernetes.io/name=vm-failover-router" "180s"
wait_for_pods "observability" "app.kubernetes.io/name=hub-failover-metrics-scraper" "180s"
log_ok "WireGuard L3 Hub and VM Failover Router are Ready."

# ------------------------------------------------------------------------------
# 3. Install Karmada Multi-Cluster Control Plane on k8s-main
# ------------------------------------------------------------------------------
log_info "Installing Karmada multi-cluster control plane (chart v${KARMADA_VERSION}) in namespace 'karmada-system'..."
helm repo add karmada-charts https://raw.githubusercontent.com/karmada-io/karmada/master/charts --force-update
helm repo update

helm upgrade --install karmada karmada-charts/karmada \
  --kube-context "$(kube_context)" \
  --namespace karmada-system \
  --create-namespace \
  --version "${KARMADA_VERSION}" \
  --set installMode=host \
  --set apiServer.serviceType=NodePort \
  --set apiServer.nodePort=32443 \
  --set apiServer.hostNetwork=false \
  --set etcd.mode=internal \
  --set etcd.internal.replicaCount=1 \
  --set apiServer.replicaCount=1 \
  --set controllerManager.replicaCount=1 \
  --set scheduler.replicaCount=1 \
  --set webhook.replicaCount=1 \
  --timeout 10m \
  --wait

# Extract Karmada control-plane kubeconfig for managing multi-cluster GPU VMs
log_info "Extracting Karmada control-plane kubeconfig to ${KARMADA_KUBECONFIG}..."
mkdir -p "$(dirname "${KARMADA_KUBECONFIG}")"
if kctl get secret -n karmada-system karmada-kubeconfig >/dev/null 2>&1; then
  MAIN_VM_IP="$(lima_vm_ip "${MAIN_CLUSTER_NAME}")"
  kctl get secret -n karmada-system karmada-kubeconfig -o jsonpath='{.data.kubeconfig}' \
    | base64 -d \
    | sed -E "s|server: https://[^:]+:[0-9]+|server: https://${MAIN_VM_IP}:32443|g" \
    > "${KARMADA_KUBECONFIG}"
  chmod 600 "${KARMADA_KUBECONFIG}"

  # Register KubeVirt CRDs inside Karmada API server so VirtualMachine resources can be propagated & failed over
  log_info "Registering KubeVirt VirtualMachine CRDs (${KUBEVIRT_VERSION}) inside Karmada API server..."
  kubectl --kubeconfig="${KARMADA_KUBECONFIG}" apply --server-side -f \
    "https://github.com/kubevirt/kubevirt/releases/download/${KUBEVIRT_VERSION}/kubevirt-operator.yaml" \
    >/dev/null 2>&1 || true
  log_ok "Karmada control plane is Ready (kubeconfig: ${KARMADA_KUBECONFIG})."
else
  log_warn "Secret karmada-system/karmada-kubeconfig not found yet; verify Karmada chart output."
fi

# ------------------------------------------------------------------------------
# 4. Provision Grafana Dashboard for Edge Clusters, GPUs & KubeVirt VMs
# ------------------------------------------------------------------------------
log_info "Importing 'KubeVirt GPU Edge Fleet' dashboard into Grafana LGTM..."
if curl -fsS -X POST \
  -H "Host: grafana.127.0.0.1.nip.io" \
  -H "Content-Type: application/json" \
  -d @"${PROFILE_DIR}/manifests/grafana-dashboard.json" \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/api/dashboards/db" >/dev/null 2>&1; then
  log_ok "Grafana dashboard imported (http://grafana.127.0.0.1.nip.io:${GATEWAY_HTTP_PORT}/d/kubevirt-gpu-edge-fleet)."
else
  log_warn "Could not auto-import Grafana dashboard (Grafana may still be warming up)."
fi

log_ok "Main VM control-plane cluster '${MAIN_CLUSTER_NAME}' configured for the 'kubevirt-gpu' profile."
