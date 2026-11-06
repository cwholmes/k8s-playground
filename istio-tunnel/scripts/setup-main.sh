#!/usr/bin/env bash
# Deploy the Cloud Reverse Tunnel Server and Istio Edge Tunnel Routing on the main cluster
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ISTIO_TUNNEL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${ISTIO_TUNNEL_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kubectl

log_info "Deploying Cloud Reverse Tunnel Server ('edge-tunnel-server') and Istio Gateway routes on main cluster..."
kctl apply -f "${ISTIO_TUNNEL_DIR}/manifests/cloud-tunnel-server.yaml"

wait_for_pods "edge-tunnel" "app.kubernetes.io/name=edge-tunnel-server" "180s"
log_ok "Cloud Reverse Tunnel Server and Istio edge tunnel routes are Ready."
