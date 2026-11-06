#!/usr/bin/env bash
# Run OpenYurt-specific end-to-end checks (NodePools, edge nodes, and YurtAppSet workload deployment)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENYURT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${OPENYURT_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kubectl jq

GATEWAY_HTTP_PORT="${GATEWAY_HTTP_PORT:-8080}"

log_info "Checking OpenYurt cluster nodes and NodePools..."
kctl get nodes -L openyurt.io/is-edge-worker,apps.openyurt.io/desired-nodepool
kctl get nodepools

EDGE_COUNT="$(kctl get nodes -l openyurt.io/is-edge-worker=true --no-headers 2>/dev/null | wc -l | tr -d ' ')"
if [[ "${EDGE_COUNT}" -eq 0 ]]; then
  log_warn "No OpenYurt edge nodes currently joined. Run 'mise run add-edge -- --profile openyurt' to add an OpenYurt edge node."
else
  log_ok "Found ${EDGE_COUNT} OpenYurt edge node(s)."
  ensure_conn_tester_image_loaded

  log_info "Deploying sample OpenYurt YurtAppSet workloads ('edge-sensor-simulator' and 'conn-tester-edge') to 'edge-pool'..."
  kctl apply -f "${OPENYURT_DIR}/manifests/samples/edge-workload.yaml"
  kctl apply -f "${OPENYURT_DIR}/manifests/samples/conn-tester-edge.yaml"
  wait_for_pods "default" "app=edge-sensor-simulator" "120s"
  wait_for_pods "default" "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=edge" "120s"
  log_ok "Sample edge workloads are running on OpenYurt edge node(s)."

  log_info "Testing Main -> Edge connectivity (conn-tester-main -> conn-tester-edge /ping)..."
  MAIN_TO_EDGE_RESP="$(curl -fsS -X POST \
    -H "Host: conn-tester.127.0.0.1.nip.io" \
    -H "Content-Type: application/json" \
    -d '{"service":"conn-tester-edge","namespace":"default","port":8080,"path":"/ping","method":"GET"}' \
    "http://127.0.0.1:${GATEWAY_HTTP_PORT}/proxy")"

  if [[ "$(echo "${MAIN_TO_EDGE_RESP}" | jq -r '.success')" == "true" ]] && \
     [[ "$(echo "${MAIN_TO_EDGE_RESP}" | jq -r '.response.json_body.workload_tier')" == "edge" ]]; then
    log_ok "Main -> Edge connectivity verified (edge instance=$(echo "${MAIN_TO_EDGE_RESP}" | jq -r '.response.json_body.instance_hostname'), node=$(echo "${MAIN_TO_EDGE_RESP}" | jq -r '.response.json_body.node_name'), latency=$(echo "${MAIN_TO_EDGE_RESP}" | jq -r '.latency_ms')ms)."
  else
    log_err "Main -> Edge connectivity test failed: ${MAIN_TO_EDGE_RESP}"
    exit 1
  fi

  log_info "Testing Edge -> Main connectivity (conn-tester-edge -> conn-tester-main /ping)..."
  EDGE_TO_MAIN_RESP="$(curl -fsS -X POST \
    -H "Host: conn-tester.127.0.0.1.nip.io" \
    -H "Content-Type: application/json" \
    -d '{"service":"conn-tester-edge","namespace":"default","port":8080,"path":"/proxy","method":"POST","body":"{\"service\":\"conn-tester-main\",\"namespace\":\"default\",\"port\":8080,\"path\":\"/ping\",\"method\":\"GET\"}"}' \
    "http://127.0.0.1:${GATEWAY_HTTP_PORT}/proxy")"

  if [[ "$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.success')" == "true" ]] && \
     [[ "$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.response.json_body.success')" == "true" ]] && \
     [[ "$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.response.json_body.response.json_body.workload_tier')" == "cloud" ]]; then
    log_ok "Edge -> Main connectivity verified (cloud instance=$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.response.json_body.response.json_body.instance_hostname'), node=$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.response.json_body.response.json_body.node_name'))."
  else
    log_err "Edge -> Main connectivity test failed: ${EDGE_TO_MAIN_RESP}"
    exit 1
  fi
fi
