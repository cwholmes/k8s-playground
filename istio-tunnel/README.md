# Istio + Reverse Tunnel Multi-Cluster Edge Profile (`istio-tunnel`)

This folder contains the configurations, Kubernetes manifests, sample workloads, and lifecycle scripts for the **`istio-tunnel`** edge deployment profile in `k8s-playground`.

Unlike single-cluster edge extensions (where edge nodes join the cloud `kube-apiserver`), the **`istio-tunnel`** profile provisions **independent, standalone Kubernetes (`kind`) clusters** at each edge site and bridges them to the main cloud cluster using **Istio Kubernetes Gateways** and **outbound reverse tunnels (`frps` / `frpc`)**.

---

## Architecture Overview

1. **Autonomous Standalone Edge Clusters (`k8s-edge-1`, `k8s-edge-2`, ...)**:
   - Each edge site runs its own independent Kubernetes control plane (`kube-apiserver`, `etcd`, `coredns`) with non-overlapping pod/service CIDRs (`10.245.0.0/16` and `10.97.0.0/12`).
   - Because the control plane is local to the edge cluster, edge workloads and local service discovery continue operating with full Kubernetes API availability even if the WAN link to the main cloud cluster is severed.
2. **Istio Gateways on Both Cloud and Edge Clusters**:
   - **Main Cloud Cluster (`k8s-main`)**: Runs `main-gateway` (`istio-ingress`) exposing cloud services (Grafana, OpenBao, Central OTel Collector, `conn-tester-main`, and the `edge-tunnel-route` for `edge.127.0.0.1.nip.io`).
   - **Edge Cluster (`k8s-edge-N`)**: Runs its own Istio control plane (`istiod`) and local Kubernetes Gateway (`edge-gateway` in `istio-ingress`), routing incoming tunneled traffic to edge services (`conn-tester-edge`) and routing outbound edge-to-cloud calls (`conn-tester-main`, `otel-collector`) through Istio `ServiceEntry` definitions to the Main Cluster Istio Gateway.
3. **NAT-Friendly Reverse Tunnel (`edge-tunnel-server` & `edge-tunnel-client`)**:
   - Edge sites are typically deployed behind NAT or firewalls without inbound public IPs.
   - The main cloud cluster runs **`edge-tunnel-server` (`frps`)** in namespace `edge-tunnel`.
   - Each standalone edge cluster runs **`edge-tunnel-client` (`frpc`)** in namespace `edge-tunnel`, initiating an **outbound** authenticated tunnel connection to `edge-tunnel-server` (`:30700`) and registering its local **Edge Istio Gateway (`edge-gateway-istio.istio-ingress:80`)** into the `edge-mesh-group` load-balanced tunnel pool.
   - An `ExternalName` service `conn-tester-edge.default.svc.cluster.local` on the main cluster aliases `edge-tunnel-server.edge-tunnel.svc.cluster.local:8080`, allowing services in `k8s-main` (such as `conn-tester-main`) to call `http://conn-tester-edge.default.svc.cluster.local:8080/ping` transparently over the reverse tunnel.

### Architecture Diagram

```mermaid
flowchart TB
  subgraph Host["Host / External Clients"]
    CLI["Browser / curl"]
  end

  subgraph MainCluster["Main Cloud Cluster (kind: k8s-main)"]
    MainGW["Istio Main Gateway\n(main-gateway :8080 / :4317 / :4318)"]
    ConnMain["conn-tester-main\n(default namespace)"]
    TunnelSrv["Cloud Reverse Tunnel Server\n(frps :7000 / vhost :8080)"]
    OTelMain["Central OTel Collector"]
    LGTM["Grafana LGTM & OpenBao"]
  end

  subgraph EdgeCluster["Standalone Edge Cluster (kind: k8s-edge-N)"]
    TunnelCli["Edge Reverse Tunnel Client\n(frpc in edge-tunnel)"]
    EdgeGW["Istio Edge Gateway\n(edge-gateway in istio-ingress)"]
    ConnEdge["conn-tester-edge\n(default namespace)"]
    EdgeOTel["Edge OTel Agent & Sensor\n(observability / default)"]
  end

  CLI -->|"http://conn-tester.127.0.0.1.nip.io:8080"| MainGW
  CLI -->|"http://edge.127.0.0.1.nip.io:8080"| MainGW
  MainGW -->|"HTTPRoute"| ConnMain
  MainGW -->|"HTTPRoute (edge.127.0.0.1.nip.io)"| TunnelSrv
  ConnMain -->|"Service: conn-tester-edge:8080"| TunnelSrv

  TunnelCli ===>|"Outbound Reverse Tunnel (:30700)"| TunnelSrv
  TunnelSrv -.->|"Tunneled HTTP Traffic"| TunnelCli
  TunnelCli -->|"Forwards into Edge Mesh"| EdgeGW
  EdgeGW -->|"HTTPRoute"| ConnEdge

  ConnEdge -->|"Istio ServiceEntry -> MainGW (:30080)"| MainGW
  EdgeOTel -->|"OTLP gRPC/HTTP -> MainGW (:30317/:30318)"| MainGW
  MainGW --> OTelMain --> LGTM
```

