#!/usr/bin/env bash
# Deploy the Headscale control plane, Tailscale Hub subnet router, and Istio Gateway routes on the main cluster
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAILSCALE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${TAILSCALE_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kubectl jq

RUNTIME="$(detect_container_runtime)"
MAIN_CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"
MAIN_CONTROL_PLANE="${MAIN_CLUSTER_NAME}-control-plane"
HEADSCALE_IMAGE="${HEADSCALE_IMAGE:-headscale/headscale:0.29.9}"
TAILSCALE_IMAGE="${TAILSCALE_IMAGE:-tailscale/tailscale:v1.80.3}"
HEADSCALE_USER="${HEADSCALE_USER:-k8s-edge}"

if ! "${RUNTIME}" inspect "${MAIN_CONTROL_PLANE}" >/dev/null 2>&1; then
  log_err "Main cluster control-plane container '${MAIN_CONTROL_PLANE}' is not running."
  exit 1
fi

MAIN_CONTROL_PLANE_IP="$("${RUNTIME}" inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${MAIN_CONTROL_PLANE}")"
HEADSCALE_URL="http://${MAIN_CONTROL_PLANE_IP}:30880"

# ------------------------------------------------------------------------------
# 1. Configure & Deploy Headscale Control Server on Main Cluster
# ------------------------------------------------------------------------------
log_info "Configuring Headscale control plane (server_url: ${HEADSCALE_URL}) in namespace 'tailscale'..."
kctl create namespace tailscale --dry-run=client -o yaml | kctl apply -f -

cat <<EOF | kctl apply -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: headscale-config
  namespace: tailscale
data:
  config.yaml: |
    server_url: ${HEADSCALE_URL}
    listen_addr: 0.0.0.0:8080
    metrics_listen_addr: 0.0.0.0:9090
    grpc_listen_addr: 127.0.0.1:50443
    grpc_allow_insecure: false

    noise:
      private_key_path: /var/lib/headscale/noise_private.key

    prefixes:
      v4: 100.64.0.0/10
      v6: fd7a:115c:a1e0::/48
      allocation: sequential

    derp:
      server:
        enabled: false
      urls:
        - https://controlplane.tailscale.com/derpmap/default
      paths: []
      auto_update_enabled: true
      update_frequency: 24h

    disable_check_updates: true
    node:
      ephemeral:
        inactivity_timeout: 30m

    database:
      type: sqlite
      sqlite:
        path: /var/lib/headscale/db.sqlite
        write_ahead_log: true

    log:
      format: text
      level: info

    policy:
      mode: file
      path: /etc/headscale/policy.json

    dns:
      magic_dns: false
      base_domain: k8s-edge.internal
      override_local_dns: false
      nameservers:
        global: []
      search_domains: []
      extra_records: []

    unix_socket: /var/run/headscale/headscale.sock
    unix_socket_permission: "0770"
  policy.json: |
    {
      "autoApprovers": {
        "routes": {
          "10.244.0.0/16": ["${HEADSCALE_USER}@"],
          "10.96.0.0/12": ["${HEADSCALE_USER}@"],
          "10.245.0.0/16": ["${HEADSCALE_USER}@"],
          "10.246.0.0/16": ["${HEADSCALE_USER}@"],
          "10.247.0.0/16": ["${HEADSCALE_USER}@"],
          "10.248.0.0/16": ["${HEADSCALE_USER}@"],
          "10.249.0.0/16": ["${HEADSCALE_USER}@"],
          "10.250.0.0/16": ["${HEADSCALE_USER}@"],
          "10.251.0.0/16": ["${HEADSCALE_USER}@"],
          "10.252.0.0/16": ["${HEADSCALE_USER}@"],
          "10.253.0.0/16": ["${HEADSCALE_USER}@"],
          "10.254.0.0/16": ["${HEADSCALE_USER}@"]
        }
      },
      "acls": [
        {
          "action": "accept",
          "src": ["*"],
          "dst": ["*:*"]
        }
      ]
    }
