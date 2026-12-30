#!/usr/bin/env bash
# Provision a real VM-based standalone edge Kubernetes cluster (Lima VM + kubeadm),
# connect it to k8s-main over WireGuard L3 (wg0), install KubeVirt + custom mock GPU
# device plugin + mutating webhook + Edge OTel Agent, join Karmada, and register with
# the control-plane VM Failover Router.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROFILE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${PROFILE_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

export CLUSTER_PROVIDER="${CLUSTER_PROVIDER:-lima}"
require_tools limactl kubectl jq openssl

MAIN_CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"
KUBEVIRT_VERSION="${KUBEVIRT_VERSION:-v1.4.0}"
KARMADA_KUBECONFIG="${KARMADA_KUBECONFIG:-${HOME}/.kube/karmada-apiserver.config}"
GATEWAY_HTTP_PORT="${GATEWAY_HTTP_PORT:-8080}"

EDGE_CLUSTER_NAME="${NODE_NAME:-}"
NODE_POOL="${NODE_POOL:-${DEFAULT_EDGE_POOL:-gpu-edge-pool}}"
WORKER_COUNT="${EDGE_WORKERS:-0}"
GPU_COUNT="${GPU_COUNT:-2}"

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
    --workers)
      WORKER_COUNT="$2"
      shift 2
      ;;
    --gpus)
      GPU_COUNT="$2"
      shift 2
      ;;
    --autonomy)
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--name <edge-cluster-name>] [--pool <edge-pool>] [--workers <N>] [--gpus <N>]"
      exit 0
      ;;
    *)
      shift
      ;;
  esac
done

if ! lima_vm_exists "${MAIN_CLUSTER_NAME}"; then
  log_err "Main Lima VM cluster '${MAIN_CLUSTER_NAME}' is not running."
  log_err "Run 'mise run setup-main -- --profile kubevirt-gpu' first."
  exit 1
fi

# Ensure hub components are deployed
if ! kctl get deployment -n wg-tunnel wg-tunnel-hub >/dev/null 2>&1; then
  "${PROFILE_DIR}/scripts/setup-main.sh"
fi

# Determine cluster index & name (k8s-edge-1 -> idx 1, k8s-edge-2 -> idx 2, ...)
idx=1
if [[ -z "${EDGE_CLUSTER_NAME}" ]]; then
  while lima_vm_exists "k8s-edge-${idx}"; do
    idx=$((idx + 1))
  done
  EDGE_CLUSTER_NAME="k8s-edge-${idx}"
else
  existing_count="$({ limactl list -q 2>/dev/null | grep -E '^k8s-edge-' | grep -vE -- '-worker-[0-9]+$' | grep -vx "${EDGE_CLUSTER_NAME}" || true; } | wc -l | tr -d ' ')"
  idx=$((existing_count + 1))
fi

# Non-overlapping CIDRs, WireGuard tunnel IP, and host API forward port per edge VM cluster
EDGE_POD_SUBNET="10.$((244 + idx)).0.0/16"
EDGE_SERVICE_SUBNET="10.$((111 + idx)).0.0/16"
EDGE_TUNNEL_IP="10.100.0.$((idx + 1))"
EDGE_TUNNEL_CIDR="${EDGE_TUNNEL_IP}/24"
EDGE_API_HOST_PORT="$((6443 + idx))"
EDGE_CONTEXT="lima-${EDGE_CLUSTER_NAME}"

ekctl() {
  kubectl --context "${EDGE_CONTEXT}" "$@"
}

MAIN_VM_IP="$(lima_vm_ip "${MAIN_CLUSTER_NAME}")"
if [[ -z "${MAIN_VM_IP}" ]]; then
  log_err "Could not determine lima0 IPv4 address for '${MAIN_CLUSTER_NAME}'."
  exit 1
fi

log_info "Provisioning real VM edge cluster '${EDGE_CLUSTER_NAME}' (Pool: ${NODE_POOL}, PodCIDR: ${EDGE_POD_SUBNET}, SvcCIDR: ${EDGE_SERVICE_SUBNET}, TunnelIP: ${EDGE_TUNNEL_CIDR}, API Port: ${EDGE_API_HOST_PORT}, Workers: ${WORKER_COUNT})..."

