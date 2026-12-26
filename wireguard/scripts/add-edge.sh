#!/usr/bin/env bash
# Provision a standalone edge kind cluster and connect it to the main cloud cluster via a WireGuard L3 tunnel
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WIREGUARD_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${WIREGUARD_DIR}/.." && pwd)"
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
  log_err "Run 'mise run setup-main -- --profile wireguard' first."
  exit 1
fi

# Ensure WireGuard Tunnel Hub is deployed on the main cluster (and updated if WG_TUNNEL_IMPL=c)
if ! kctl get deployment -n wg-tunnel wg-tunnel-hub >/dev/null 2>&1 || [[ "${WG_TUNNEL_IMPL:-go}" == "c" ]]; then
  "${WIREGUARD_DIR}/scripts/setup-main.sh"
fi

# Determine cluster index & name (k8s-edge-1 -> index 1, k8s-edge-2 -> index 2, ...)
idx=1
if [[ -z "${EDGE_CLUSTER_NAME}" ]]; then
  while kind get clusters 2>/dev/null | grep -qx "k8s-edge-${idx}"; do
    idx=$((idx + 1))
  done
  EDGE_CLUSTER_NAME="k8s-edge-${idx}"
else
  existing_count="$({ kind get clusters 2>/dev/null | grep -vx "${MAIN_CLUSTER_NAME}" | grep -vx "${EDGE_CLUSTER_NAME}" || true; } | wc -l | tr -d ' ')"
  idx=$((existing_count + 1))
fi

# Non-overlapping Pod CIDR and WireGuard L3 IP per edge cluster
EDGE_OCTET=$((244 + idx))
EDGE_POD_SUBNET="10.${EDGE_OCTET}.0.0/16"
EDGE_SERVICE_SUBNET="10.97.0.0/12"
EDGE_TUNNEL_IP="10.100.0.$((idx + 1))"
EDGE_TUNNEL_CIDR="${EDGE_TUNNEL_IP}/24"

EDGE_CONTEXT="kind-${EDGE_CLUSTER_NAME}"
ekctl() {
  kubectl --context "${EDGE_CONTEXT}" "$@"
}

MAIN_CONTROL_PLANE_IP="$("${RUNTIME}" inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${MAIN_CONTROL_PLANE}")"
log_info "Provisioning standalone edge kind cluster '${EDGE_CLUSTER_NAME}' (Pool: ${NODE_POOL}, PodCIDR: ${EDGE_POD_SUBNET}, TunnelIP: ${EDGE_TUNNEL_CIDR}, Main Hub IP: ${MAIN_CONTROL_PLANE_IP})..."

# ------------------------------------------------------------------------------
# 1. Create the Standalone Edge Kind Cluster
# ------------------------------------------------------------------------------
if kind get clusters 2>/dev/null | grep -qx "${EDGE_CLUSTER_NAME}"; then
  log_info "Edge kind cluster '${EDGE_CLUSTER_NAME}' already exists; reusing existing cluster."
else
  log_info "Creating standalone edge kind cluster '${EDGE_CLUSTER_NAME}' (${K8S_NODE_IMAGE})..."
  TMP_KIND_CFG="$(mktemp)"
  cat <<EOF > "${TMP_KIND_CFG}"
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
networking:
  podSubnet: "${EDGE_POD_SUBNET}"
  serviceSubnet: "${EDGE_SERVICE_SUBNET}"
nodes:
  - role: control-plane
    kubeadmConfigPatches:
      - |
        kind: InitConfiguration
        nodeRegistration:
          kubeletExtraArgs:
            node-labels: "ingress-ready=true,workload-tier=edge"
EOF
  kind create cluster \
    --name "${EDGE_CLUSTER_NAME}" \
    --image "${K8S_NODE_IMAGE}" \
    --config "${TMP_KIND_CFG}"
  rm -f "${TMP_KIND_CFG}"
fi

# Restore kubectl current-context back to the main cluster so default kubectl calls target k8s-main
kubectl config use-context "$(kube_context)" >/dev/null 2>&1 || true

ekctl wait --for=condition=Ready nodes --all --timeout=120s
ekctl label nodes --all \
  "workload-tier=edge" \
  "k8s-playground.io/edge-profile=wireguard" \
  "k8s-playground.io/edge-pool=${NODE_POOL}" \
  --overwrite

# Pre-load conn-tester:latest and wg-tunnel:latest into the edge cluster node(s)
if ! "${RUNTIME}" image inspect "${CONN_TESTER_IMAGE:-conn-tester:latest}" >/dev/null 2>&1; then
  build_conn_tester_image
