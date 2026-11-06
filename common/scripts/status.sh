#!/usr/bin/env bash
# Display the status of the common main cluster services and Kubernetes Gateway
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${COMMON_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kubectl

log_info "=== Cluster Nodes ==="
kctl get nodes -o wide -L workload-tier

echo ""
log_info "=== Kubernetes Gateway & Routes ==="
kctl get gateway -n istio-ingress
kctl get httproute,grpcroute -A

echo ""
log_info "=== Common Cloud Platform Services ==="
kctl get pods -n istio-system
kctl get pods -n istio-ingress
kctl get pods -n openbao
kctl get pods -n observability -o wide
kctl get pods,svc -n default -l "app.kubernetes.io/name=conn-tester" -o wide