# ------------------------------------------------------------------------------
# 1. Create the Edge Control-Plane Lima VM (+ Optional Worker Lima VMs)
# ------------------------------------------------------------------------------
if lima_vm_exists "${EDGE_CLUSTER_NAME}"; then
  log_info "Lima VM '${EDGE_CLUSTER_NAME}' already exists; ensuring it is started..."
  limactl start "${EDGE_CLUSTER_NAME}" >/dev/null 2>&1 || true
else
  limactl start --tty=false \
    --name "${EDGE_CLUSTER_NAME}" \
    --set ".portForwards = [{\"guestIP\":\"127.0.0.1\",\"guestPort\":6443,\"hostIP\":\"127.0.0.1\",\"hostPort\":${EDGE_API_HOST_PORT}}]" \
    --param "podSubnet=${EDGE_POD_SUBNET}" \
    --param "serviceSubnet=${EDGE_SERVICE_SUBNET}" \
    --param "tunnelIP=${EDGE_TUNNEL_IP}" \
    --param "edgePool=${NODE_POOL}" \
    "${PROFILE_DIR}/configs/lima-edge.yaml"
fi

merge_lima_kubeconfig "${EDGE_CLUSTER_NAME}" "${EDGE_CONTEXT}" "${EDGE_API_HOST_PORT}"
kubectl config use-context "$(kube_context)" >/dev/null 2>&1 || true

EDGE_VM_IP="$(lima_vm_ip "${EDGE_CLUSTER_NAME}")"

# Provision optional additional GPU worker Lima VMs for intra-cluster KubeVirt live migration & node failover
if [[ "${WORKER_COUNT}" -gt 0 ]]; then
  JOIN_TOKEN="$(limactl shell "${EDGE_CLUSTER_NAME}" sudo kubeadm token create)"
  CA_CERT_HASH="sha256:$(limactl shell "${EDGE_CLUSTER_NAME}" sh -c "openssl x509 -pubkey -in /etc/kubernetes/pki/ca.crt | openssl rsa -pubin -outform der 2>/dev/null | openssl dgst -sha256 -hex | awk '{print \$2}'" | tr -d '\r\n')"
  for w in $(seq 1 "${WORKER_COUNT}"); do
    WORKER_VM="${EDGE_CLUSTER_NAME}-worker-${w}"
    if ! lima_vm_exists "${WORKER_VM}"; then
      log_info "Provisioning additional edge GPU worker VM '${WORKER_VM}'..."
      limactl start --tty=false \
        --name "${WORKER_VM}" \
        --param "url=https://${EDGE_VM_IP}:6443" \
        --param "token=${JOIN_TOKEN}" \
        --param "discoveryTokenCaCertHash=${CA_CERT_HASH}" \
        --param "edgePool=${NODE_POOL}" \
        "${PROFILE_DIR}/configs/lima-edge.yaml"
    fi
  done
fi

ekctl wait --for=condition=Ready nodes --all --timeout=240s
ekctl label nodes --all \
  "workload-tier=edge" \
  "k8s-playground.io/edge-profile=kubevirt-gpu" \
  "k8s-playground.io/edge-pool=${NODE_POOL}" \
  "k8s-playground.io/gpu-enabled=true" \
  --overwrite

# ------------------------------------------------------------------------------
# 2. Load Custom Images into All Edge Lima VM(s)
# ------------------------------------------------------------------------------
RUNTIME="$(detect_container_runtime)"
if ! "${RUNTIME}" image inspect "${CONN_TESTER_IMAGE:-conn-tester:latest}" >/dev/null 2>&1; then
  build_conn_tester_image
fi
for vm in $(limactl list -q 2>/dev/null | grep -E "^${EDGE_CLUSTER_NAME}(-worker-[0-9]+)?$" || true); do
  load_image_to_lima_vm "${vm}" "${CONN_TESTER_IMAGE:-conn-tester:latest}"
done
ensure_wg_tunnel_image_loaded "${EDGE_CLUSTER_NAME}"
ensure_mock_gpu_plugin_image_loaded "${EDGE_CLUSTER_NAME}"

