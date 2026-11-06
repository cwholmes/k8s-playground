#!/usr/bin/env bash
# Deploy OpenYurt control plane components (yurt-manager, NodePools, and Edge OTel Agent) to the main cluster
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENYURT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${OPENYURT_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kubectl helm

OPENYURT_VERSION="${OPENYURT_VERSION:-1.5.0}"

# ------------------------------------------------------------------------------
# 1. Label Main Cluster Cloud Nodes for OpenYurt
# ------------------------------------------------------------------------------
log_info "Labeling main cluster cloud nodes for OpenYurt..."
kctl label nodes -l workload-tier=cloud \
  "openyurt.io/is-edge-worker=false" \
  --overwrite

# Assign non-control-plane cloud worker nodes to the OpenYurt 'cloud-pool'
for node in $(kctl get nodes -l 'workload-tier=cloud,!node-role.kubernetes.io/control-plane' -o jsonpath='{.items[*].metadata.name}'); do
  kctl label node "${node}" "apps.openyurt.io/desired-nodepool=cloud-pool" --overwrite
done

# ------------------------------------------------------------------------------
# 2. Install OpenYurt Control Plane (yurt-manager)
# ------------------------------------------------------------------------------
log_info "Configuring OpenYurt Helm repository..."
helm repo add openyurt https://openyurtio.github.io/openyurt-helm --force-update
helm repo update

log_info "Installing OpenYurt yurt-manager (${OPENYURT_VERSION}) in namespace 'kube-system'..."
helm upgrade --install yurt-manager openyurt/yurt-manager \
  --kube-context "$(kube_context)" \
  --namespace kube-system \
  --version "${OPENYURT_VERSION}" \
  -f "${OPENYURT_DIR}/configs/openyurt-values.yaml" \
  --set image.tag="v${OPENYURT_VERSION}" \
  --wait

wait_for_pods "kube-system" "app.kubernetes.io/name=yurt-manager" "180s"

# ------------------------------------------------------------------------------
# 3. Apply Default OpenYurt NodePools, Edge OTel Agent & Edge Connectivity Tester
# ------------------------------------------------------------------------------
log_info "Applying OpenYurt NodePools (cloud-pool, edge-pool), Edge OTel Agent, and Edge Connectivity Tester..."
kctl apply -f "${OPENYURT_DIR}/manifests/nodepools.yaml"
kctl apply -f "${OPENYURT_DIR}/manifests/edge-otel-agent.yaml"
kctl apply -f "${OPENYURT_DIR}/manifests/samples/conn-tester-edge.yaml"
log_ok "OpenYurt control plane and NodePools are Ready."
