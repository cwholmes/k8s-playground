#!/usr/bin/env bash
# Provision a standalone edge kind cluster and link it to the main cloud cluster via Skupper VAN
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKUPPER_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${SKUPPER_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kind kubectl jq

RUNTIME="$(detect_container_runtime)"
MAIN_CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"
K8S_NODE_IMAGE="${K8S_NODE_IMAGE:-kindest/node:v1.31.2}"

EDGE_CLUSTER_NAME="${NODE_NAME:-}"
NODE_POOL="${NODE_POOL:-${DEFAULT_EDGE_POOL:-edge-pool}}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--name)
      EDGE_CLUSTER_NAME="$2"
      shift 2
      ;;
    -p|--pool)
      NODE_POOL="$2"
      shift 2
      ;;
    --autonomy)
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--name <edge-cluster-name>] [--pool <edge-pool>]"
      exit 0
      ;;
    *)
      shift
      ;;
  esac
done

MAIN_CONTROL_PLANE="${MAIN_CLUSTER_NAME}-control-plane"
if ! "${RUNTIME}" inspect "${MAIN_CONTROL_PLANE}" >/dev/null 2>&1; then
  log_err "Main cluster control-plane container '${MAIN_CONTROL_PLANE}' is not running."
  log_err "Run 'mise run setup-main -- --profile skupper' first."
  exit 1
fi

# Ensure Skupper is initialized on the main cluster
if ! kctl get secret skupper-edge-token -n default >/dev/null 2>&1; then
  "${SKUPPER_DIR}/scripts/setup-main.sh"
fi

# Auto-generate an edge cluster name if not provided (k8s-edge-1, k8s-edge-2, ...)
if [[ -z "${EDGE_CLUSTER_NAME}" ]]; then
  idx=1
  while kind get clusters 2>/dev/null | grep -qx "k8s-edge-${idx}"; do
    idx=$((idx + 1))
  done
  EDGE_CLUSTER_NAME="k8s-edge-${idx}"
fi

EDGE_CONTEXT="kind-${EDGE_CLUSTER_NAME}"
ekctl() {
  kubectl --context "${EDGE_CONTEXT}" "$@"
}

MAIN_CONTROL_PLANE_IP="$("${RUNTIME}" inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${MAIN_CONTROL_PLANE}")"
log_info "Provisioning standalone Skupper edge kind cluster '${EDGE_CLUSTER_NAME}' (Pool: ${NODE_POOL}, Main Cloud IP: ${MAIN_CONTROL_PLANE_IP})..."

# ------------------------------------------------------------------------------
# 1. Create the Standalone Edge Kind Cluster
# ------------------------------------------------------------------------------
if kind get clusters 2>/dev/null | grep -qx "${EDGE_CLUSTER_NAME}"; then
  log_info "Edge kind cluster '${EDGE_CLUSTER_NAME}' already exists; reusing existing cluster."
else
  log_info "Creating standalone edge kind cluster '${EDGE_CLUSTER_NAME}' (${K8S_NODE_IMAGE})..."
  kind create cluster \
    --name "${EDGE_CLUSTER_NAME}" \
    --image "${K8S_NODE_IMAGE}" \
    --config "${SKUPPER_DIR}/configs/kind-edge.yaml"
fi

# Restore default kubectl context back to the main cluster
kubectl config use-context "$(kube_context)" >/dev/null 2>&1 || true

ekctl wait --for=condition=Ready nodes --all --timeout=120s
ekctl label nodes --all \
  "workload-tier=edge" \
  "k8s-playground.io/edge-profile=skupper" \
  "k8s-playground.io/edge-pool=${NODE_POOL}" \
  --overwrite

# Pre-load conn-tester:latest into the edge cluster node(s)
if ! "${RUNTIME}" image inspect "${CONN_TESTER_IMAGE:-conn-tester:latest}" >/dev/null 2>&1; then
  build_conn_tester_image
fi
for edge_node in $("${RUNTIME}" ps --filter "label=io.x-k8s.kind.cluster=${EDGE_CLUSTER_NAME}" --format '{{.Names}}'); do
  load_image_to_node "${edge_node}" "${CONN_TESTER_IMAGE:-conn-tester:latest}"
done

