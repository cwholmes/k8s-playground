#!/usr/bin/env bash
# Run end-to-end checks for the tailscale profile (Headscale control plane, Tailscale mesh, Edge->Main & Main->Edge routing)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAILSCALE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${TAILSCALE_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kind kubectl jq

MAIN_CLUSTER_NAME="${CLUSTER_NAME:-k8s-main}"
GATEWAY_HTTP_PORT="${GATEWAY_HTTP_PORT:-8080}"

log_info "Checking Main Cluster Headscale control plane and Tailscale Hub..."
wait_for_pods "tailscale" "app.kubernetes.io/name=headscale,app.kubernetes.io/component=control-plane" "120s"
wait_for_pods "tailscale" "app.kubernetes.io/name=tailscale,app.kubernetes.io/component=hub" "120s"

log_info "Verifying Headscale endpoint via Istio Gateway (headscale.127.0.0.1.nip.io)..."
HS_HTTP_CODE="$(curl -sS -o /dev/null -w "%{http_code}" \
  -H "Host: headscale.127.0.0.1.nip.io" \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/health")"
if [[ "${HS_HTTP_CODE}" == "200" || "${HS_HTTP_CODE}" == "404" ]]; then
  log_ok "Headscale control plane is reachable via Istio Gateway (HTTP ${HS_HTTP_CODE})."
else
  log_err "Headscale Gateway reachability check failed (HTTP ${HS_HTTP_CODE})."
  exit 1
fi

NODES_JSON="$(kctl exec -n tailscale deployment/headscale -- headscale nodes list -o json)"
MAIN_ONLINE="$(echo "${NODES_JSON}" | jq -r '. // [] | .[] | select(.given_name == "k8s-main" or .name == "k8s-main") | .online' | head -n1)"
MAIN_TS_IP="$(echo "${NODES_JSON}" | jq -r '. // [] | .[] | select(.given_name == "k8s-main" or .name == "k8s-main") | .ip_addresses[] | select(startswith("100."))' | head -n1)"

if [[ "${MAIN_ONLINE}" == "true" && -n "${MAIN_TS_IP}" ]]; then
  log_ok "Headscale reports 'k8s-main' online at ${MAIN_TS_IP}."
else
  log_err "Expected 'k8s-main' node to be online in Headscale: ${NODES_JSON}"
  exit 1
fi

EDGE_CLUSTERS="$(kind get clusters 2>/dev/null | grep -vx "${MAIN_CLUSTER_NAME}" || true)"
if [[ -z "${EDGE_CLUSTERS}" ]]; then
  log_warn "No standalone edge kind clusters currently exist. Run 'mise run add-edge -- --profile tailscale' to add an edge cluster."
  exit 0
fi

FIRST_EDGE_CLUSTER=""
for cluster in ${EDGE_CLUSTERS}; do
  if [[ -z "${FIRST_EDGE_CLUSTER}" ]]; then
    FIRST_EDGE_CLUSTER="${cluster}"
  fi
  log_info "Verifying standalone edge cluster '${cluster}' components..."
  kubectl --context "kind-${cluster}" wait --for=condition=Ready pod -n tailscale -l "app.kubernetes.io/name=tailscale,app.kubernetes.io/component=spoke" --timeout=120s
  kubectl --context "kind-${cluster}" wait --for=condition=Ready pod -n default -l "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=edge" --timeout=120s

  EDGE_ONLINE="$(kctl exec -n tailscale deployment/headscale -- headscale nodes list -o json \
    | jq -r --arg n "${cluster}" '. // [] | .[] | select(.given_name == $n or .name == $n) | .online' | head -n1)"
  EDGE_TS_IP="$(kctl exec -n tailscale deployment/headscale -- headscale nodes list -o json \
    | jq -r --arg n "${cluster}" '. // [] | .[] | select(.given_name == $n or .name == $n) | .ip_addresses[] | select(startswith("100."))' | head -n1)"

  if [[ "${EDGE_ONLINE}" == "true" && -n "${EDGE_TS_IP}" ]]; then
    log_ok "Edge cluster '${cluster}' is online in Headscale (${EDGE_TS_IP}) with Tailscale Spoke and conn-tester-edge Ready."
  else
    log_err "Edge cluster '${cluster}' is not online in Headscale."
    exit 1
  fi
done

EDGE_POD_IP="$(kubectl --context "kind-${FIRST_EDGE_CLUSTER}" get pod -n default -l "app.kubernetes.io/name=conn-tester,app.kubernetes.io/component=edge" -o jsonpath='{.items[0].status.podIP}')"

log_info "Testing Host -> Main Istio Gateway -> Tailscale Mesh -> conn-tester-edge (/ping)..."
DIRECT_EDGE_RESP="$(curl -fsS \
  -H "Host: edge.127.0.0.1.nip.io" \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/ping")"

if [[ "$(echo "${DIRECT_EDGE_RESP}" | jq -r '.status')" == "ok" ]] && \
   [[ "$(echo "${DIRECT_EDGE_RESP}" | jq -r '.workload_tier')" == "edge" ]]; then
  log_ok "Gateway -> Tailscale -> Edge /ping succeeded (edge instance=$(echo "${DIRECT_EDGE_RESP}" | jq -r '.instance_hostname'), node=$(echo "${DIRECT_EDGE_RESP}" | jq -r '.node_name'))."
