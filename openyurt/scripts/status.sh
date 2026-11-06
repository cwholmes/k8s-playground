#!/usr/bin/env bash
# Display the status of OpenYurt NodePools, edge nodes, and OpenYurt control plane / edge pods
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENYURT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${OPENYURT_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kubectl

echo ""
log_info "=== OpenYurt Node Roles & Labels ==="
kctl get nodes -o wide -L openyurt.io/is-edge-worker,apps.openyurt.io/desired-nodepool,workload-tier

echo ""
log_info "=== OpenYurt NodePools ==="
kctl get nodepools -o wide || true

echo ""
log_info "=== OpenYurt Control Plane & Edge Agents ==="
kctl get pods -n kube-system -l "app.kubernetes.io/name=yurt-manager" -o wide
kctl get pods -n kube-system -l "k8s-app=yurthub" -o wide
kctl get yurtappset -A || true
kctl get pods -n default -l "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=edge" -o wide || true
