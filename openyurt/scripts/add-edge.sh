#!/usr/bin/env bash
# Add and join a new OpenYurt edge node to the main Kubernetes cluster
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENYURT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${OPENYURT_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kind kubectl jq

RUNTIME="$(detect_container_runtime)"
CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"
K8S_NODE_IMAGE="${K8S_NODE_IMAGE:-kindest/node:v1.31.2}"
OPENYURT_VERSION="${OPENYURT_VERSION:-1.5.0}"

NODE_NAME="${NODE_NAME:-}"
NODE_POOL="${NODE_POOL:-${DEFAULT_EDGE_POOL:-edge-pool}}"
AUTONOMY="${AUTONOMY:-true}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--name)
      NODE_NAME="$2"
      shift 2
      ;;
    -p|--pool)
      NODE_POOL="$2"
      shift 2
      ;;
    --autonomy)
      AUTONOMY="$2"
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--name <edge-node-name>] [--pool <nodepool>] [--autonomy true|false]"
      exit 0
      ;;
    *)
      shift
      ;;
  esac
done

CONTROL_PLANE_CONTAINER="${CLUSTER_NAME}-control-plane"
if ! "${RUNTIME}" inspect "${CONTROL_PLANE_CONTAINER}" >/dev/null 2>&1; then
  log_err "Main cluster control-plane container '${CONTROL_PLANE_CONTAINER}' is not running."
  log_err "Run 'mise run setup-main -- --profile openyurt' first."
  exit 1
fi

# Auto-generate an edge node name if not provided
if [[ -z "${NODE_NAME}" ]]; then
  idx=1
  while kctl get node "${CLUSTER_NAME}-edge-${idx}" >/dev/null 2>&1 || \
        "${RUNTIME}" inspect "${CLUSTER_NAME}-edge-${idx}" >/dev/null 2>&1; do
    idx=$((idx + 1))
  done
  NODE_NAME="${CLUSTER_NAME}-edge-${idx}"
fi

log_info "Adding OpenYurt edge node '${NODE_NAME}' to cluster '${CLUSTER_NAME}' (NodePool: ${NODE_POOL}, Autonomy: ${AUTONOMY})..."

# ------------------------------------------------------------------------------
# 1. Ensure the target OpenYurt NodePool exists
# ------------------------------------------------------------------------------
if ! kctl get nodepool "${NODE_POOL}" >/dev/null 2>&1; then
  log_info "Creating OpenYurt Edge NodePool '${NODE_POOL}'..."
  cat <<EOF | kctl apply -f -
apiVersion: apps.openyurt.io/v1beta1
kind: NodePool
metadata:
  name: ${NODE_POOL}
spec:
  type: Edge
  labels:
    openyurt.io/nodepool-type: edge
    openyurt.io/pool-name: ${NODE_POOL}
    workload-tier: edge
EOF
fi

# ------------------------------------------------------------------------------
# 2. Launch the Edge Node Container on the kind network
# ------------------------------------------------------------------------------
if "${RUNTIME}" inspect "${NODE_NAME}" >/dev/null 2>&1; then
  log_warn "Container '${NODE_NAME}' already exists; reusing existing container."
else
  log_info "Starting edge node container '${NODE_NAME}' (${K8S_NODE_IMAGE}) on network 'kind'..."
  "${RUNTIME}" run -d \
    --name "${NODE_NAME}" \
    --hostname "${NODE_NAME}" \
    --label "io.x-k8s.kind.cluster=${CLUSTER_NAME}" \
    --label "io.x-k8s.kind.role=worker" \
    --label "k8s-playground.io/edge-node=true" \
    --label "k8s-playground.io/edge-profile=openyurt" \
    --label "openyurt.io/edge-node=true" \
    --privileged \
    --security-opt seccomp=unconfined \
    --security-opt apparmor=unconfined \
    --tmpfs /tmp \
    --tmpfs /run \
    --volume /var \
    --volume /lib/modules:/lib/modules:ro \
    --network kind \
    "${K8S_NODE_IMAGE}" >/dev/null
fi

log_info "Waiting for containerd inside '${NODE_NAME}' to become ready..."
retries=30
while [[ ${retries} -gt 0 ]]; do
  if "${RUNTIME}" exec "${NODE_NAME}" crictl info >/dev/null 2>&1; then
    break
  fi
  sleep 2
  retries=$((retries - 1))
done

# Pre-load the conn-tester image into the new edge node container
if ! "${RUNTIME}" image inspect "${CONN_TESTER_IMAGE:-conn-tester:latest}" >/dev/null 2>&1; then
  build_conn_tester_image
fi
load_image_to_node "${NODE_NAME}" "${CONN_TESTER_IMAGE:-conn-tester:latest}"

# Configure kind networking / sysctls on the new edge container
NODE_IP="$("${RUNTIME}" inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${NODE_NAME}")"
CONTROL_PLANE_IP="$("${RUNTIME}" inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${CONTROL_PLANE_CONTAINER}")"
log_info "Edge node IP: ${NODE_IP} | Control plane IP: ${CONTROL_PLANE_IP}"

# ------------------------------------------------------------------------------
# 3. Generate Bootstrap Token and Join Edge Node to Main Cluster
# ------------------------------------------------------------------------------
if kctl get node "${NODE_NAME}" >/dev/null 2>&1; then
  log_info "Node '${NODE_NAME}' is already registered in Kubernetes."
