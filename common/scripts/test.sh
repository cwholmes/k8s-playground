#!/usr/bin/env bash
# Run end-to-end verification of common main cluster components (Istio Gateway, Grafana LGTM, OpenBao, OTel Collector)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${COMMON_DIR}/.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

require_tools kubectl jq

GATEWAY_HTTP_PORT="${GATEWAY_HTTP_PORT:-8080}"
GATEWAY_OTLP_HTTP_PORT="${GATEWAY_OTLP_HTTP_PORT:-4318}"

log_info "Testing Grafana (LGTM) via Istio Kubernetes Gateway..."
GRAFANA_STATUS="$(curl -sS -o /dev/null -w "%{http_code}" \
  -H "Host: grafana.127.0.0.1.nip.io" \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/api/health")"
if [[ "${GRAFANA_STATUS}" == "200" ]]; then
  log_ok "Grafana health check succeeded via Gateway (HTTP ${GRAFANA_STATUS})."
else
  log_err "Grafana health check failed via Gateway (HTTP ${GRAFANA_STATUS})."
  exit 1
fi

log_info "Testing OpenBao via Istio Kubernetes Gateway..."
BAO_STATUS="$(curl -sS -o /dev/null -w "%{http_code}" \
  -H "Host: openbao.127.0.0.1.nip.io" \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/v1/sys/health")"
if [[ "${BAO_STATUS}" == "200" ]]; then
  log_ok "OpenBao health check succeeded via Gateway (HTTP ${BAO_STATUS})."
else
  log_err "OpenBao health check failed via Gateway (HTTP ${BAO_STATUS})."
  exit 1
fi

log_info "Testing OTel Collector OTLP/HTTP trace ingestion via Istio Kubernetes Gateway..."
NOW_NANO="$(date +%s%N)"
END_NANO="$((NOW_NANO + 50000000))"
TRACE_PAYLOAD=$(cat <<EOF
{
  "resourceSpans": [{
    "resource": {
      "attributes": [
        {"key": "service.name", "value": {"stringValue": "edge-gateway-e2e-test"}},
        {"key": "deployment.environment", "value": {"stringValue": "k8s-edge-playground"}}
      ]
    },
    "scopeSpans": [{
      "scope": {"name": "e2e-verifier"},
      "spans": [{
        "traceId": "5b8aa5a2d2c872e8321cf37308d69df2",
        "spanId": "051581bf3cb55c13",
        "name": "edge-to-cloud-telemetry-test",
        "kind": 1,
        "startTimeUnixNano": "${NOW_NANO}",
        "endTimeUnixNano": "${END_NANO}",
        "status": {"code": 1}
      }]
    }]
  }]
}
EOF
)

OTEL_STATUS="$(curl -sS -o /dev/null -w "%{http_code}" \
  -X POST \
  -H "Host: otel.127.0.0.1.nip.io" \
  -H "Content-Type: application/json" \
  -d "${TRACE_PAYLOAD}" \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/v1/traces")"

if [[ "${OTEL_STATUS}" == "200" ]]; then
  log_ok "OTel Collector accepted OTLP trace via Gateway HTTP port ${GATEWAY_HTTP_PORT} (HTTP ${OTEL_STATUS})."
else
  log_err "OTel Collector trace ingestion failed via Gateway (HTTP ${OTEL_STATUS})."
  exit 1
fi

OTEL_DIRECT_STATUS="$(curl -sS -o /dev/null -w "%{http_code}" \
  -X POST \
  -H "Content-Type: application/json" \
  -d "${TRACE_PAYLOAD}" \
  "http://127.0.0.1:${GATEWAY_OTLP_HTTP_PORT}/v1/traces")"

if [[ "${OTEL_DIRECT_STATUS}" == "200" ]]; then
  log_ok "OTel Collector accepted OTLP trace via dedicated OTLP port ${GATEWAY_OTLP_HTTP_PORT} (HTTP ${OTEL_DIRECT_STATUS})."
else
  log_err "OTel Collector trace ingestion failed on port ${GATEWAY_OTLP_HTTP_PORT} (HTTP ${OTEL_DIRECT_STATUS})."
  exit 1
fi

log_info "Testing Connectivity Tester (conn-tester-main) static endpoint (/ping) via Istio Kubernetes Gateway..."
CONN_PING_RESP="$(curl -fsS \
  -H "Host: conn-tester.127.0.0.1.nip.io" \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/ping")"

if [[ "$(echo "${CONN_PING_RESP}" | jq -r '.status')" == "ok" ]]; then
  log_ok "conn-tester-main /ping succeeded via Gateway (instance=$(echo "${CONN_PING_RESP}" | jq -r '.instance_hostname'), tier=$(echo "${CONN_PING_RESP}" | jq -r '.workload_tier'))."
else
  log_err "conn-tester-main /ping failed via Gateway: ${CONN_PING_RESP}"
  exit 1
fi

log_info "Testing Connectivity Tester (conn-tester-main) proxy endpoint (/proxy) to OpenBao health service..."
CONN_PROXY_RESP="$(curl -fsS -X POST \
  -H "Host: conn-tester.127.0.0.1.nip.io" \
  -H "Content-Type: application/json" \
  -d '{"service":"openbao","namespace":"openbao","port":8200,"path":"/v1/sys/health","method":"GET"}' \
  "http://127.0.0.1:${GATEWAY_HTTP_PORT}/proxy")"

if [[ "$(echo "${CONN_PROXY_RESP}" | jq -r '.success')" == "true" ]] && \
   [[ "$(echo "${CONN_PROXY_RESP}" | jq -r '.response.status_code')" == "200" ]]; then
  log_ok "conn-tester-main /proxy to OpenBao succeeded (HTTP $(echo "${CONN_PROXY_RESP}" | jq -r '.response.status_code'), latency=$(echo "${CONN_PROXY_RESP}" | jq -r '.latency_ms')ms)."
else
  log_err "conn-tester-main /proxy failed: ${CONN_PROXY_RESP}"
  exit 1
fi
