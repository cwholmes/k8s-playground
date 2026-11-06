#!/usr/bin/env bash
# Run end-to-end checks for the istio-tunnel profile (Cloud Tunnel Server, Edge Istio Gateway, Main <-> Edge connectivity)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ISTIO_TUNNEL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${ISTIO_TUNNEL_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kind kubectl jq

MAIN_CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"
GATEWAY_HTTP_PORT="${GATEWAY_HTTP_PORT:-8080}"

log_info "Checking Main Cluster Cloud Tunnel Server ('edge-tunnel-server')..."
wait_for_pods "edge-tunnel" "app.kubernetes.io/name=edge-tunnel-server" "120s"

EDGE_CLUSTERS="$(kind get clusters 2>/dev/null | grep -vx "${MAIN_CLUSTER_NAME}" || true)"
if [[ -z "${EDGE_CLUSTERS}" ]]; then
  log_warn "No standalone edge kind clusters currently exist. Run 'mise run add-edge -- --profile istio-tunnel' to add an edge cluster."
  exit 0
fi

for cluster in ${EDGE_CLUSTERS}; do
  log_info "Verifying standalone edge cluster '${cluster}' components..."
  kubectl --context "kind-${cluster}" wait --for=condition=Ready pod -n istio-ingress -l "gateway.networking.k8s.io/gateway-name=edge-gateway" --timeout=120s
  kubectl --context "kind-${cluster}" wait --for=condition=Ready pod -n edge-tunnel -l "app.kubernetes.io/name=edge-tunnel-client" --timeout=120s
  kubectl --context "kind-${cluster}" wait --for=condition=Ready pod -n default -l "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=edge" --timeout=120s
  log_ok "Edge cluster '${cluster}' Istio Gateway, Reverse Tunnel Client, and conn-tester-edge are Ready."
done

log_info "Testing Host -> Main Istio Gateway -> Reverse Tunnel -> Edge Istio Gateway -> conn-tester-edge (/ping)..."
DIRECT_EDGE_RESP="$(curl -fsS \
  -H "Host: edge.127.0.0.1.nip.io" \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/ping")"

if [[ "$(echo "${DIRECT_EDGE_RESP}" | jq -r '.status')" == "ok" ]] && \
   [[ "$(echo "${DIRECT_EDGE_RESP}" | jq -r '.workload_tier')" == "edge" ]]; then
  log_ok "Direct Gateway -> Tunnel -> Edge Istio Gateway /ping succeeded (edge instance=$(echo "${DIRECT_EDGE_RESP}" | jq -r '.instance_hostname'), node=$(echo "${DIRECT_EDGE_RESP}" | jq -r '.node_name'))."
else
  log_err "Direct Gateway -> Tunnel -> Edge /ping failed: ${DIRECT_EDGE_RESP}"
  exit 1
fi

log_info "Testing Main -> Edge connectivity via conn-tester-main /proxy (Main Cluster -> Tunnel -> Edge Istio Gateway -> conn-tester-edge)..."
MAIN_TO_EDGE_RESP="$(curl -fsS -X POST \
  -H "Host: conn-tester.127.0.0.1.nip.io" \
  -H "Content-Type: application/json" \
  -d '{"service":"conn-tester-edge","namespace":"default","port":8080,"path":"/ping","method":"GET"}' \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/proxy")"

if [[ "$(echo "${MAIN_TO_EDGE_RESP}" | jq -r '.success')" == "true" ]] && \
   [[ "$(echo "${MAIN_TO_EDGE_RESP}" | jq -r '.response.json_body.workload_tier')" == "edge" ]]; then
  log_ok "Main -> Edge connectivity verified over tunnel (edge instance=$(echo "${MAIN_TO_EDGE_RESP}" | jq -r '.response.json_body.instance_hostname'), node=$(echo "${MAIN_TO_EDGE_RESP}" | jq -r '.response.json_body.node_name'), latency=$(echo "${MAIN_TO_EDGE_RESP}" | jq -r '.latency_ms')ms)."
else
  log_err "Main -> Edge connectivity test failed: ${MAIN_TO_EDGE_RESP}"
  exit 1
fi

log_info "Testing Edge -> Main connectivity via conn-tester-edge /proxy (Edge Cluster -> Main Istio Gateway -> conn-tester-main)..."
EDGE_TO_MAIN_RESP="$(curl -fsS -X POST \
  -H "Host: conn-tester.127.0.0.1.nip.io" \
  -H "Content-Type: application/json" \
  -d '{"service":"conn-tester-edge","namespace":"default","port":8080,"path":"/proxy","method":"POST","body":"{\"service\":\"conn-tester-main\",\"namespace\":\"default\",\"port\":8080,\"path\":\"/ping\",\"method\":\"GET\"}"}' \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/proxy")"

if [[ "$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.success')" == "true" ]] && \
   [[ "$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.response.json_body.success')" == "true" ]] && \
   [[ "$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.response.json_body.response.json_body.workload_tier')" == "cloud" ]]; then
  log_ok "Edge -> Main connectivity verified over Istio Gateway (cloud instance=$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.response.json_body.response.json_body.instance_hostname'), node=$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.response.json_body.response.json_body.node_name'))."
else
  log_err "Edge -> Main connectivity test failed: ${EDGE_TO_MAIN_RESP}"
  exit 1
fi
