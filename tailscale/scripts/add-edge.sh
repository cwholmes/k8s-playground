#!/usr/bin/env bash
# Provision a standalone edge kind cluster and connect it to the main cloud cluster via Headscale / Tailscale
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAILSCALE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${TAILSCALE_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kind kubectl jq

RUNTIME="$(detect_container_runtime)"
MAIN_CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"
K8S_NODE_IMAGE="${K8S_NODE_IMAGE:-kindest/node:v1.31.2}"
TAILSCALE_IMAGE="${TAILSCALE_IMAGE:-tailscale/tailscale:v1.80.3}"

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
  log_err "Run 'mise run setup-main -- --profile tailscale' first."
  exit 1
fi

# Ensure Headscale control plane and Tailscale Hub are deployed on the main cluster
if ! kctl get deployment -n tailscale headscale >/dev/null 2>&1 || \
   ! kctl get deployment -n tailscale tailscale-hub >/dev/null 2>&1; then
  "${TAILSCALE_DIR}/scripts/setup-main.sh"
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

# Non-overlapping Pod and Service CIDRs per edge cluster
# Main cluster uses PodCIDR 10.244.0.0/16 and ServiceCIDR 10.96.0.0/12 (10.96.0.0 - 10.111.255.255)
EDGE_POD_OCTET=$((244 + idx))
EDGE_SVC_OCTET=$((111 + idx))
EDGE_POD_SUBNET="10.${EDGE_POD_OCTET}.0.0/16"
EDGE_SERVICE_SUBNET="10.${EDGE_SVC_OCTET}.0.0/16"

EDGE_CONTEXT="kind-${EDGE_CLUSTER_NAME}"
ekctl() {
  kubectl --context "${EDGE_CONTEXT}" "$@"
}

MAIN_CONTROL_PLANE_IP="$("${RUNTIME}" inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${MAIN_CONTROL_PLANE}")"
HEADSCALE_URL="http://${MAIN_CONTROL_PLANE_IP}:30880"

log_info "Provisioning standalone edge kind cluster '${EDGE_CLUSTER_NAME}' (Pool: ${NODE_POOL}, PodCIDR: ${EDGE_POD_SUBNET}, ServiceCIDR: ${EDGE_SERVICE_SUBNET}, Headscale: ${HEADSCALE_URL})..."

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
  "k8s-playground.io/edge-profile=tailscale" \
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
# 2. Obtain Headscale Pre-Auth Key & Deploy Tailscale Spoke on Edge Cluster
# ------------------------------------------------------------------------------
PREAUTH_KEY="$(kctl get secret tailscale-auth -n tailscale -o jsonpath='{.data.TS_AUTHKEY}' 2>/dev/null | base64 -d || true)"
if [[ -z "${PREAUTH_KEY}" ]]; then
  HEADSCALE_USER="${HEADSCALE_USER:-k8s-edge}"
  USER_ID="$(kctl exec -n tailscale deployment/headscale -- headscale users list -o json | jq -r --arg u "${HEADSCALE_USER}" '. // [] | .[] | select(.name == $u) | .id' | head -n1)"
  PREAUTH_KEY="$(kctl exec -n tailscale deployment/headscale -- headscale preauthkeys create --user "${USER_ID}" --reusable --expiration 720h -o json | jq -r '.key')"
fi

if [[ -z "${PREAUTH_KEY}" || "${PREAUTH_KEY}" == "null" ]]; then
  log_err "Failed to retrieve a Headscale pre-auth key for edge cluster '${EDGE_CLUSTER_NAME}'."
  exit 1
fi

# Clean up any stale Headscale node record with the same name so registration stays deterministic
STALE_EDGE_IDS="$(kctl exec -n tailscale deployment/headscale -- headscale nodes list -o json | jq -r --arg n "${EDGE_CLUSTER_NAME}" '. // [] | .[] | select(.given_name == $n or .name == $n) | .id')"
for stale_id in ${STALE_EDGE_IDS}; do
  kctl exec -n tailscale deployment/headscale -- headscale nodes delete --identifier "${stale_id}" --force >/dev/null 2>&1 || true
done

log_info "Deploying Tailscale Spoke ('tailscale-spoke') on '${EDGE_CLUSTER_NAME}' connecting to Headscale (${HEADSCALE_URL})..."
ekctl create namespace tailscale --dry-run=client -o yaml | ekctl apply -f -
ekctl create secret generic tailscale-auth \
  -n tailscale \
  --from-literal="TS_AUTHKEY=${PREAUTH_KEY}" \
  --from-literal="HEADSCALE_URL=${HEADSCALE_URL}" \
  --dry-run=client -o yaml | ekctl apply -f -

