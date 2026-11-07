#!/usr/bin/env bash
# Run end-to-end checks for the wireguard profile (WireGuard Hub & Spoke APIs, L3 Pod-to-Pod routing, Main <-> Edge connectivity)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WIREGUARD_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${WIREGUARD_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kind kubectl jq

MAIN_CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"
GATEWAY_HTTP_PORT="${GATEWAY_HTTP_PORT:-8080}"

log_info "Checking Main Cluster WireGuard L3 Tunnel Hub ('wg-tunnel-hub')..."
wait_for_pods "wg-tunnel" "app.kubernetes.io/name=wg-tunnel,app.kubernetes.io/component=hub" "120s"

log_info "Verifying WireGuard Hub HTTP API via Istio Gateway (wg-tunnel.127.0.0.1.nip.io)..."
WG_HUB_STATUS="$(curl -fsS \
  -H "Host: wg-tunnel.127.0.0.1.nip.io" \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/status")"

if [[ "$(echo "${WG_HUB_STATUS}" | jq -r '.status')" == "ok" ]] && \
   [[ "$(echo "${WG_HUB_STATUS}" | jq -r '.interface.interface')" == "wg0" ]]; then
  log_ok "WireGuard Hub API is healthy (interface=$(echo "${WG_HUB_STATUS}" | jq -r '.interface.interface'), address=$(echo "${WG_HUB_STATUS}" | jq -r '.interface.address'), mode=$(echo "${WG_HUB_STATUS}" | jq -r '.interface.mode'), peers=$(echo "${WG_HUB_STATUS}" | jq -r '.peers | length'))."
else
  log_err "WireGuard Hub API check failed: ${WG_HUB_STATUS}"
  exit 1
fi

EDGE_CLUSTERS="$(kind get clusters 2>/dev/null | grep -vx "${MAIN_CLUSTER_NAME}" || true)"
if [[ -z "${EDGE_CLUSTERS}" ]]; then
  log_warn "No standalone edge kind clusters currently exist. Run 'mise run add-edge -- --profile wireguard' to add an edge cluster."
  exit 0
fi

FIRST_EDGE_CLUSTER=""
for cluster in ${EDGE_CLUSTERS}; do
  if [[ -z "${FIRST_EDGE_CLUSTER}" ]]; then
    FIRST_EDGE_CLUSTER="${cluster}"
  fi
  log_info "Verifying standalone edge cluster '${cluster}' components..."
  kubectl --context "kind-${cluster}" wait --for=condition=Ready pod -n wg-tunnel -l "app.kubernetes.io/name=wg-tunnel,app.kubernetes.io/component=spoke" --timeout=120s
  kubectl --context "kind-${cluster}" wait --for=condition=Ready pod -n default -l "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=edge" --timeout=120s
  log_ok "Edge cluster '${cluster}' WireGuard Spoke and conn-tester-edge are Ready."
done

# Wait up to 30s for the spoke to register with the hub if it just started
retries=15
while [[ ${retries} -gt 0 ]]; do
  PEER_COUNT="$(curl -fsS -H "Host: wg-tunnel.127.0.0.1.nip.io" "http://127.0.0.1:${GATEWAY_HTTP_PORT}/status" | jq -r '.peers | length')"
  if [[ "${PEER_COUNT}" -ge 1 ]]; then
    break
  fi
  sleep 2
  retries=$((retries - 1))
done

if [[ "${PEER_COUNT:-0}" -lt 1 ]]; then
  log_err "Expected at least 1 registered WireGuard spoke peer on wg-tunnel-hub, got ${PEER_COUNT:-0}"
  exit 1
fi
log_ok "WireGuard Hub has ${PEER_COUNT} registered edge cluster peer(s) and active L3 kernel routes."

