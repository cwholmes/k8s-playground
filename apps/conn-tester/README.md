# Connectivity Tester (`conn-tester`)

A lightweight Go web service for testing connectivity between services running in the main (cloud) cluster and edge nodes.

## Endpoints

### 1. Static Connectivity Check (`GET /` or `GET /ping`)

Validates connectivity to the service, logs details about the requester (client IP address, reverse-resolved hostname / `X-Requester-Hostname` header, `X-Forwarded-For`, HTTP method, path, and `User-Agent`), and returns a static JSON payload with instance and requester metadata.

Example request:
```bash
curl -s http://localhost:8080/ping | jq
```

Example response:
```json
{
  "status": "ok",
  "message": "pong - connectivity validated",
  "service_name": "conn-tester-main",
  "instance_hostname": "conn-tester-main-6b7f8c9d-abcde",
  "node_name": "k8s-main-worker",
  "workload_tier": "cloud",
  "requester": {
    "ip": "10.244.2.5",
    "port": "54321",
    "remote_addr": "10.244.2.5:54321",
    "hostname": "conn-tester-edge-edge-pool-7d8f9-xyz",
    "host_header": "conn-tester-main.default.svc.cluster.local:8080",
    "user_agent": "conn-tester-proxy/1.0",
    "method": "GET",
    "path": "/ping"
  },
  "timestamp": "2026-11-05T19:45:00Z"
}
```

### 2. Proxy Request (`POST /proxy` or `GET /proxy`)

Performs an outbound HTTP request from the current instance to another target service (e.g., main-to-edge or edge-to-main) and returns detailed metadata about the target resolution, latency, HTTP status, headers, and response body.

#### JSON Request Fields (`POST /proxy`)
- `url`: Full target URL (e.g. `http://conn-tester-edge.default.svc.cluster.local:8080/ping`). If omitted, the URL is constructed from `scheme`, `service`/`host`, `namespace`, `port`, and `path`.
- `scheme`: Protocol scheme (`http` or `https`, default `http`).
- `service` / `host`: Target service name, hostname, or IP address.
- `namespace`: Optional Kubernetes namespace (expands `service` to `<service>.<namespace>.svc.cluster.local`).
- `port`: Optional target port (e.g. `8080`).
- `path`: Target path (default `/ping`).
- `method`: HTTP method (default `GET`).
- `headers`: Optional map of HTTP headers to include on the outbound request.
- `body`: Optional request body string.
- `timeout_seconds`: Optional request timeout in seconds (default `10`).

*(All fields except `headers` and `body` can also be passed as query parameters via `GET /proxy?service=conn-tester-edge&port=8080&path=/ping`.)*

Example `POST /proxy` request:
```bash
curl -s -X POST http://localhost:8080/proxy \
  -H "Content-Type: application/json" \
  -d '{
    "service": "conn-tester-edge",
    "namespace": "default",
    "port": 8080,
    "path": "/ping",
    "method": "GET"
  }' | jq
```

## Kubernetes Manifests

- **Main Cluster (Cloud Tier)**: [`common/manifests/conn-tester/conn-tester.yaml`](../../common/manifests/conn-tester/conn-tester.yaml)
- **Edge Nodes (OpenYurt `YurtAppSet`)**: [`openyurt/manifests/samples/conn-tester-edge.yaml`](../../openyurt/manifests/samples/conn-tester-edge.yaml)