cat <<EOF | ekctl apply -f -
apiVersion: apps/v1
kind: Deployment
metadata:
  name: tailscale-spoke
  namespace: tailscale
  labels:
    app.kubernetes.io/name: tailscale
    app.kubernetes.io/component: spoke
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app.kubernetes.io/name: tailscale
      app.kubernetes.io/component: spoke
  template:
    metadata:
      labels:
        app.kubernetes.io/name: tailscale
        app.kubernetes.io/component: spoke
    spec:
      hostNetwork: true
      dnsPolicy: ClusterFirstWithHostNet
      tolerations:
        - operator: Exists
      containers:
        - name: tailscale
          image: ${TAILSCALE_IMAGE}
          imagePullPolicy: IfNotPresent
          securityContext:
            privileged: true
            capabilities:
              add:
                - NET_ADMIN
                - NET_RAW
                - SYS_MODULE
          env:
            - name: TS_KUBE_SECRET
              value: ""
            - name: TS_STATE_DIR
              value: /var/lib/tailscale
            - name: TS_USERSPACE
              value: "false"
            - name: TS_HOSTNAME
              value: "${EDGE_CLUSTER_NAME}"
            - name: TS_AUTH_ONCE
              value: "true"
            - name: TS_AUTHKEY
              valueFrom:
                secretKeyRef:
                  name: tailscale-auth
                  key: TS_AUTHKEY
            - name: TS_ROUTES
              value: "${EDGE_POD_SUBNET}"
            - name: TS_EXTRA_ARGS
              value: "--login-server=${HEADSCALE_URL} --accept-routes --accept-dns=false --snat-subnet-routes=true"
          readinessProbe:
            exec:
              command:
                - tailscale
                - status
                - --peers=false
            initialDelaySeconds: 5
            periodSeconds: 5
            failureThreshold: 24
          livenessProbe:
            exec:
              command:
                - tailscale
                - status
                - --peers=false
            initialDelaySeconds: 15
            periodSeconds: 15
            failureThreshold: 6
          volumeMounts:
            - name: tailscale-state
              mountPath: /var/lib/tailscale
          resources:
            requests:
              cpu: 50m
              memory: 64Mi
            limits:
              cpu: 250m
              memory: 256Mi
      volumes:
        - name: tailscale-state
          emptyDir: {}
EOF

ekctl rollout restart deployment/tailscale-spoke -n tailscale >/dev/null 2>&1 || true
ekctl wait --for=condition=Ready pod -n tailscale -l "app.kubernetes.io/name=tailscale,app.kubernetes.io/component=spoke" --timeout=180s

# Wait for the edge node to register in Headscale and approve its advertised Pod CIDR
EDGE_NODE_ID=""
EDGE_TAILSCALE_IP=""
MAIN_TAILSCALE_IP=""
retries=30
while [[ ${retries} -gt 0 ]]; do
  NODES_JSON="$(kctl exec -n tailscale deployment/headscale -- headscale nodes list -o json 2>/dev/null || echo '[]')"
  EDGE_NODE_ID="$(echo "${NODES_JSON}" | jq -r --arg n "${EDGE_CLUSTER_NAME}" '. // [] | .[] | select(.given_name == $n or .name == $n) | .id' | head -n1)"
  EDGE_TAILSCALE_IP="$(echo "${NODES_JSON}" | jq -r --arg n "${EDGE_CLUSTER_NAME}" '. // [] | .[] | select(.given_name == $n or .name == $n) | .ip_addresses[] | select(startswith("100."))' | head -n1)"
  MAIN_TAILSCALE_IP="$(echo "${NODES_JSON}" | jq -r '. // [] | .[] | select(.given_name == "k8s-main" or .name == "k8s-main") | .ip_addresses[] | select(startswith("100."))' | head -n1)"
  if [[ -n "${EDGE_NODE_ID}" && -n "${EDGE_TAILSCALE_IP}" && -n "${MAIN_TAILSCALE_IP}" ]]; then
    break
  fi
  sleep 2
  retries=$((retries - 1))
done

if [[ -z "${EDGE_NODE_ID}" || -z "${EDGE_TAILSCALE_IP}" ]]; then
  log_err "Edge Tailscale spoke '${EDGE_CLUSTER_NAME}' did not register with Headscale in time."
  exit 1
fi

log_info "Approving edge Pod CIDR (${EDGE_POD_SUBNET}) for Headscale node '${EDGE_CLUSTER_NAME}' (id=${EDGE_NODE_ID}, ip=${EDGE_TAILSCALE_IP})..."
kctl exec -n tailscale deployment/headscale -- headscale nodes approve-routes \
  --identifier "${EDGE_NODE_ID}" \
  --routes "${EDGE_POD_SUBNET}" >/dev/null

