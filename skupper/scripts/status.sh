#!/usr/bin/env bash
# Display the status of the Skupper Cloud Hub Site and all linked standalone edge kind clusters
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKUPPER_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${SKUPPER_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kind kubectl

MAIN_CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"

echo ""
log_info "=== Main Cluster Skupper Hub Site & Exposed VAN Services (namespace: default) ==="
kctl get cm skupper-site -n default -o yaml 2>/dev/null | grep -E "name:|ingress:" || true
kctl get pods,svc -n default -o wide || true

EDGE_CLUSTERS="$(kind get clusters 2>/dev/null | grep -vx "${MAIN_CLUSTER_NAME}" || true)"
if [[ -z "${EDGE_CLUSTERS}" ]]; then
  echo ""
  log_warn "No standalone Skupper edge kind clusters currently exist. Run 'mise run add-edge -- --profile skupper' to create one."
  exit 0
fi

for cluster in ${EDGE_CLUSTERS}; do
  echo ""
  log_info "=== Standalone Skupper Edge Kind Cluster: ${cluster} (context: kind-${cluster}) ==="
  kubectl --context "kind-${cluster}" get nodes -o wide -L workload-tier,k8s-playground.io/edge-pool || true
  kubectl --context "kind-${cluster}" get pods,svc -n default -o wide || true
  kubectl --context "kind-${cluster}" get secrets -n default -l "skupper.io/type=connection-token" || true
  kubectl --context "kind-${cluster}" get pods -n observability -o wide || true
done