EOF

log_info "Deploying Headscale control plane ('headscale') and Istio Gateway routes on main cluster..."
kctl apply -f "${TAILSCALE_DIR}/manifests/headscale-server.yaml"
if [[ "${HEADSCALE_IMAGE}" != "headscale/headscale:0.29.9" ]]; then
  kctl set image deployment/headscale -n tailscale "headscale=${HEADSCALE_IMAGE}"
fi

wait_for_pods "tailscale" "app.kubernetes.io/name=headscale,app.kubernetes.io/component=control-plane" "180s"

# Wait for Headscale's local UNIX socket CLI to become responsive
retries=30
while [[ ${retries} -gt 0 ]]; do
  if kctl exec -n tailscale deployment/headscale -- headscale users list -o json >/dev/null 2>&1; then
    break
  fi
  sleep 2
  retries=$((retries - 1))
done

if [[ ${retries} -eq 0 ]]; then
  log_err "Headscale CLI did not become responsive in time."
  exit 1
fi
log_ok "Headscale control plane is Ready (${HEADSCALE_URL})."

# ------------------------------------------------------------------------------
# 2. Ensure Headscale User & Reusable Pre-Auth Key Exist
# ------------------------------------------------------------------------------
USER_ID="$(kctl exec -n tailscale deployment/headscale -- headscale users list -o json | jq -r --arg u "${HEADSCALE_USER}" '. // [] | .[] | select(.name == $u) | .id' | head -n1)"
if [[ -z "${USER_ID}" ]]; then
  log_info "Creating Headscale user '${HEADSCALE_USER}'..."
  kctl exec -n tailscale deployment/headscale -- headscale users create "${HEADSCALE_USER}" >/dev/null
  USER_ID="$(kctl exec -n tailscale deployment/headscale -- headscale users list -o json | jq -r --arg u "${HEADSCALE_USER}" '. // [] | .[] | select(.name == $u) | .id' | head -n1)"
fi

if [[ -z "${USER_ID}" ]]; then
  log_err "Failed to determine Headscale user ID for '${HEADSCALE_USER}'."
  exit 1
fi

log_info "Creating reusable Headscale pre-authentication key for user '${HEADSCALE_USER}' (id=${USER_ID})..."
PREAUTH_KEY="$(kctl exec -n tailscale deployment/headscale -- headscale preauthkeys create --user "${USER_ID}" --reusable --expiration 720h -o json | jq -r '.key')"

if [[ -z "${PREAUTH_KEY}" || "${PREAUTH_KEY}" == "null" ]]; then
  log_err "Failed to generate Headscale pre-authentication key."
  exit 1
fi

kctl create secret generic tailscale-auth \
  -n tailscale \
  --from-literal="TS_AUTHKEY=${PREAUTH_KEY}" \
  --from-literal="HEADSCALE_URL=${HEADSCALE_URL}" \
  --from-literal="HEADSCALE_USER=${HEADSCALE_USER}" \
  --from-literal="HEADSCALE_USER_ID=${USER_ID}" \
  --dry-run=client -o yaml | kctl apply -f -

# Remove any stale 'k8s-main' node registration before starting tailscale-hub
STALE_MAIN_IDS="$(kctl exec -n tailscale deployment/headscale -- headscale nodes list -o json | jq -r '. // [] | .[] | select(.given_name == "k8s-main" or .name == "k8s-main") | .id')"
for stale_id in ${STALE_MAIN_IDS}; do
  kctl exec -n tailscale deployment/headscale -- headscale nodes delete --identifier "${stale_id}" --force >/dev/null 2>&1 || true
done