else
  log_err "Gateway -> Tailscale -> Edge /ping failed: ${DIRECT_EDGE_RESP}"
  exit 1
fi

log_info "Testing Edge -> Main connectivity over Tailscale (conn-tester-edge -> conn-tester-main)..."
EDGE_TO_MAIN_RESP="$(curl -fsS -X POST \
  -H "Host: edge.127.0.0.1.nip.io" \
  -H "Content-Type: application/json" \
  -d '{"service":"conn-tester-main","namespace":"default","port":8080,"path":"/ping","method":"GET"}' \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/proxy")"

if [[ "$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.success')" == "true" ]] && \
   [[ "$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.response.json_body.workload_tier')" == "cloud" ]]; then
  log_ok "Edge -> Main connectivity verified over Tailscale (cloud instance=$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.response.json_body.instance_hostname'), node=$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.response.json_body.node_name'), latency=$(echo "${EDGE_TO_MAIN_RESP}" | jq -r '.latency_ms')ms)."
else
  log_err "Edge -> Main connectivity test failed: ${EDGE_TO_MAIN_RESP}"
  exit 1
fi

log_info "Testing Edge -> Main OpenBao connectivity over Tailscale (conn-tester-edge -> openbao.openbao:8200/v1/sys/health)..."
EDGE_TO_BAO_RESP="$(curl -fsS -X POST \
  -H "Host: edge.127.0.0.1.nip.io" \
  -H "Content-Type: application/json" \
  -d '{"service":"openbao","namespace":"openbao","port":8200,"path":"/v1/sys/health","method":"GET"}' \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/proxy")"

if [[ "$(echo "${EDGE_TO_BAO_RESP}" | jq -r '.success')" == "true" ]] && \
   [[ "$(echo "${EDGE_TO_BAO_RESP}" | jq -r '.response.status_code')" == "200" ]]; then
  log_ok "Edge -> Main OpenBao connectivity verified over Tailscale (HTTP 200, latency=$(echo "${EDGE_TO_BAO_RESP}" | jq -r '.latency_ms')ms)."
else
  log_err "Edge -> Main OpenBao connectivity test failed: ${EDGE_TO_BAO_RESP}"
  exit 1
fi

log_info "Testing Edge -> Main OTel Collector OTLP/HTTP connectivity over Tailscale (conn-tester-edge -> otel-collector:4318/v1/traces)..."
EDGE_TO_OTEL_RESP="$(curl -fsS -X POST \
  -H "Host: edge.127.0.0.1.nip.io" \
  -H "Content-Type: application/json" \
  -d '{"service":"otel-collector-opentelemetry-collector","namespace":"observability","port":4318,"path":"/v1/traces","method":"POST","headers":{"Content-Type":"application/json"},"body":"{\"resourceSpans\":[]}"}' \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/proxy")"

if [[ "$(echo "${EDGE_TO_OTEL_RESP}" | jq -r '.success')" == "true" ]] && \
   [[ "$(echo "${EDGE_TO_OTEL_RESP}" | jq -r '.response.status_code')" == "200" ]]; then
  log_ok "Edge -> Main OTel Collector OTLP/HTTP verified over Tailscale (HTTP 200, latency=$(echo "${EDGE_TO_OTEL_RESP}" | jq -r '.latency_ms')ms)."
else
  log_err "Edge -> Main OTel Collector connectivity test failed: ${EDGE_TO_OTEL_RESP}"
  exit 1
fi

log_info "Testing direct Layer 3 Pod-to-Pod connectivity over Tailscale (conn-tester-main -> Edge Pod IP ${EDGE_POD_IP}:8080)..."
L3_DIRECT_RESP="$(curl -fsS -X POST \
  -H "Host: conn-tester.127.0.0.1.nip.io" \
  -H "Content-Type: application/json" \
  -d "{\"host\":\"${EDGE_POD_IP}\",\"port\":8080,\"path\":\"/ping\",\"method\":\"GET\"}" \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/proxy")"

if [[ "$(echo "${L3_DIRECT_RESP}" | jq -r '.success')" == "true" ]] && \
   [[ "$(echo "${L3_DIRECT_RESP}" | jq -r '.response.json_body.workload_tier')" == "edge" ]]; then
  log_ok "Direct L3 Pod-to-Pod routing verified over tailscale0 (${EDGE_POD_IP}:8080 -> instance=$(echo "${L3_DIRECT_RESP}" | jq -r '.response.json_body.instance_hostname'), latency=$(echo "${L3_DIRECT_RESP}" | jq -r '.latency_ms')ms)."
else
  log_err "Direct L3 Pod-to-Pod connectivity check failed: ${L3_DIRECT_RESP}"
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
  log_ok "Main -> Edge service connectivity verified over Tailscale (edge instance=$(echo "${MAIN_TO_EDGE_RESP}" | jq -r '.response.json_body.instance_hostname'), node=$(echo "${MAIN_TO_EDGE_RESP}" | jq -r '.response.json_body.node_name'), latency=$(echo "${MAIN_TO_EDGE_RESP}" | jq -r '.latency_ms')ms)."
else
  log_err "Main -> Edge service connectivity test failed: ${MAIN_TO_EDGE_RESP}"
  exit 1
fi