fi
for edge_node in $("${RUNTIME}" ps --filter "label=io.x-k8s.kind.cluster=${EDGE_CLUSTER_NAME}" --format '{{.Names}}'); do
  load_image_to_node "${edge_node}" "${CONN_TESTER_IMAGE:-conn-tester:latest}"
done
ensure_wg_tunnel_image_loaded "${EDGE_CLUSTER_NAME}"

EDGE_CONTROL_PLANE="${EDGE_CLUSTER_NAME}-control-plane"
EDGE_NODE_IP="$("${RUNTIME}" inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${EDGE_CONTROL_PLANE}")"

# ------------------------------------------------------------------------------
# 2. Deploy WireGuard L3 Tunnel Spoke ('wg-tunnel-spoke') on Edge Cluster
# ------------------------------------------------------------------------------
log_info "Deploying WireGuard L3 Tunnel Spoke ('wg-tunnel-spoke') on '${EDGE_CLUSTER_NAME}' connecting to Hub ${MAIN_CONTROL_PLANE_IP}:51820..."
cat <<EOF | ekctl apply -f -
apiVersion: v1
kind: Namespace
metadata:
  name: wg-tunnel
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: wg-tunnel-spoke
  namespace: wg-tunnel
  labels:
    app.kubernetes.io/name: wg-tunnel
    app.kubernetes.io/component: spoke
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app.kubernetes.io/name: wg-tunnel
      app.kubernetes.io/component: spoke
  template:
    metadata:
      labels:
        app.kubernetes.io/name: wg-tunnel
        app.kubernetes.io/component: spoke
    spec:
      hostNetwork: true
      dnsPolicy: ClusterFirstWithHostNet
      tolerations:
        - operator: Exists
      containers:
        - name: wg-tunnel
          image: wg-tunnel:latest
          imagePullPolicy: IfNotPresent
          securityContext:
            privileged: true
            capabilities:
              add:
                - NET_ADMIN
                - SYS_MODULE
          env:
            - name: PORT
              value: "8090"
            - name: SERVICE_NAME
              value: "wg-tunnel-spoke"
            - name: CLUSTER_NAME
              value: "${EDGE_CLUSTER_NAME}"
            - name: WG_ROLE
              value: "spoke"
            - name: WG_INTERFACE
              value: "wg0"
            - name: WG_ADDRESS
              value: "${EDGE_TUNNEL_CIDR}"
            - name: WG_LISTEN_PORT
              value: "51820"
            - name: WG_LOCAL_CIDRS
              value: "${EDGE_POD_SUBNET},${EDGE_SERVICE_SUBNET}"
            - name: WG_MASQUERADE
              value: "true"
            - name: HUB_API_URL
              value: "http://${MAIN_CONTROL_PLANE_IP}:30580"
            - name: HUB_ENDPOINT
              value: "${MAIN_CONTROL_PLANE_IP}:51820"
            - name: SPOKE_ENDPOINT
              value: "${EDGE_NODE_IP}:51820"
            - name: NODE_NAME
              valueFrom:
                fieldRef:
                  fieldPath: spec.nodeName
          ports:
            - name: http-api
              containerPort: 8090
              protocol: TCP
            - name: wireguard
              containerPort: 51820
              protocol: UDP
          readinessProbe:
            httpGet:
              path: /healthz
              port: 8090
            initialDelaySeconds: 2
            periodSeconds: 5
          livenessProbe:
            httpGet:
              path: /healthz
              port: 8090
            initialDelaySeconds: 5
            periodSeconds: 10
          resources:
            requests:
              cpu: 50m
              memory: 64Mi
            limits:
              cpu: 200m
              memory: 128Mi
---
apiVersion: v1
kind: Service
metadata:
  name: wg-tunnel-spoke
  namespace: wg-tunnel
  labels:
    app.kubernetes.io/name: wg-tunnel
    app.kubernetes.io/component: spoke
spec:
  selector:
    app.kubernetes.io/name: wg-tunnel
    app.kubernetes.io/component: spoke
  ports:
    - name: http-api
      port: 8090
      targetPort: 8090
      protocol: TCP
EOF

ekctl wait --for=condition=Ready pod -n wg-tunnel -l "app.kubernetes.io/name=wg-tunnel,app.kubernetes.io/component=spoke" --timeout=180s