else
  log_info "Generating bootstrap token from control plane..."
  TOKEN="$("${RUNTIME}" exec "${CONTROL_PLANE_CONTAINER}" kubeadm token create)"
  CA_HASH="$("${RUNTIME}" exec "${CONTROL_PLANE_CONTAINER}" sh -c \
    "openssl x509 -pubkey -in /etc/kubernetes/pki/ca.crt | openssl rsa -pubin -outform der 2>/dev/null | openssl dgst -sha256 -hex | sed 's/^.* //'")"

  log_info "Writing kubeadm JoinConfiguration to '${NODE_NAME}'..."
  "${RUNTIME}" exec -i "${NODE_NAME}" sh -c "cat > /kind/kubeadm-join-edge.conf" <<EOF
apiVersion: kubeadm.k8s.io/v1beta3
kind: JoinConfiguration
discovery:
  bootstrapToken:
    apiServerEndpoint: "${CONTROL_PLANE_IP}:6443"
    token: "${TOKEN}"
    caCertHashes:
      - "sha256:${CA_HASH}"
nodeRegistration:
  name: "${NODE_NAME}"
  criSocket: "unix:///run/containerd/containerd.sock"
  kubeletExtraArgs:
    node-ip: "${NODE_IP}"
    provider-id: "kind://${RUNTIME}/${CLUSTER_NAME}/${NODE_NAME}"
    node-labels: "openyurt.io/is-edge-worker=true,apps.openyurt.io/desired-nodepool=${NODE_POOL},workload-tier=edge"
EOF

  log_info "Joining '${NODE_NAME}' to main cluster..."
  "${RUNTIME}" exec "${NODE_NAME}" kubeadm join --config /kind/kubeadm-join-edge.conf --ignore-preflight-errors=SystemVerification,FileAvailable--etc-kubernetes-kubelet.conf,DirAvailable--etc-kubernetes-manifests,FileContent--proc-sys-net-ipv4-ip_forward
fi

log_info "Waiting for edge node '${NODE_NAME}' to become Ready..."
kctl wait --for=condition=Ready "node/${NODE_NAME}" --timeout=180s

# ------------------------------------------------------------------------------
# 4. Configure OpenYurt YurtHub Static Pod & Node Autonomy on the Edge Node
# ------------------------------------------------------------------------------
log_info "Deploying OpenYurt YurtHub edge proxy & local cache on '${NODE_NAME}'..."
BOOTSTRAP_TOKEN="$("${RUNTIME}" exec "${CONTROL_PLANE_CONTAINER}" kubeadm token create)"

# Create RBAC permissions so YurtHub can proxy and cache edge kubelet/workload requests
cat <<EOF | kctl apply -f -
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: openyurt-yurthub-node-proxier
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: cluster-admin
subjects:
  - kind: Group
    name: system:bootstrappers:kubeadm:default-node-token
    apiGroup: rbac.authorization.k8s.io
  - kind: Group
    name: system:nodes
    apiGroup: rbac.authorization.k8s.io
EOF

"${RUNTIME}" exec -i "${NODE_NAME}" sh -c "mkdir -p /etc/kubernetes/manifests /var/lib/yurthub && cat > /etc/kubernetes/manifests/yurthub.yaml" <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: yurthub
  namespace: kube-system
  labels:
    k8s-app: yurthub
    app.kubernetes.io/name: yurthub
spec:
  hostNetwork: true
  priorityClassName: system-node-critical
  containers:
    - name: yurthub
      image: openyurt/yurthub:v${OPENYURT_VERSION}
      imagePullPolicy: IfNotPresent
      command:
        - yurthub
        - --v=2
        - --bind-address=127.0.0.1
        - --server-addr=https://${CONTROL_PLANE_IP}:6443
        - --node-name=${NODE_NAME}
        - --join-token=${BOOTSTRAP_TOKEN}
        - --working-mode=edge
        - --root-dir=/var/lib/yurthub
        - --nodepool-name=${NODE_POOL}
      livenessProbe:
        httpGet:
          host: 127.0.0.1
          path: /v1/healthz
          port: 10267
        initialDelaySeconds: 30
        periodSeconds: 10
        failureThreshold: 3
      resources:
        requests:
          cpu: 50m
          memory: 64Mi
        limits:
          cpu: 200m
          memory: 256Mi
      securityContext:
        privileged: true
      volumeMounts:
        - name: hub-dir
          mountPath: /var/lib/yurthub
        - name: kubernetes
          mountPath: /etc/kubernetes
  volumes:
    - name: hub-dir
      hostPath:
        path: /var/lib/yurthub
        type: DirectoryOrCreate
    - name: kubernetes
      hostPath:
        path: /etc/kubernetes
        type: Directory
EOF

# Apply OpenYurt labels and autonomy annotation on the node
kctl label node "${NODE_NAME}" \
  "openyurt.io/is-edge-worker=true" \
  "apps.openyurt.io/desired-nodepool=${NODE_POOL}" \
  "workload-tier=edge" \
  --overwrite

kctl annotate node "${NODE_NAME}" \
  "node.openyurt.io/autonomy=${AUTONOMY}" \
  --overwrite

log_info "Waiting for YurtHub static pod, Edge OTel Agent, and Edge Connectivity Tester on '${NODE_NAME}'..."
wait_for_pods "kube-system" "k8s-app=yurthub" "180s" || true
wait_for_pods "observability" "app.kubernetes.io/name=edge-otel-agent" "180s" || true
wait_for_pods "default" "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=edge" "180s" || true

log_ok "Edge node '${NODE_NAME}' joined and configured with OpenYurt!"
echo ""
kctl get node "${NODE_NAME}" -L openyurt.io/is-edge-worker,apps.openyurt.io/nodepool,workload-tier
echo ""
kctl get nodepool "${NODE_POOL}"
