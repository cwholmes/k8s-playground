# WireGuard L3 Tunnel Multi-Cluster Edge Profile (`wireguard`)

This folder contains the configurations, Kubernetes manifests, sample workloads, and lifecycle scripts for the **`wireguard`** edge deployment profile in `k8s-playground`.

Using the [`apps/wg-tunnel`](../apps/wg-tunnel/README.md) Go service, the **`wireguard`** profile provisions **independent, standalone Kubernetes (`kind`) clusters** at each edge site and bridges them to the main cloud cluster over an encrypted **Layer 3 (L3) WireGuard tunnel (`wg0`)**, enabling direct Pod-to-Pod and Service-to-Service IP routing across clusters.

---

## Architecture Overview

1. **Autonomous Standalone Edge Clusters (`k8s-edge-1`, `k8s-edge-2`, ...)**:
   - Each edge site runs its own independent Kubernetes control plane (`kube-apiserver`, `etcd`, `coredns`) with non-overlapping Pod CIDRs (`10.245.0.0/16`, `10.246.0.0/16`, ...) and WireGuard tunnel IPs (`10.100.0.2/24`, `10.100.0.3/24`, ...).
2. **Layer 3 WireGuard Tunnel (`wg-tunnel-hub` & `wg-tunnel-spoke`)**:
   - **Main Cloud Cluster (`k8s-main`)**: Runs `wg-tunnel-hub` in namespace `wg-tunnel` (`hostNetwork: true`, `WG_ADDRESS=10.100.0.1/24`, UDP `:51820`, HTTP API `:8090` / NodePort `:30580`), advertising the main cluster Pod/Service CIDRs (`10.244.0.0/16,10.96.0.0/12`).
   - **Edge Cluster (`k8s-edge-N`)**: Runs `wg-tunnel-spoke` in namespace `wg-tunnel` (`hostNetwork: true`, `WG_ADDRESS=10.100.0.<N+1>/24`, UDP `:51820`), automatically registering its public key and local Pod CIDR (`10.245.0.0/16`) with `wg-tunnel-hub` (`POST /peers`) and programming kernel L3 routes (`ip route`) on both clusters.
   - **Kernel + Userspace Compatibility**: `wg-tunnel` uses Linux kernel WireGuard (`ip link add wg0 type wireguard`) when available and automatically falls back to `wireguard-go` userspace TUN devices when running in container environments without the kernel module.
3. **Direct L3 Pod & Service Routing**:
   - Because kernel L3 routes (`10.100.0.0/24`, `10.244.0.0/16`, `10.245.0.0/16`) are installed across `wg0`, pods in `k8s-main` can directly reach edge Pod IPs (`10.245.x.x`) and edge tunnel IPs (`10.100.0.2`) without an L7 proxy, and Kubernetes `Service`/`Endpoints` (`conn-tester-edge`, `conn-tester-main`, `otel-collector`) route directly over the WireGuard interface.

### Architecture Diagram

```mermaid
flowchart TB
  subgraph Host["Host / External Clients"]
    CLI["Browser / curl"]
  end

  subgraph MainCluster["Main Cloud Cluster (kind: k8s-main, PodCIDR: 10.244.0.0/16)"]
    MainGW["Istio Main Gateway\n(main-gateway :8080 / :4317 / :4318)"]
    ConnMain["conn-tester-main\n(Pod IP: 10.244.x.x)"]
    WGHub["wg-tunnel-hub\n(wg0: 10.100.0.1/24, UDP :51820, API :8090)"]
    OTelMain["Central OTel Collector"]
    LGTM["Grafana LGTM & OpenBao"]
  end

  subgraph EdgeCluster["Standalone Edge Cluster (kind: k8s-edge-1, PodCIDR: 10.245.0.0/16)"]
    WGSpoke["wg-tunnel-spoke\n(wg0: 10.100.0.2/24, UDP :51820, API :8090)"]
    ConnEdge["conn-tester-edge\n(Pod IP: 10.245.x.x)"]
    EdgeOTel["Edge OTel Agent & Sensor\n(observability / default)"]
  end

  CLI -->|"http://wg-tunnel.127.0.0.1.nip.io:8080"| MainGW
  CLI -->|"http://edge.127.0.0.1.nip.io:8080"| MainGW
  MainGW -->|"HTTPRoute"| WGHub
  MainGW -->|"HTTPRoute -> L3 Pod IP"| ConnEdge

  WGSpoke ===>|"WireGuard UDP :51820 (wg0 L3 Tunnel)"| WGHub
  ConnMain <-->|"Direct L3 IP Routing (10.244.0.0/16 <-> 10.245.0.0/16)"| ConnEdge
  EdgeOTel -->|"OTLP over wg0 (10.100.0.1)"| MainGW --> OTelMain --> LGTM
```

