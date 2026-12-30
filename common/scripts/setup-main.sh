#!/usr/bin/env bash
# Deploy the main Kubernetes cluster and common cloud platform components
# (Istio Gateway API, OpenBao, Grafana LGTM, and Central OpenTelemetry Collector)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${COMMON_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

PROVIDER="$(cluster_provider)"
if [[ "${PROVIDER}" == "lima" ]]; then
  require_tools limactl kubectl helm jq yq
else
  require_tools kind kubectl helm jq yq
fi

RUNTIME="$(detect_container_runtime)"
log_info "Using cluster provider: ${PROVIDER} (container image build runtime: ${RUNTIME})"

CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"
K8S_NODE_IMAGE="${K8S_NODE_IMAGE:-kindest/node:v1.31.2}"
GATEWAY_API_VERSION="${GATEWAY_API_VERSION:-v1.2.0}"
ISTIO_VERSION="${ISTIO_VERSION:-1.23.3}"
OPENBAO_CHART_VERSION="${OPENBAO_CHART_VERSION:-0.10.0}"
OTEL_COLLECTOR_CHART_VERSION="${OTEL_COLLECTOR_CHART_VERSION:-0.110.0}"

# ------------------------------------------------------------------------------
# 1. Create the Main Cluster (Lima VM or Kind)
# ------------------------------------------------------------------------------
if [[ "${PROVIDER}" == "lima" ]]; then
  LIMA_MAIN_TEMPLATE="${LIMA_MAIN_TEMPLATE:-${REPO_ROOT}/kubevirt-gpu/configs/lima-main.yaml}"
  if lima_vm_exists "${CLUSTER_NAME}"; then
    log_info "Lima VM '${CLUSTER_NAME}' already exists; ensuring it is started..."
    limactl start "${CLUSTER_NAME}" >/dev/null 2>&1 || true
  else
    log_info "Creating main Lima VM cluster '${CLUSTER_NAME}' using ${LIMA_MAIN_TEMPLATE}..."
    limactl start --tty=false --name "${CLUSTER_NAME}" "${LIMA_MAIN_TEMPLATE}"
  fi

  merge_lima_kubeconfig "${CLUSTER_NAME}" "$(kube_context)" "6443"
  kubectl config use-context "$(kube_context)" >/dev/null 2>&1 || true
  kctl wait --for=condition=Ready nodes --all --timeout=240s
  kctl label nodes --all "workload-tier=cloud" "ingress-ready=true" --overwrite
else
  if kind get clusters 2>/dev/null | grep -qx "${CLUSTER_NAME}"; then
    log_info "Kind cluster '${CLUSTER_NAME}' already exists; skipping creation."
  else
    log_info "Creating main kind cluster '${CLUSTER_NAME}' (${K8S_NODE_IMAGE})..."
    kind create cluster \
      --name "${CLUSTER_NAME}" \
      --image "${K8S_NODE_IMAGE}" \
      --config "${COMMON_DIR}/configs/kind-main.yaml"
  fi
fi

kctl cluster-info
kctl wait --for=condition=Ready nodes --all --timeout=120s
log_ok "Main cluster nodes are Ready."

# ------------------------------------------------------------------------------
# 2. Install Kubernetes Gateway API CRDs
# ------------------------------------------------------------------------------
log_info "Installing Kubernetes Gateway API CRDs (${GATEWAY_API_VERSION})..."
kctl apply -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/experimental-install.yaml"
log_ok "Gateway API CRDs installed."

# ------------------------------------------------------------------------------
# 3. Install Istio Control Plane & Kubernetes Gateway
# ------------------------------------------------------------------------------
log_info "Configuring common Helm repositories..."
helm repo add istio https://blob.istio.io/istio-release/charts --force-update
helm repo add openbao https://openbao.github.io/openbao-helm --force-update
helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts --force-update
helm repo update

log_info "Installing Istio base and istiod (${ISTIO_VERSION})..."
helm upgrade --install istio-base istio/base \
  --kube-context "$(kube_context)" \
  --namespace istio-system \
  --create-namespace \
  --version "${ISTIO_VERSION}" \
  --set defaultRevision=default \
  --wait

helm upgrade --install istiod istio/istiod \
  --kube-context "$(kube_context)" \
  --namespace istio-system \
  --version "${ISTIO_VERSION}" \
  -f "${COMMON_DIR}/configs/istiod-values.yaml" \
  --set pilot.nodeSelector.workload-tier="cloud" \
  --set pilot.env.PILOT_ENABLE_ALPHA_GATEWAY_API=true \
  --wait