# ------------------------------------------------------------------------------
# 3. Deploy WireGuard L3 Tunnel Spoke ('wg-tunnel-spoke') to k8s-main
# ------------------------------------------------------------------------------
log_info "Connecting '${EDGE_CLUSTER_NAME}' to main WireGuard Hub (${MAIN_VM_IP}:51820)..."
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
      nodeSelector:
        node-role.kubernetes.io/control-plane: ""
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
              value: "http://${MAIN_VM_IP}:30580"
            - name: HUB_ENDPOINT
              value: "${MAIN_VM_IP}:51820"
            - name: SPOKE_ENDPOINT
              value: "${EDGE_VM_IP}:51820"
            - name: NODE_NAME
              valueFrom:
                fieldRef:
                  fieldPath: spec.nodeName
          ports:
            - name: http-api
              containerPort: 8090
            - name: wireguard
              containerPort: 51820
              protocol: UDP
          readinessProbe:
            httpGet:
              path: /healthz
              port: 8090
            initialDelaySeconds: 2
            periodSeconds: 5
          resources:
            requests:
              cpu: 50m
              memory: 64Mi
            limits:
              cpu: 200m
              memory: 128Mi
EOF

ekctl wait --for=condition=Ready pod -n wg-tunnel -l "app.kubernetes.io/name=wg-tunnel,app.kubernetes.io/component=spoke" --timeout=180s

# Ensure any worker VMs inside this edge cluster route 10.100.0.0/24 and cloud CIDRs via edge control-plane
for vm in $(limactl list -q 2>/dev/null | grep -E "^${EDGE_CLUSTER_NAME}-worker-[0-9]+$" || true); do
  limactl shell "${vm}" sudo ip route replace 10.100.0.0/24 via "${EDGE_VM_IP}" || true
  limactl shell "${vm}" sudo ip route replace 10.244.0.0/16 via "${EDGE_VM_IP}" || true
done

# ------------------------------------------------------------------------------
# 4. Install KubeVirt on the Edge VM Cluster (Auto-Detecting /dev/kvm)
# ------------------------------------------------------------------------------
log_info "Installing KubeVirt (${KUBEVIRT_VERSION}) on edge cluster '${EDGE_CLUSTER_NAME}'..."
ekctl apply -f "https://github.com/kubevirt/kubevirt/releases/download/${KUBEVIRT_VERSION}/kubevirt-operator.yaml"
ekctl wait --for=condition=Available deployment/virt-operator -n kubevirt --timeout=240s

USE_EMULATION="true"
if limactl shell "${EDGE_CLUSTER_NAME}" test -e /dev/kvm 2>/dev/null; then
  USE_EMULATION="false"
  log_ok "Hardware /dev/kvm detected inside Lima VM '${EDGE_CLUSTER_NAME}'; enabling native KVM acceleration."
else
  log_info "No /dev/kvm inside Lima VM '${EDGE_CLUSTER_NAME}'; enabling KubeVirt QEMU software emulation."
fi

sed "s|useEmulation: true|useEmulation: ${USE_EMULATION}|g" "${PROFILE_DIR}/manifests/kubevirt-cr.yaml" \
  | ekctl apply -f -

log_info "Waiting for KubeVirt control plane (virt-api, virt-controller, virt-handler) to become Available..."
ekctl wait -n kubevirt kv kubevirt --for=condition=Available --timeout=360s
log_ok "KubeVirt is Available on '${EDGE_CLUSTER_NAME}'."

# ------------------------------------------------------------------------------
# 5. Deploy Custom Mock GPU Device Plugin & KubeVirt virt-launcher Webhook
# ------------------------------------------------------------------------------
log_info "Deploying custom mock GPU Device Plugin (${GPU_COUNT}x NVIDIA-L4-MOCK per node) and virt-launcher webhook..."
ekctl create namespace gpu-system --dry-run=client -o yaml | ekctl apply -f -

TMP_CERT_DIR="$(mktemp -d)"
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "${TMP_CERT_DIR}/tls.key" \
  -out "${TMP_CERT_DIR}/tls.crt" \
  -days 365 \
  -subj "/CN=mock-gpu-webhook.gpu-system.svc" \
  -addext "subjectAltName=DNS:mock-gpu-webhook.gpu-system.svc,DNS:mock-gpu-webhook.gpu-system.svc.cluster.local" \
  >/dev/null 2>&1