# ------------------------------------------------------------------------------
# 2. Deploy Skupper Site Controller & Initialize Edge Site (ingress: none)
# ------------------------------------------------------------------------------
log_info "Deploying Skupper Site Controller on edge cluster '${EDGE_CLUSTER_NAME}'..."
ekctl apply -f "${SKUPPER_DIR}/manifests/skupper-site-controller.yaml"

retries=30
while [[ ${retries} -gt 0 ]]; do
  if ekctl get pods -n default -l "application=skupper-site-controller" --no-headers 2>/dev/null | grep -q .; then
    break
  fi
  sleep 2
  retries=$((retries - 1))
done
ekctl wait --for=condition=Ready pod -n default -l "application=skupper-site-controller" --timeout=180s

log_info "Initializing outbound-only Skupper site '${EDGE_CLUSTER_NAME}' (ingress: none)..."
cat <<EOF | ekctl apply -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: skupper-site
  namespace: default
data:
  name: "${EDGE_CLUSTER_NAME}"
  ingress: "none"
  console: "false"
  flow-collector: "false"
  service-sync: "true"
EOF

retries=45
while [[ ${retries} -gt 0 ]]; do
  if ekctl get pods -n default -l "application=skupper-router" --no-headers 2>/dev/null | grep -q .; then
    break
  fi
  sleep 2
  retries=$((retries - 1))
done
ekctl wait --for=condition=Ready pod -n default -l "application=skupper-router" --timeout=180s
ekctl wait --for=condition=Ready pod -n default -l "application=skupper" --timeout=180s

# ------------------------------------------------------------------------------
# 3. Link Edge Site to Main Cloud Site Using Connection Token Secret
# ------------------------------------------------------------------------------
log_info "Linking edge site '${EDGE_CLUSTER_NAME}' to main cloud site 'cloud-main'..."
kctl get secret skupper-edge-token -n default -o json | \
  jq 'del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp, .metadata.managedFields, .metadata.ownerReferences) | .metadata.name = "link-to-cloud-main"' | \
  ekctl apply -f -

# ------------------------------------------------------------------------------
# 4. Configure OTel Endpoint & Deploy Edge Workloads (conn-tester-edge & sensor)
# ------------------------------------------------------------------------------
log_info "Deploying Edge OTel Agent, conn-tester-edge, and sample workload on '${EDGE_CLUSTER_NAME}'..."
ekctl create namespace observability --dry-run=client -o yaml | ekctl apply -f -
cat <<EOF | ekctl apply -f -
apiVersion: v1
kind: Service
metadata:
  name: otel-collector-opentelemetry-collector
  namespace: observability
spec:
  ports:
    - name: otlp-grpc
      port: 4317
      targetPort: 30317
      protocol: TCP
    - name: otlp-http
      port: 4318
      targetPort: 30318
      protocol: TCP
---
apiVersion: v1
kind: Endpoints
metadata:
  name: otel-collector-opentelemetry-collector
  namespace: observability
subsets:
  - addresses:
      - ip: ${MAIN_CONTROL_PLANE_IP}
    ports:
      - name: otlp-grpc
        port: 30317
        protocol: TCP
      - name: otlp-http
        port: 30318
        protocol: TCP
EOF

ekctl apply -f "${SKUPPER_DIR}/manifests/edge-otel-agent.yaml"
ekctl apply -f "${SKUPPER_DIR}/manifests/samples/conn-tester-edge.yaml"
ekctl apply -f "${SKUPPER_DIR}/manifests/samples/edge-workload.yaml"

ekctl wait --for=condition=Ready pod -n observability -l "app.kubernetes.io/name=edge-otel-agent" --timeout=180s
ekctl wait --for=condition=Ready pod -n default -l "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=edge" --timeout=180s

log_info "Waiting for Skupper VAN to synchronize 'conn-tester-edge' and 'conn-tester-main' Services across clusters..."
retries=45
while [[ ${retries} -gt 0 ]]; do
  if kctl get svc conn-tester-edge -n default >/dev/null 2>&1 && \
     ekctl get svc conn-tester-main -n default >/dev/null 2>&1; then
    break
  fi
  sleep 2
  retries=$((retries - 1))
done

log_ok "Standalone edge cluster '${EDGE_CLUSTER_NAME}' linked to '${MAIN_CLUSTER_NAME}' over Skupper Virtual Application Network!"
echo ""
ekctl get nodes -o wide -L workload-tier,k8s-playground.io/edge-pool
echo ""
ekctl get pods,svc -n default -o wide
