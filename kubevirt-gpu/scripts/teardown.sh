#!/usr/bin/env bash
# Tear down all real VM edge clusters (Lima VMs) for the kubevirt-gpu profile
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROFILE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${PROFILE_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

export CLUSTER_PROVIDER="${CLUSTER_PROVIDER:-lima}"
require_tools limactl

KARMADA_KUBECONFIG="${KARMADA_KUBECONFIG:-${HOME}/.kube/karmada-apiserver.config}"

for vm in $(limactl list -q 2>/dev/null | grep -E '^k8s-edge-' || true); do
  log_info "Deleting edge Lima VM '${vm}'..."
  limactl delete -f "${vm}"
  remove_lima_kubeconfig "lima-${vm}"
done

rm -f "${KARMADA_KUBECONFIG}"
log_ok "All 'kubevirt-gpu' edge Lima VMs have been torn down."
