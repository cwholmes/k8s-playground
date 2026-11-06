#!/usr/bin/env bash
# Provision a standalone edge kind cluster and connect it to the main cloud cluster via Istio Gateway and Reverse Tunnel
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ISTIO_TUNNEL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${ISTIO_TUNNEL_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kind kubectl helm jq

RUNTIME="$(detect_container_runtime)"
MAIN_CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"
K8S_NODE_IMAGE="${K8S_NODE_IMAGE:-kindest/node:v1.31.2}"
GATEWAY_API_VERSION="${GATEWAY_API_VERSION:-v1.2.0}"
ISTIO_VERSION="${ISTIO_VERSION:-1.23.3}"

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
  log_err "Run 'mise run setup-main -- --profile istio-tunnel' first."
  exit 1
fi

# Ensure Cloud Tunnel Server is deployed on the main cluster
if ! kctl get deployment -n edge-tunnel edge-tunnel-server >/dev/null 2>&1; then
  "${ISTIO_TUNNEL_DIR}/scripts/setup-main.sh"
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
log_info "Provisioning standalone edge kind cluster '${EDGE_CLUSTER_NAME}' (Pool: ${NODE_POOL}, Main Cloud IP: ${MAIN_CONTROL_PLANE_IP})..."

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
    --config "${ISTIO_TUNNEL_DIR}/configs/kind-edge.yaml"
fi

# Restore kubectl current-context back to the main cluster so default kubectl calls target k8s-main
kubectl config use-context "$(kube_context)" >/dev/null 2>&1 || true

ekctl wait --for=condition=Ready nodes --all --timeout=120s
ekctl label nodes --all \
  "workload-tier=edge" \
  "k8s-playground.io/edge-profile=istio-tunnel" \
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
# 2. Install Gateway API CRDs & Istio Service Mesh on the Edge Cluster
# ------------------------------------------------------------------------------
log_info "Installing Kubernetes Gateway API CRDs (${GATEWAY_API_VERSION}) on edge cluster '${EDGE_CLUSTER_NAME}'..."
ekctl apply -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/experimental-install.yaml"

log_info "Installing Istio (${ISTIO_VERSION}) on edge cluster '${EDGE_CLUSTER_NAME}'..."
helm repo add istio https://istio-release.storage.googleapis.com/charts --force-update >/dev/null
helm repo update >/dev/null

helm upgrade --install istio-base istio/base \
  --kube-context "${EDGE_CONTEXT}" \
  --namespace istio-system \
  --create-namespace \
  --version "${ISTIO_VERSION}" \
  --set defaultRevision=default \
  --wait

helm upgrade --install istiod istio/istiod \
  --kube-context "${EDGE_CONTEXT}" \
  --namespace istio-system \
  --version "${ISTIO_VERSION}" \
  -f "${REPO_ROOT}/common/configs/istiod-values.yaml" \
  --set meshConfig.accessLogFile=/dev/stdout \
  --set pilot.env.PILOT_ENABLE_ALPHA_GATEWAY_API=true \
  --wait

log_info "Deploying Edge Istio Gateway ('edge-gateway') on '${EDGE_CLUSTER_NAME}'..."
ekctl label namespace default istio-injection=enabled --overwrite
ekctl apply -f "${ISTIO_TUNNEL_DIR}/manifests/edge-gateway.yaml"

# Wait for edge-gateway pod in istio-ingress
retries=45
while [[ ${retries} -gt 0 ]]; do
  if ekctl get pods -n istio-ingress -l "gateway.networking.k8s.io/gateway-name=edge-gateway" --no-headers 2>/dev/null | grep -q .; then
    break
  fi
  sleep 2
  retries=$((retries - 1))
done
ekctl wait --for=condition=Ready pod -n istio-ingress -l "gateway.networking.k8s.io/gateway-name=edge-gateway" --timeout=180s

# ------------------------------------------------------------------------------
# 3. Configure Edge -> Main Cloud Istio Gateway Endpoints & ServiceEntries
# ------------------------------------------------------------------------------
log_info "Configuring Edge -> Cloud Istio routing and Service endpoints on '${EDGE_CLUSTER_NAME}'..."
ekctl create namespace observability --dry-run=client -o yaml | ekctl apply -f -
cat <<EOF | ekctl apply -f -
apiVersion: v1
kind: Service
metadata:
  name: conn-tester-main
  namespace: default
  labels:
    app.kubernetes.io/name: conn-tester
    app.kubernetes.io/component: main-cloud-proxy
spec:
  ports:
    - name: http
      port: 8080
      targetPort: 30080
      protocol: TCP
---
apiVersion: v1
kind: Endpoints
metadata:
  name: conn-tester-main
  namespace: default
subsets:
  - addresses:
      - ip: ${MAIN_CONTROL_PLANE_IP}
    ports:
      - name: http
        port: 30080
        protocol: TCP
---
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
---
apiVersion: networking.istio.io/v1beta1
kind: ServiceEntry
metadata:
  name: main-cloud-gateway-entry
  namespace: default
spec:
  hosts:
    - conn-tester-main.default.svc.cluster.local
  addresses:
    - ${MAIN_CONTROL_PLANE_IP}/32
  ports:
    - number: 8080
      name: http
      protocol: HTTP
  location: MESH_EXTERNAL
  resolution: STATIC
  endpoints:
    - address: ${MAIN_CONTROL_PLANE_IP}
      ports:
        http: 30080
EOF

# ------------------------------------------------------------------------------
# 4. Deploy Edge Reverse Tunnel Client (frpc) Connecting to Cloud Tunnel Server
# ------------------------------------------------------------------------------
log_info "Deploying Edge Reverse Tunnel Client ('edge-tunnel-client') connecting to ${MAIN_CONTROL_PLANE_IP}:30700..."
cat <<EOF | ekctl apply -f -
apiVersion: v1
kind: Namespace
metadata:
  name: edge-tunnel
  labels:
    istio-injection: enabled
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: edge-tunnel-client-config
  namespace: edge-tunnel
data:
  frpc.toml: |
    serverAddr = "${MAIN_CONTROL_PLANE_IP}"
    serverPort = 30700
    auth.method = "token"
    auth.token = "k8s-playground-istio-tunnel-token"
    log.to = "console"
    log.level = "info"

    [[proxies]]
    name = "edge-istio-gateway-${EDGE_CLUSTER_NAME}"
    type = "http"
    localIP = "edge-gateway-istio.istio-ingress.svc.cluster.local"
    localPort = 80
    customDomains = [
      "conn-tester-edge",
      "conn-tester-edge.default",
      "conn-tester-edge.default.svc",
      "conn-tester-edge.default.svc.cluster.local",
      "edge.127.0.0.1.nip.io",
      "edge.localhost",
      "edge.local",
      "${EDGE_CLUSTER_NAME}.127.0.0.1.nip.io"
    ]
    loadBalancer.group = "edge-mesh-group"
    loadBalancer.groupKey = "k8s-playground-edge"
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: edge-tunnel-client
  namespace: edge-tunnel
  labels:
    app.kubernetes.io/name: edge-tunnel-client
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: edge-tunnel-client
  template:
    metadata:
      labels:
        app.kubernetes.io/name: edge-tunnel-client
    spec:
      containers:
        - name: frpc
          image: fatedier/frpc:v0.61.0
          imagePullPolicy: IfNotPresent
          args:
            - "-c"
            - "/etc/frp/frpc.toml"
          volumeMounts:
            - name: config
              mountPath: /etc/frp
              readOnly: true
          resources:
            requests:
              cpu: 50m
              memory: 64Mi
            limits:
              cpu: 200m
              memory: 128Mi
      volumes:
        - name: config
          configMap:
            name: edge-tunnel-client-config
EOF

# ------------------------------------------------------------------------------
# 5. Deploy Edge OTel Agent, conn-tester-edge, and Sample Edge Sensor Workload
# ------------------------------------------------------------------------------
log_info "Deploying Edge OTel Agent, conn-tester-edge, and sample workload on '${EDGE_CLUSTER_NAME}'..."
ekctl apply -f "${ISTIO_TUNNEL_DIR}/manifests/edge-otel-agent.yaml"
ekctl apply -f "${ISTIO_TUNNEL_DIR}/manifests/samples/conn-tester-edge.yaml"
ekctl apply -f "${ISTIO_TUNNEL_DIR}/manifests/samples/edge-workload.yaml"

ekctl wait --for=condition=Ready pod -n edge-tunnel -l "app.kubernetes.io/name=edge-tunnel-client" --timeout=180s
ekctl wait --for=condition=Ready pod -n observability -l "app.kubernetes.io/name=edge-otel-agent" --timeout=180s
ekctl wait --for=condition=Ready pod -n default -l "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=edge" --timeout=180s

log_ok "Standalone edge cluster '${EDGE_CLUSTER_NAME}' deployed and connected to '${MAIN_CLUSTER_NAME}' via Istio & Reverse Tunnel!"
echo ""
ekctl get nodes -o wide -L workload-tier,k8s-playground.io/edge-pool
echo ""
ekctl get pods -A