# Ensure worker nodes in the main cluster have L3 routes to the edge Pod CIDR and WireGuard subnet via main control-plane
for node in $("${RUNTIME}" ps --filter "label=io.x-k8s.kind.cluster=${MAIN_CLUSTER_NAME}" --format '{{.Names}}'); do
  if [[ "${node}" != "${MAIN_CONTROL_PLANE}" ]]; then
    "${RUNTIME}" exec "${node}" ip route replace 10.100.0.0/24 via "${MAIN_CONTROL_PLANE_IP}" || true
    "${RUNTIME}" exec "${node}" ip route replace "${EDGE_POD_SUBNET}" via "${MAIN_CONTROL_PLANE_IP}" || true
  fi
done

# ------------------------------------------------------------------------------
# 3. Deploy Edge OTel Agent, conn-tester-edge, and Sample Edge Sensor Workload
# ------------------------------------------------------------------------------
log_info "Deploying Edge OTel Agent, conn-tester-edge, and sample workload on '${EDGE_CLUSTER_NAME}'..."
ekctl apply -f "${WIREGUARD_DIR}/manifests/edge-otel-agent.yaml"
ekctl apply -f "${WIREGUARD_DIR}/manifests/samples/conn-tester-edge.yaml"
ekctl apply -f "${WIREGUARD_DIR}/manifests/samples/edge-workload.yaml"

ekctl wait --for=condition=Ready pod -n observability -l "app.kubernetes.io/name=edge-otel-agent" --timeout=180s
ekctl wait --for=condition=Ready pod -n default -l "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=edge" --timeout=180s

EDGE_CONN_TESTER_POD_IP="$(ekctl get pod -n default -l "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=edge" -o jsonpath='{.items[0].status.podIP}')"
MAIN_CONN_TESTER_POD_IP="$(kctl get pod -n default -l "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=main" -o jsonpath='{.items[0].status.podIP}' 2>/dev/null || true)"

# ------------------------------------------------------------------------------
# 4. Configure Cross-Cluster L3 Service Endpoints Over WireGuard (wg0)
# ------------------------------------------------------------------------------
log_info "Configuring cross-cluster Kubernetes Service Endpoints over the WireGuard L3 tunnel (Edge Pod IP: ${EDGE_CONN_TESTER_POD_IP}, Main Tunnel IP: 10.100.0.1)..."

# On Main Cluster: route conn-tester-edge directly to the Edge Pod IP over the WireGuard L3 tunnel
cat <<EOF | kctl apply -f -
apiVersion: v1
kind: Service
metadata:
  name: conn-tester-edge
  namespace: default
  labels:
    app.kubernetes.io/name: conn-tester
    app.kubernetes.io/component: wg-l3-edge
spec:
  ports:
    - name: http
      port: 8080
      targetPort: 8080
      protocol: TCP
---
apiVersion: v1
kind: Endpoints
metadata:
  name: conn-tester-edge
  namespace: default
subsets:
  - addresses:
      - ip: ${EDGE_CONN_TESTER_POD_IP}
    ports:
      - name: http
        port: 8080
        protocol: TCP
EOF

# On Edge Cluster: route conn-tester-main to the Main Pod IP (if available) or Main WireGuard Tunnel IP (10.100.0.1),
# and route otel-collector-opentelemetry-collector over WireGuard Tunnel IP (10.100.0.1)
MAIN_TARGET_IP="${MAIN_CONN_TESTER_POD_IP:-10.100.0.1}"
MAIN_TARGET_PORT="8080"
if [[ "${MAIN_TARGET_IP}" == "10.100.0.1" ]]; then
  MAIN_TARGET_PORT="30080"
fi

cat <<EOF | ekctl apply -f -
apiVersion: v1
kind: Service
metadata:
  name: conn-tester-main
  namespace: default
  labels:
    app.kubernetes.io/name: conn-tester
    app.kubernetes.io/component: wg-l3-main
spec:
  ports:
    - name: http
      port: 8080
      targetPort: ${MAIN_TARGET_PORT}
      protocol: TCP
---
apiVersion: v1
kind: Endpoints
metadata:
  name: conn-tester-main
  namespace: default
subsets:
  - addresses:
      - ip: ${MAIN_TARGET_IP}
    ports:
      - name: http
        port: ${MAIN_TARGET_PORT}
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
      - ip: 10.100.0.1
    ports:
      - name: otlp-grpc
        port: 30317
        protocol: TCP
      - name: otlp-http
        port: 30318
        protocol: TCP
EOF

log_ok "Standalone edge cluster '${EDGE_CLUSTER_NAME}' deployed and connected to '${MAIN_CLUSTER_NAME}' via WireGuard L3 Tunnel!"
echo ""
ekctl get nodes -o wide -L workload-tier,k8s-playground.io/edge-pool
echo ""
ekctl get pods -A