---

## Folder Structure

```text
istio-tunnel/
├── README.md                              # This guide
├── configs/
│   └── kind-edge.yaml                     # Standalone edge kind cluster configuration
├── manifests/
│   ├── cloud-tunnel-server.yaml           # Main cluster FRP tunnel server, ExternalName alias & HTTPRoute
│   ├── edge-gateway.yaml                  # Edge cluster Istio Gateway & HTTPRoute for conn-tester-edge
│   ├── edge-otel-agent.yaml               # Edge cluster OpenTelemetry Collector DaemonSet & Service
│   └── samples/
│       ├── conn-tester-edge.yaml          # Standard Deployment & Service for conn-tester-edge
│       └── edge-workload.yaml             # Sample edge sensor Deployment streaming OTLP logs to cloud
└── scripts/
    ├── setup-main.sh                      # Deploys cloud-tunnel-server & routes on the main cluster
    ├── add-edge.sh                        # Creates a standalone edge kind cluster, installs Istio & tunnel client
    ├── remove-edge.sh                     # Deletes a standalone edge kind cluster
    ├── status.sh                          # Displays tunnel server status and resources across all edge clusters
    ├── test.sh                            # Verifies Host->Edge, Main->Edge, and Edge->Main connectivity
    └── teardown.sh                        # Deletes all standalone edge kind clusters
```

---

## Usage Guide

### 1. Deploy the Main Cloud Cluster with the `istio-tunnel` Profile

```bash
mise run setup-main -- --profile istio-tunnel
```
*(Or using the `mise` profile flag: `mise -P istio-tunnel run setup-main`)*

### 2. Provision and Connect a Standalone Edge Kind Cluster

```bash
mise run add-edge -- --profile istio-tunnel
```

Or specify a custom edge cluster name and pool label:

```bash
mise run add-edge -- --profile istio-tunnel --name k8s-edge-factory-1 --pool factory-pool
```

### 3. Check Main & Edge Cluster Status

```bash
mise run status -- --profile istio-tunnel
```

To interact directly with a standalone edge cluster using `kubectl`, specify its context (`kind-<edge-cluster-name>`):

```bash
kubectl --context kind-k8s-edge-1 get pods -A
```

### 4. Test Bidirectional Cloud <-> Edge Connectivity

Run the automated end-to-end test suite:

```bash
mise run test -- --profile istio-tunnel
```

Or test manually with `curl` from your local terminal:

```bash
# 1. Host -> Main Istio Gateway -> Reverse Tunnel -> Edge Istio Gateway -> conn-tester-edge
curl -s http://edge.127.0.0.1.nip.io:8080/ping | jq

# 2. Main Cluster (conn-tester-main) -> Reverse Tunnel -> Edge Cluster (conn-tester-edge)
curl -s -X POST http://conn-tester.127.0.0.1.nip.io:8080/proxy \
  -H "Content-Type: application/json" \
  -d '{"service":"conn-tester-edge","namespace":"default","port":8080,"path":"/ping","method":"GET"}' | jq

# 3. Edge Cluster (conn-tester-edge) -> Main Istio Gateway -> Main Cluster (conn-tester-main)
curl -s -X POST http://edge.127.0.0.1.nip.io:8080/proxy \
  -H "Content-Type: application/json" \
  -d '{"service":"conn-tester-main","namespace":"default","port":8080,"path":"/ping","method":"GET"}' | jq
```

### 5. Remove an Edge Cluster

```bash
mise run remove-edge -- --profile istio-tunnel --name k8s-edge-1
```