ekctl create secret tls mock-gpu-webhook-tls \
  -n gpu-system \
  --cert="${TMP_CERT_DIR}/tls.crt" \
  --key="${TMP_CERT_DIR}/tls.key" \
  --dry-run=client -o yaml | ekctl apply -f -

CA_BUNDLE="$(base64 < "${TMP_CERT_DIR}/tls.crt" | tr -d '\n')"
rm -rf "${TMP_CERT_DIR}"

sed \
  -e "s|__EDGE_CLUSTER_NAME__|${EDGE_CLUSTER_NAME}|g" \
  -e "s|__EDGE_POOL__|${NODE_POOL}|g" \
  -e "s|value: \"2\"|value: \"${GPU_COUNT}\"|g" \
  "${PROFILE_DIR}/manifests/mock-gpu-plugin.yaml" \
  | ekctl apply -f -

cat <<EOF | ekctl apply -f -
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingWebhookConfiguration
metadata:
  name: mock-gpu-virt-launcher
webhooks:
  - name: mock-gpu.k8s-playground.io
    admissionReviewVersions: ["v1"]
    sideEffects: None
    failurePolicy: Ignore
    objectSelector:
      matchLabels:
        kubevirt.io: virt-launcher
    clientConfig:
      service:
        name: mock-gpu-webhook
        namespace: gpu-system
        path: /mutate
        port: 443
      caBundle: ${CA_BUNDLE}
    rules:
      - operations: ["CREATE"]
        apiGroups: [""]
        apiVersions: ["v1"]
        resources: ["pods"]
EOF

ekctl wait --for=condition=Ready pod -n gpu-system -l "app.kubernetes.io/name=mock-gpu-device-plugin" --timeout=180s
ekctl wait --for=condition=Ready pod -n gpu-system -l "app.kubernetes.io/name=mock-gpu-webhook" --timeout=180s
log_ok "Custom mock GPU Device Plugin registered nvidia.com/gpu capacity on '${EDGE_CLUSTER_NAME}'."

# ------------------------------------------------------------------------------
# 6. Deploy Edge OTel Agent (Cluster + DCGM GPU + KubeVirt Metrics) & conn-tester
# ------------------------------------------------------------------------------
log_info "Deploying Edge OTel Agent & cross-cluster WireGuard OTLP endpoints on '${EDGE_CLUSTER_NAME}'..."
sed \
  -e "s|__EDGE_CLUSTER_NAME__|${EDGE_CLUSTER_NAME}|g" \
  -e "s|__EDGE_POOL__|${NODE_POOL}|g" \
  "${PROFILE_DIR}/manifests/edge-otel-agent.yaml" \
  | ekctl apply -f -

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
      - ip: 10.100.0.1
    ports:
      - name: otlp-grpc
        port: 30317
        protocol: TCP
      - name: otlp-http
        port: 30318
        protocol: TCP
---
apiVersion: v1
kind: Service
metadata:
  name: conn-tester-main
  namespace: default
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
      - ip: 10.100.0.1
    ports:
      - name: http
        port: 30080
        protocol: TCP
EOF

ekctl apply -f "${PROFILE_DIR}/manifests/samples/conn-tester-edge.yaml"
ekctl wait --for=condition=Ready pod -n observability -l "app.kubernetes.io/name=edge-otel-agent" --timeout=180s
ekctl wait --for=condition=Ready pod -n default -l "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=edge" --timeout=180s

EDGE_CONN_POD_IP="$(ekctl get pod -n default -l "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=edge" -o jsonpath='{.items[0].status.podIP}')"
cat <<EOF | kctl apply -f -
apiVersion: v1
kind: Service
metadata:
  name: conn-tester-edge
  namespace: default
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
      - ip: ${EDGE_CONN_POD_IP}
    ports:
      - name: http
        port: 8080
        protocol: TCP
EOF