---

## Folder Structure

```text
wireguard/
├── README.md                              # This guide
├── configs/
│   └── kind-edge.yaml                     # Standalone edge kind cluster configuration
├── manifests/
│   ├── cloud-wg-hub.yaml                  # Main cluster wg-tunnel-hub Deployment, Service & Gateway HTTPRoutes
│   ├── edge-otel-agent.yaml               # Edge cluster OpenTelemetry Collector DaemonSet & Service
│   └── samples/
│       ├── conn-tester-edge.yaml          # Deployment & Service for conn-tester-edge
│       └── edge-workload.yaml             # Sample edge sensor Deployment streaming OTLP logs over WireGuard
└── scripts/
    ├── setup-main.sh                      # Builds/loads wg-tunnel:latest and deploys wg-tunnel-hub on main cluster
    ├── add-edge.sh                        # Creates standalone edge kind cluster, deploys wg-tunnel-spoke & L3 routes
    ├── remove-edge.sh                     # Deregisters peer and deletes standalone edge kind cluster
    ├── status.sh                          # Displays WireGuard Hub/Spoke tunnel status, peers, and L3 routes
    ├── test.sh                            # Verifies WireGuard API, direct L3 Pod-to-Pod, Main->Edge & Edge->Main
    └── teardown.sh                        # Deletes all standalone edge kind clusters
```

---

## Usage Guide

### 1. Deploy the Main Cloud Cluster with the `wireguard` Profile

```bash
mise run setup-main -- --profile wireguard
```
*(Or using the `mise` profile flag: `mise -P wireguard run setup-main`)*

### 2. Provision and Connect a Standalone Edge Kind Cluster over WireGuard

```bash
mise run add-edge -- --profile wireguard
```

Or specify a custom edge cluster name and pool label:

```bash
mise run add-edge -- --profile wireguard --name k8s-edge-factory-1 --pool factory-pool
```

### 3. Inspect WireGuard Tunnel & Cluster Status

```bash
mise run status -- --profile wireguard
```

Or query the WireGuard Hub REST API directly via the Istio Gateway:

```bash
curl -s http://wg-tunnel.127.0.0.1.nip.io:8080/status | jq
```

### 4. Test Bidirectional L3 Cloud <-> Edge Connectivity

Run the automated end-to-end test suite:

```bash
mise run test -- --profile wireguard
```

Or test manually with `curl`:

```bash
# 1. Inspect live WireGuard peers and kernel L3 routes on wg0
curl -s http://wg-tunnel.127.0.0.1.nip.io:8080/status | jq

# 2. Host -> Main Istio Gateway -> WireGuard L3 Tunnel -> Edge Pod (conn-tester-edge)
curl -s http://edge.127.0.0.1.nip.io:8080/ping | jq

# 3. Main Cluster (conn-tester-main) -> WireGuard L3 Tunnel -> Edge Cluster (conn-tester-edge)
curl -s -X POST http://conn-tester.127.0.0.1.nip.io:8080/proxy \
  -H "Content-Type: application/json" \
  -d '{"service":"conn-tester-edge","namespace":"default","port":8080,"path":"/ping","method":"GET"}' | jq

# 4. Edge Cluster (conn-tester-edge) -> WireGuard L3 Tunnel -> Main Cluster (conn-tester-main)
curl -s -X POST http://edge.127.0.0.1.nip.io:8080/proxy \
  -H "Content-Type: application/json" \
  -d '{"service":"conn-tester-main","namespace":"default","port":8080,"path":"/ping","method":"GET"}' | jq
```

### 5. Remove an Edge Cluster

```bash
mise run remove-edge -- --profile wireguard --name k8s-edge-1
```