log_info "Applying Kubernetes Gateway resource..."
kctl create namespace openbao --dry-run=client -o yaml | kctl apply -f -
kctl create namespace observability --dry-run=client -o yaml | kctl apply -f -
kctl apply -f "${COMMON_DIR}/manifests/gateway/gateway.yaml"

wait_for_pods "istio-ingress" "gateway.networking.k8s.io/gateway-name=main-gateway" "180s"

# Bind deterministic NodePorts to match kind's extraPortMappings (30080, 30317, 30318)
log_info "Binding Istio Gateway Service NodePorts to host port mappings..."
kctl patch service main-gateway-istio -n istio-ingress --type='json' -p='[
  {"op": "replace", "path": "/spec/ports/1/nodePort", "value": 30080},
  {"op": "replace", "path": "/spec/ports/2/nodePort", "value": 30317},
  {"op": "replace", "path": "/spec/ports/3/nodePort", "value": 30318}
]'
log_ok "Istio Kubernetes Gateway is active."

# ------------------------------------------------------------------------------
# 4. Install OpenBao
# ------------------------------------------------------------------------------
log_info "Installing OpenBao (${OPENBAO_CHART_VERSION}) in namespace 'openbao'..."
helm upgrade --install openbao openbao/openbao \
  --kube-context "$(kube_context)" \
  --namespace openbao \
  --create-namespace \
  --version "${OPENBAO_CHART_VERSION}" \
  -f "${COMMON_DIR}/configs/openbao-values.yaml" \
  --wait

wait_for_pods "openbao" "app.kubernetes.io/name=openbao" "180s"

# Seed a sample secret for edge workloads
kctl exec -n openbao openbao-0 -- sh -c \
  'BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN=root bao kv put secret/edge/config environment=edge-playground telemetry_interval=15s' \
  >/dev/null 2>&1 || true
log_ok "OpenBao installed and seeded with 'secret/edge/config'."

# ------------------------------------------------------------------------------
# 5. Deploy Grafana LGTM Stack (All-in-One)
# ------------------------------------------------------------------------------
log_info "Deploying Grafana LGTM stack in namespace 'observability'..."
kctl apply -f "${COMMON_DIR}/manifests/lgtm/otel-lgtm.yaml"
wait_for_pods "observability" "app.kubernetes.io/name=otel-lgtm" "240s"
log_ok "Grafana LGTM stack is Ready."

# ------------------------------------------------------------------------------
# 6. Install Central OpenTelemetry Collector
# ------------------------------------------------------------------------------
log_info "Installing OpenTelemetry Collector (${OTEL_COLLECTOR_CHART_VERSION}) in namespace 'observability'..."
helm upgrade --install otel-collector open-telemetry/opentelemetry-collector \
  --kube-context "$(kube_context)" \
  --namespace observability \
  --version "${OTEL_COLLECTOR_CHART_VERSION}" \
  -f "${COMMON_DIR}/configs/otel-collector-values.yaml" \
  --wait

wait_for_pods "observability" "app.kubernetes.io/name=opentelemetry-collector" "180s"
log_ok "OpenTelemetry Collector is Ready."

# ------------------------------------------------------------------------------
# 7. Build & Deploy Connectivity Tester Service (conn-tester-main)
# ------------------------------------------------------------------------------
log_info "Building and loading 'conn-tester:latest' image into main cluster nodes..."
build_conn_tester_image
ensure_conn_tester_image_loaded

log_info "Deploying main cluster connectivity tester ('conn-tester-main') in namespace 'default'..."
kctl apply -f "${COMMON_DIR}/manifests/conn-tester/conn-tester.yaml"
wait_for_pods "default" "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=main" "120s"
log_ok "Connectivity Tester ('conn-tester-main') is Ready."

# ------------------------------------------------------------------------------
# 8. Apply Gateway Routes (HTTPRoute & GRPCRoute)
# ------------------------------------------------------------------------------
log_info "Applying Gateway API routes for Grafana, OpenBao, OTel Collector, and Connectivity Tester..."
kctl apply -f "${COMMON_DIR}/manifests/gateway/routes.yaml"
log_ok "Common main cluster components and Gateway routes configured."