EDGE_POD_IP="$(kubectl --context "kind-${FIRST_EDGE_CLUSTER}" get pod -n default -l "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=edge" -o jsonpath='{.items[0].status.podIP}')"
log_info "Testing direct Layer 3 Pod-to-Pod connectivity across WireGuard tunnel (conn-tester-main -> Edge Pod IP ${EDGE_POD_IP}:8080)..."
L3_DIRECT_RESP="$(curl -fsS -X POST \
  -H "Host: conn-tester.127.0.0.1.nip.io" \
  -H "Content-Type: application/json" \
  -d "{\"host\":\"${EDGE_POD_IP}\",\"port\":8080,\"path\":\"/ping\",\"method\":\"GET\"}" \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/proxy")"

if [[ "$(echo "${L3_DIRECT_RESP}" | jq -r '.success')" == "true" ]] && \
   [[ "$(echo "${L3_DIRECT_RESP}" | jq -r '.response.json_body.workload_tier')" == "edge" ]]; then
  log_ok "Direct L3 Pod-to-Pod routing verified over wg0 (${EDGE_POD_IP}:8080 -> instance=$(echo "${L3_DIRECT_RESP}" | jq -r '.response.json_body.instance_hostname'), latency=$(echo "${L3_DIRECT_RESP}" | jq -r '.latency_ms')ms)."
else
  log_err "Direct L3 Pod-to-Pod connectivity check failed: ${L3_DIRECT_RESP}"
  exit 1
fi

log_info "Testing Host -> Main Istio Gateway -> WireGuard L3 Tunnel -> conn-tester-edge (/ping)..."
DIRECT_EDGE_RESP="$(curl -fsS \
  -H "Host: edge.127.0.0.1.nip.io" \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/ping")"

if [[ "$(echo "${DIRECT_EDGE_RESP}" | jq -r '.status')" == "ok" ]] && \
   [[ "$(echo "${DIRECT_EDGE_RESP}" | jq -r '.workload_tier')" == "edge" ]]; then
  log_ok "Direct Gateway -> WireGuard L3 Tunnel -> Edge /ping succeeded (edge instance=$(echo "${DIRECT_EDGE_RESP}" | jq -r '.instance_hostname'), node=$(echo "${DIRECT_EDGE_RESP}" | jq -r '.node_name'))."
else
  log_err "Direct Gateway -> WireGuard L3 Tunnel -> Edge /ping failed: ${DIRECT_EDGE_RESP}"
  exit 1
fi

log_info "Testing Main -> Edge service connectivity via conn-tester-main /proxy (conn-tester-edge.default.svc.cluster.local)..."
MAIN_TO_EDGE_RESP="$(curl -fsS -X POST \
  -H "Host: conn-tester.127.0.0.1.nip.io" \
  -H "Content-Type: application/json" \
  -d '{"service":"conn-tester-edge","namespace":"default","port":8080,"path":"/ping","method":"GET"}' \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/proxy")"

if [[ "$(echo "${MAIN_TO_EDGE_RESP}" | jq -r '.success')" == "true" ]] && \
   [[ "$(echo "${MAIN_TO_EDGE_RESP}" | jq -r '.response.json_body.workload_tier')" == "edge" ]]; then
  log_ok "Main -> Edge service connectivity verified over WireGuard L3 tunnel (edge instance=$(echo "${MAIN_TO_EDGE_RESP}" | jq -r '.response.json_body.instance_hostname'), node=$(echo "${MAIN_TO_EDGE_RESP}" | jq -r '.response.json_body.node_name'), latency=$(echo "${MAIN_TO_EDGE_RESP}" | jq -r '.latency_ms')ms)."
else
  log_err "Main -> Edge service connectivity test failed: ${MAIN_TO_EDGE_RESP}"
  exit 1
fi

log_info "Testing Edge -> Main connectivity via conn-tester-edge /proxy over WireGuard L3 tunnel..."
EDGE_TO_MAIN_RESP="$(curl -fsS -X POST \
  -H "Host: conn-tester.127.0.0.1.nip.io" \
  -H "Content-Type: application/json" \
  -d '{"service":"conn-tester-edge","namespace":"default","port":8080,"path":"/proxy","method":"POST","body":"{\"service\":\"conn-tester-main\",\"namespace\":\"default\",\"port\":8080,\"path\":\"/ping\",\"method\":\"GET\"}"}' \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/proxy")"

if [[ "$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.success')" == "true" ]] && \
   [[ "$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.response.json_body.success')" == "true" ]] && \
   [[ "$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.response.json_body.response.json_body.workload_tier')" == "cloud" ]]; then
  log_ok "Edge -> Main connectivity verified over WireGuard L3 tunnel (cloud instance=$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.response.json_body.response.json_body.instance_hostname'), node=$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.response.json_body.response.json_body.node_name'))."
else
  log_err "Edge -> Main connectivity test failed: ${EDGE_TO_MAIN_RESP}"
  exit 1
fi