# Ensure worker nodes in the main cluster have L3 routes to the Tailscale mesh and edge Pod CIDR via main control-plane
for node in $("${RUNTIME}" ps --filter "label=io.x-k8s.kind.cluster=${MAIN_CLUSTER_NAME}" --format '{{.Names}}'); do
  if [[ "${node}" != "${MAIN_CONTROL_PLANE}" ]]; then
    "${RUNTIME}" exec "${node}" ip route replace 100.64.0.0/10 via "${MAIN_CONTROL_PLANE_IP}" || true
    "${RUNTIME}" exec "${node}" ip route replace "${EDGE_POD_SUBNET}" via "${MAIN_CONTROL_PLANE_IP}" || true
  fi
done

# ------------------------------------------------------------------------------
# 3. Deploy Edge OTel Agent, conn-tester-edge, and Sample Edge Sensor Workload
# ------------------------------------------------------------------------------
log_info "Deploying Edge OTel Agent, conn-tester-edge, and sample workload on '${EDGE_CLUSTER_NAME}'..."
ekctl apply -f "${TAILSCALE_DIR}/manifests/edge-otel-agent.yaml"
ekctl apply -f "${TAILSCALE_DIR}/manifests/samples/conn-tester-edge.yaml"
ekctl apply -f "${TAILSCALE_DIR}/manifests/samples/edge-workload.yaml"

ekctl wait --for=condition=Ready pod -n observability -l "app.kubernetes.io/name=edge-otel-agent" --timeout=180s
ekctl wait --for=condition=Ready pod -n default -l "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=edge" --timeout=180s

EDGE_CONN_TESTER_POD_IP="$(ekctl get pod -n default -l "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=edge" -o jsonpath='{.items[0].status.podIP}')"
MAIN_CONN_TESTER_POD_IP="$(kctl get pod -n default -l "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=main" -o jsonpath='{.items[0].status.podIP}' 2>/dev/null || true)"
MAIN_OPENBAO_POD_IP="$(kctl get pod -n openbao -l "app.kubernetes.io/name=openbao" -o jsonpath='{.items[0].status.podIP}' 2>/dev/null || true)"

# ------------------------------------------------------------------------------
# 4. Configure Cross-Cluster Service Endpoints Over Tailscale (tailscale0)
# ------------------------------------------------------------------------------
log_info "Configuring cross-cluster Service Endpoints over Tailscale (Main TS IP: ${MAIN_TAILSCALE_IP}, Edge TS IP: ${EDGE_TAILSCALE_IP}, Edge Pod IP: ${EDGE_CONN_TESTER_POD_IP})..."

# On Main Cluster: route conn-tester-edge to the Edge Pod IP over Tailscale advertised subnet
cat <<EOF | kctl apply -f -
apiVersion: v1
kind: Service
metadata:
  name: conn-tester-edge
  namespace: default
  labels:
    app.kubernetes.io/name: conn-tester
    app.kubernetes.io/component: tailscale-edge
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

# On Edge Cluster: route Edge -> Main traffic (conn-tester-main, otel-collector, openbao) over Tailscale
MAIN_TARGET_IP="${MAIN_CONN_TESTER_POD_IP:-${MAIN_TAILSCALE_IP}}"
MAIN_TARGET_PORT="8080"
if [[ "${MAIN_TARGET_IP}" == "${MAIN_TAILSCALE_IP}" ]]; then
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
    app.kubernetes.io/component: tailscale-main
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
      - ip: ${MAIN_TAILSCALE_IP}
    ports:
      - name: otlp-grpc
        port: 30317
        protocol: TCP
      - name: otlp-http
        port: 30318
        protocol: TCP
EOF

if [[ -n "${MAIN_OPENBAO_POD_IP}" ]]; then
  ekctl create namespace openbao --dry-run=client -o yaml | ekctl apply -f -
  cat <<EOF | ekctl apply -f -
apiVersion: v1
kind: Service
metadata:
  name: openbao
  namespace: openbao
  labels:
    app.kubernetes.io/name: openbao
    app.kubernetes.io/component: tailscale-main
spec:
  ports:
    - name: http
      port: 8200
      targetPort: 8200
      protocol: TCP
---
apiVersion: v1
kind: Endpoints
metadata:
  name: openbao
  namespace: openbao
subsets:
  - addresses:
      - ip: ${MAIN_OPENBAO_POD_IP}
    ports:
      - name: http
        port: 8200
        protocol: TCP
EOF
fi

log_ok "Standalone edge cluster '${EDGE_CLUSTER_NAME}' (${EDGE_TAILSCALE_IP}) deployed and connected to '${MAIN_CLUSTER_NAME}' (${MAIN_TAILSCALE_IP}) via Headscale/Tailscale!"
echo ""
ekctl get nodes -o wide -L workload-tier,k8s-playground.io/edge-pool
echo ""
ekctl get pods -A
