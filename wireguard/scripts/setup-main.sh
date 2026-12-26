#!/usr/bin/env bash
# Deploy the WireGuard L3 Tunnel Hub and Istio Gateway routes on the main cluster
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WIREGUARD_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${WIREGUARD_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kubectl

RUNTIME="$(detect_container_runtime)"
MAIN_CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"

ensure_wg_tunnel_image_loaded "${MAIN_CLUSTER_NAME}"

log_info "Deploying WireGuard L3 Tunnel Hub ('wg-tunnel-hub') and Istio Gateway routes on main cluster..."
kctl apply -f "${WIREGUARD_DIR}/manifests/cloud-wg-hub.yaml"
kctl rollout restart deployment/wg-tunnel-hub -n wg-tunnel >/dev/null 2>&1 || true

wait_for_pods "wg-tunnel" "app.kubernetes.io/name=wg-tunnel,app.kubernetes.io/component=hub" "180s"

# Ensure worker nodes in the main cluster route the WireGuard tunnel subnet (10.100.0.0/24)
# via the control-plane node where wg-tunnel-hub manages wg0
MAIN_CONTROL_PLANE="${MAIN_CLUSTER_NAME}-control-plane"
if "${RUNTIME}" inspect "${MAIN_CONTROL_PLANE}" >/dev/null 2>&1; then
  MAIN_CP_IP="$("${RUNTIME}" inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${MAIN_CONTROL_PLANE}")"
  for node in $("${RUNTIME}" ps --filter "label=io.x-k8s.kind.cluster=${MAIN_CLUSTER_NAME}" --format '{{.Names}}'); do
    if [[ "${node}" != "${MAIN_CONTROL_PLANE}" ]]; then
      "${RUNTIME}" exec "${node}" ip route replace 10.100.0.0/24 via "${MAIN_CP_IP}" || true
    fi
  done
fi

log_ok "WireGuard L3 Tunnel Hub ('wg-tunnel-hub') and Gateway routes are Ready."