# ------------------------------------------------------------------------------
# 7. Join Edge Cluster into Karmada (via WireGuard Tunnel Endpoint)
# ------------------------------------------------------------------------------
if [[ -f "${KARMADA_KUBECONFIG}" ]]; then
  log_info "Registering '${EDGE_CLUSTER_NAME}' in Karmada control plane over WireGuard (${EDGE_TUNNEL_IP}:6443)..."
  EDGE_SA_TOKEN="$(ekctl create token default --duration=8760h 2>/dev/null || true)"
  # Create dedicated cluster-admin ServiceAccount on edge cluster for Karmada push/health reconciliation
  cat <<EOF | ekctl apply -f -
apiVersion: v1
kind: ServiceAccount
metadata:
  name: karmada-impersonator
  namespace: kube-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: karmada-impersonator
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: cluster-admin
subjects:
  - kind: ServiceAccount
    name: karmada-impersonator
    namespace: kube-system
---
apiVersion: v1
kind: Secret
metadata:
  name: karmada-impersonator-token
  namespace: kube-system
  annotations:
    kubernetes.io/service-account.name: karmada-impersonator
type: kubernetes.io/service-account-token
EOF

  sleep 2
  EDGE_TOKEN_B64="$(ekctl get secret -n kube-system karmada-impersonator-token -o jsonpath='{.data.token}')"
  EDGE_CA_B64="$(ekctl get secret -n kube-system karmada-impersonator-token -o jsonpath='{.data.ca\.crt}')"

  kubectl --kubeconfig="${KARMADA_KUBECONFIG}" create namespace karmada-cluster --dry-run=client -o yaml \
    | kubectl --kubeconfig="${KARMADA_KUBECONFIG}" apply -f -

  cat <<EOF | kubectl --kubeconfig="${KARMADA_KUBECONFIG}" apply -f -
apiVersion: v1
kind: Secret
metadata:
  name: ${EDGE_CLUSTER_NAME}
  namespace: karmada-cluster
type: Opaque
data:
  caBundle: ${EDGE_CA_B64}
  token: ${EDGE_TOKEN_B64}
---
apiVersion: cluster.karmada.io/v1alpha1
kind: Cluster
metadata:
  name: ${EDGE_CLUSTER_NAME}
  labels:
    k8s-playground.io/gpu-enabled: "true"
    k8s-playground.io/edge-pool: "${NODE_POOL}"
    k8s-playground.io/edge-profile: "kubevirt-gpu"
spec:
  syncMode: Push
  apiEndpoint: "https://${EDGE_TUNNEL_IP}:6443"
  secretRef:
    namespace: karmada-cluster
    name: ${EDGE_CLUSTER_NAME}
  impersonatorSecretRef:
    namespace: karmada-cluster
    name: ${EDGE_CLUSTER_NAME}
EOF
  log_ok "Edge cluster '${EDGE_CLUSTER_NAME}' registered with Karmada."
fi

# ------------------------------------------------------------------------------
# 8. Register Edge Cluster with Control-Plane VM Failover Router
# ------------------------------------------------------------------------------
log_info "Registering '${EDGE_CLUSTER_NAME}' (${EDGE_TUNNEL_IP}:30900) with control-plane vm-failover-router..."
curl -fsS -X POST \
  -H "Host: gpu-router.127.0.0.1.nip.io" \
  -H "Content-Type: application/json" \
  -d "{\"cluster_name\":\"${EDGE_CLUSTER_NAME}\",\"edge_pool\":\"${NODE_POOL}\",\"tunnel_ip\":\"${EDGE_TUNNEL_IP}\",\"service_port\":30900,\"health_path\":\"/healthz\",\"priority\":${idx}}" \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/targets" >/dev/null

log_ok "Real VM edge cluster '${EDGE_CLUSTER_NAME}' is Ready with KubeVirt, mock GPUs, OTel observability, Karmada & automatic VM failover routing!"
echo ""
ekctl get nodes -o custom-columns="NAME:.metadata.name,STATUS:.status.conditions[?(@.type=='Ready')].status,POOL:.metadata.labels.k8s-playground\.io/edge-pool,GPU_CAP:.status.capacity.nvidia\.com/gpu,GPU_ALLOC:.status.allocatable.nvidia\.com/gpu"
