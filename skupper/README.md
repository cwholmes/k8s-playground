# Skupper Virtual Application Network (VAN) Edge Profile (`skupper`)

This folder contains the configurations, Kubernetes manifests, sample workloads, and lifecycle scripts for demonstrating **[Skupper](https://skupper.io/)** (Layer-7 Virtual Application Network) as the hub-and-spoke cloud-edge interconnect in `k8s-playground`.

---

## How Skupper Achieves Hub-and-Spoke Cloud-Edge Connectivity

1. **Unprivileged Layer-7 Application Network (No VPN or Kernel Modules)**:
   - Each cluster runs a lightweight user-space **Skupper Router (`skupper-router`)** and **Service Controller (`skupper-service-controller`)** managed declaratively via **`skupper-site-controller`** and the `skupper-site` `ConfigMap`.
2. **Outbound-Only Edge Spokes (`ingress: none`)**:
   - The **Main Cloud Cluster (`k8s-main`)** initializes a Skupper hub site (`cloud-main`) with `ingress: nodeport` and generates a connection token (`Secret/skupper-edge-token`).
   - Each **Standalone Edge Cluster (`k8s-edge-1`, `k8s-edge-2`, ...)** initializes a Skupper site with **`ingress: none`** (requiring zero inbound ports or public IPs on the edge) and links to `cloud-main` using the connection token `Secret`.
3. **Automatic Bidirectional Service Discovery (`skupper.io/proxy` Annotations)**:
   - Workloads annotated with `skupper.io/proxy: "http"` (such as `conn-tester-main` on `k8s-main` and `conn-tester-edge` on `k8s-edge-N`) are **automatically** discovered and materialized as native Kubernetes `Service` objects across all linked sites on the Skupper VAN:
     - `k8s-main` automatically gets `Service/conn-tester-edge:8080` routed over the mTLS VAN link to the edge cluster(s).
     - `k8s-edge-N` automatically gets `Service/conn-tester-main:8080` routed over the mTLS VAN link to the cloud cluster.

### Architecture Diagram

```mermaid
flowchart TB
  subgraph Host["Host / External Clients"]
    CLI["Browser / curl"]
  end

  subgraph MainCluster["Main Cloud Cluster (kind: k8s-main)"]
    MainGW["Istio Main Gateway\n(main-gateway :8080)"]
    ConnMain["Deployment: conn-tester-main\n(skupper.io/proxy: http)"]
    SvcEdgeVirtual["Skupper-Synced Service:\nconn-tester-edge:8080"]
    CloudRouter["Skupper Router (cloud-main)\n(ingress: nodeport)"]
  end

  subgraph EdgeCluster["Standalone Edge Cluster (kind: k8s-edge-N)"]
    EdgeRouter["Skupper Router (k8s-edge-N)\n(ingress: none — outbound only)"]
    SvcMainVirtual["Skupper-Synced Service:\nconn-tester-main:8080"]
    ConnEdge["Deployment: conn-tester-edge\n(skupper.io/proxy: http)"]
    EdgeOTel["Edge OTel Agent & Sensor"]
  end

  CLI -->|"http://conn-tester.127.0.0.1.nip.io:8080"| MainGW
  CLI -->|"http://edge.127.0.0.1.nip.io:8080"| MainGW
  MainGW -->|"HTTPRoute"| ConnMain
  MainGW -->|"HTTPRoute"| SvcEdgeVirtual

  ConnMain -->|"Calls conn-tester-edge:8080"| SvcEdgeVirtual
  SvcEdgeVirtual --> CloudRouter

  EdgeRouter ===>|"Outbound mTLS VAN Link"| CloudRouter
  CloudRouter <-->|"Layer-7 AMQP/mTLS Routing"| EdgeRouter

  EdgeRouter --> ConnEdge
  ConnEdge -->|"Calls conn-tester-main:8080"| SvcMainVirtual
  SvcMainVirtual --> EdgeRouter
```

---

## Folder Structure

```text
skupper/
├── README.md                              # This guide
├── configs/
│   └── kind-edge.yaml                     # Standalone edge kind cluster configuration
├── manifests/
│   ├── skupper-site-controller.yaml       # Skupper Site Controller RBAC & Deployment
│   ├── edge-route.yaml                    # Main cluster Istio HTTPRoute for edge.127.0.0.1.nip.io -> conn-tester-edge
│   ├── edge-otel-agent.yaml               # Edge OpenTelemetry Collector DaemonSet & Service
│   └── samples/
│       ├── conn-tester-edge.yaml          # Deployment annotated with skupper.io/proxy=http
│       └── edge-workload.yaml             # Sample edge sensor Deployment streaming OTLP logs
└── scripts/
    ├── setup-main.sh                      # Initializes cloud-main Skupper site, exposes conn-tester-main & creates token
    ├── add-edge.sh                        # Creates edge kind cluster, initializes outbound Skupper site & links to cloud
    ├── remove-edge.sh                     # Deletes a standalone Skupper edge kind cluster
    ├── status.sh                          # Displays Skupper sites, routers, links, and synced VAN services
    ├── test.sh                            # Verifies Host->Edge, Main->Edge, and Edge->Main connectivity over Skupper VAN
    └── teardown.sh                        # Deletes all standalone Skupper edge kind clusters
```

---

## Usage Guide

### 1. Deploy the Main Cloud Cluster with the `skupper` Profile

```bash
mise run setup-main -- --profile skupper
```
*(Or using the `mise` profile flag: `mise -P skupper run setup-main`)*

### 2. Provision and Link a Standalone Edge Kind Cluster

```bash
mise run add-edge -- --profile skupper
```

Or specify a custom edge cluster name and pool label:

```bash
mise run add-edge -- --profile skupper --name k8s-edge-retail-1 --pool retail-pool
```

### 3. Inspect Skupper Sites & Synced Services

```bash
mise run status -- --profile skupper
```

### 4. Test Bidirectional Cloud <-> Edge Connectivity Over Skupper VAN

```bash
mise run test -- --profile skupper
```

Or test manually with `curl` from your local terminal:

```bash
# 1. Host -> Main Istio Gateway -> Skupper VAN -> Edge conn-tester-edge
curl -s http://edge.127.0.0.1.nip.io:8080/ping | jq

# 2. Main Cluster (conn-tester-main) -> Skupper VAN -> Edge Cluster (conn-tester-edge)
curl -s -X POST http://conn-tester.127.0.0.1.nip.io:8080/proxy \
  -H "Content-Type: application/json" \
  -d '{"service":"conn-tester-edge","namespace":"default","port":8080,"path":"/ping","method":"GET"}' | jq

# 3. Edge Cluster (conn-tester-edge) -> Skupper VAN -> Main Cluster (conn-tester-main)
curl -s -X POST http://edge.127.0.0.1.nip.io:8080/proxy \
  -H "Content-Type: application/json" \
  -d '{"service":"conn-tester-main","namespace":"default","port":8080,"path":"/ping","method":"GET"}' | jq
```

### 5. Remove an Edge Cluster

```bash
mise run remove-edge -- --profile skupper --name k8s-edge-1
```
