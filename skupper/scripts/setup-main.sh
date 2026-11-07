#!/usr/bin/env bash
# Deploy the Skupper Site Controller, Cloud Hub Site, and VAN Service Exposure on the main cluster
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKUPPER_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${SKUPPER_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kubectl jq

RUNTIME="$(detect_container_runtime)"
MAIN_CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"
MAIN_CONTROL_PLANE="${MAIN_CLUSTER_NAME}-control-plane"

MAIN_CONTROL_PLANE_IP="$("${RUNTIME}" inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${MAIN_CONTROL_PLANE}")"

# ------------------------------------------------------------------------------
# 1. Deploy Skupper Site Controller in 'default' namespace
# ------------------------------------------------------------------------------
log_info "Deploying Skupper Site Controller on main cluster '${MAIN_CLUSTER_NAME}'..."
kctl apply -f "${SKUPPER_DIR}/manifests/skupper-site-controller.yaml"
wait_for_pods "default" "application=skupper-site-controller" "180s"

# ------------------------------------------------------------------------------
# 2. Initialize Main Cloud Skupper Site (NodePort ingress on control-plane IP)
# ------------------------------------------------------------------------------
log_info "Initializing Skupper site 'cloud-main' (ingress-host: ${MAIN_CONTROL_PLANE_IP})..."
cat <<EOF | kctl apply -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: skupper-site
  namespace: default
data:
  name: cloud-main
  ingress: "nodeport"
  ingress-host: "${MAIN_CONTROL_PLANE_IP}"
  router-ingress-host: "${MAIN_CONTROL_PLANE_IP}"
  controller-ingress-host: "${MAIN_CONTROL_PLANE_IP}"
  console: "false"
  flow-collector: "false"
  service-sync: "true"
EOF

wait_for_pods "default" "application=skupper-router" "180s"
wait_for_pods "default" "application=skupper" "180s"
log_ok "Skupper router and service controller are Ready on '${MAIN_CLUSTER_NAME}'."

# ------------------------------------------------------------------------------
# 3. Expose conn-tester-main across the Skupper Virtual Application Network (VAN)
# ------------------------------------------------------------------------------
log_info "Exposing 'conn-tester-main' across the Skupper Virtual Application Network..."
if kctl get svc conn-tester-main -n default >/dev/null 2>&1; then
  if [[ -z "$(kctl get svc conn-tester-main -n default -o jsonpath='{.metadata.annotations.internal\.skupper\.io/controlled}' 2>/dev/null || true)" ]]; then
    kctl delete svc conn-tester-main -n default --ignore-not-found=true
  fi
fi

kctl annotate deployment conn-tester-main -n default \
  "skupper.io/proxy=http" \
  "skupper.io/address=conn-tester-main" \
  "skupper.io/port=8080" \
  --overwrite

# Wait for Skupper service-controller to create the VAN-backed Service/conn-tester-main
retries=30
while [[ ${retries} -gt 0 ]]; do
  if kctl get svc conn-tester-main -n default >/dev/null 2>&1; then
    break
  fi
  sleep 2
  retries=$((retries - 1))
done

# ------------------------------------------------------------------------------
# 4. Generate a Skupper Connection Token Secret for Edge Sites
# ------------------------------------------------------------------------------
log_info "Requesting Skupper connection token ('skupper-edge-token') for edge clusters..."
cat <<EOF | kctl apply -f -
apiVersion: v1
kind: Secret
metadata:
  name: skupper-edge-token
  namespace: default
  labels:
    skupper.io/type: connection-token-request
EOF

retries=30
while [[ ${retries} -gt 0 ]]; do
  TOKEN_TYPE="$(kctl get secret skupper-edge-token -n default -o jsonpath='{.metadata.labels.skupper\.io/type}' 2>/dev/null || true)"
  if [[ "${TOKEN_TYPE}" == "connection-token" ]]; then
    break
  fi
  sleep 2
  retries=$((retries - 1))
done

# ------------------------------------------------------------------------------
# 5. Apply Gateway HTTPRoute for Edge VAN Traffic (edge.127.0.0.1.nip.io)
# ------------------------------------------------------------------------------
kctl apply -f "${SKUPPER_DIR}/manifests/edge-route.yaml"
log_ok "Skupper Cloud Hub site 'cloud-main' and connection token are Ready."