# ------------------------------------------------------------------------------
# 3. Deploy Tailscale Hub Subnet Router ('tailscale-hub') on Main Cluster
# ------------------------------------------------------------------------------
log_info "Deploying Tailscale Hub Subnet Router ('tailscale-hub') advertising main CIDRs (10.244.0.0/16, 10.96.0.0/12)..."
cat <<EOF | kctl apply -f -
apiVersion: apps/v1
kind: Deployment
metadata:
  name: tailscale-hub
  namespace: tailscale
  labels:
    app.kubernetes.io/name: tailscale
    app.kubernetes.io/component: hub
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app.kubernetes.io/name: tailscale
      app.kubernetes.io/component: hub
  template:
    metadata:
      labels:
        app.kubernetes.io/name: tailscale
        app.kubernetes.io/component: hub
    spec:
      hostNetwork: true
      dnsPolicy: ClusterFirstWithHostNet
      nodeSelector:
        node-role.kubernetes.io/control-plane: ""
      tolerations:
        - key: node-role.kubernetes.io/control-plane
          operator: Exists
          effect: NoSchedule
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
              value: "k8s-main"
            - name: TS_AUTH_ONCE
              value: "true"
            - name: TS_AUTHKEY
              valueFrom:
                secretKeyRef:
                  name: tailscale-auth
                  key: TS_AUTHKEY
            - name: TS_ROUTES
              value: "10.244.0.0/16,10.96.0.0/12"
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

kctl rollout restart deployment/tailscale-hub -n tailscale >/dev/null 2>&1 || true
wait_for_pods "tailscale" "app.kubernetes.io/name=tailscale,app.kubernetes.io/component=hub" "180s"

# Wait for 'k8s-main' node to register with Headscale and approve advertised main cluster CIDRs
MAIN_NODE_ID=""
MAIN_TAILSCALE_IP=""
retries=30
while [[ ${retries} -gt 0 ]]; do
  NODES_JSON="$(kctl exec -n tailscale deployment/headscale -- headscale nodes list -o json 2>/dev/null || echo '[]')"
  MAIN_NODE_ID="$(echo "${NODES_JSON}" | jq -r '. // [] | .[] | select(.given_name == "k8s-main" or .name == "k8s-main") | .id' | head -n1)"
  MAIN_TAILSCALE_IP="$(echo "${NODES_JSON}" | jq -r '. // [] | .[] | select(.given_name == "k8s-main" or .name == "k8s-main") | .ip_addresses[] | select(startswith("100."))' | head -n1)"
  if [[ -n "${MAIN_NODE_ID}" && -n "${MAIN_TAILSCALE_IP}" ]]; then
    break
  fi
  sleep 2
  retries=$((retries - 1))
done

if [[ -z "${MAIN_NODE_ID}" || -z "${MAIN_TAILSCALE_IP}" ]]; then
  log_err "tailscale-hub ('k8s-main') did not register with Headscale in time."
  exit 1
fi

log_info "Approving main cluster subnet routes (10.244.0.0/16,10.96.0.0/12) for Headscale node id=${MAIN_NODE_ID} (${MAIN_TAILSCALE_IP})..."
kctl exec -n tailscale deployment/headscale -- headscale nodes approve-routes \
  --identifier "${MAIN_NODE_ID}" \
  --routes "10.244.0.0/16,10.96.0.0/12" >/dev/null

# Ensure worker nodes in the main cluster route the Tailscale CGNAT mesh range (100.64.0.0/10)
# via the control-plane node where tailscale-hub manages tailscale0
for node in $("${RUNTIME}" ps --filter "label=io.x-k8s.kind.cluster=${MAIN_CLUSTER_NAME}" --format '{{.Names}}'); do
  if [[ "${node}" != "${MAIN_CONTROL_PLANE}" ]]; then
    "${RUNTIME}" exec "${node}" ip route replace 100.64.0.0/10 via "${MAIN_CONTROL_PLANE_IP}" || true
  fi
done

log_ok "Headscale control plane and Tailscale Hub ('k8s-main' @ ${MAIN_TAILSCALE_IP}) are Ready."
