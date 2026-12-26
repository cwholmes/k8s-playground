# Headscale / Tailscale Mesh VPN Edge Profile (`tailscale`)

This folder contains the configurations, Kubernetes manifests, sample workloads, and lifecycle scripts for the **`tailscale`** (also aliased as `headscale`) edge deployment profile in `k8s-playground`.

Using a self-hosted **[Headscale](https://headscale.net/)** coordination server on the main cloud cluster and **[Tailscale](https://tailscale.com/)** subnet routers on both the main and standalone edge clusters, the **`tailscale`** profile establishes an encrypted WireGuard mesh (`100.64.0.0/10`) that allows edge nodes and workloads to securely route traffic into the main cloud cluster (and supports bidirectional cloud-to-edge routing).

---

## Architecture Overview

1. **Self-Hosted Headscale Control Plane (`headscale` on `k8s-main`)**:
   - Runs in namespace `tailscale` on the main cluster (`headscale/headscale:0.25.1`), exposed via NodePort (`:30880`) and the Istio Kubernetes Gateway (`http://headscale.127.0.0.1.nip.io:8080`).
   - Manages the private tailnet (`100.64.0.0/10`), pre-authentication keys (`k8s-edge` user), ACLs, and subnet route auto-approval (`policy.json`) with zero dependency on the external Tailscale SaaS control plane.
2. **Main Cluster Tailscale Hub Subnet Router (`tailscale-hub`)**:
   - Runs on `k8s-main-control-plane` (`hostNetwork: true`, `TS_USERSPACE=false`) and joins Headscale as node `k8s-main`.
   - Advertises the main cluster's Pod CIDR (`10.244.0.0/16`) and Service CIDR (`10.96.0.0/12`) to the tailnet with `--snat-subnet-routes=true`, enabling remote edge nodes to reach main cluster pods and platform services (`conn-tester-main`, OpenBao, Central OTel Collector) over the encrypted `tailscale0` tunnel.
3. **Autonomous Standalone Edge Clusters (`k8s-edge-1`, `k8s-edge-2`, ...)**:
   - Each edge site runs its own independent Kubernetes control plane with non-overlapping Pod (`10.245.0.0/16`, `10.246.0.0/16`, ...) and Service (`10.112.0.0/16`, `10.113.0.0/16`, ...) CIDRs.
   - Runs `tailscale-spoke` (`hostNetwork: true`, `TS_USERSPACE=false`, `--accept-routes`) authenticated via a Headscale pre-auth key, accepting the main cluster's advertised subnets and advertising its local edge Pod CIDR back to the hub.
   - Edge workloads (`edge-otel-agent`, `edge-sensor-simulator`, `conn-tester-edge`) route outbound traffic to the main cluster (`conn-tester-main`, `openbao`, `otel-collector-opentelemetry-collector`) transparently over `tailscale0`.

### Architecture Diagram

```mermaid
flowchart TB
  subgraph Host["Host / External Clients"]
    CLI["Browser / curl"]
  end

  subgraph MainCluster["Main Cloud Cluster (kind: k8s-main, PodCIDR: 10.244.0.0/16, SvcCIDR: 10.96.0.0/12)"]
    MainGW["Istio Main Gateway\n(main-gateway :8080 / :4317 / :4318)"]
    Headscale["Headscale Control Server\n(tailscale ns, :8080 / NodePort :30880)"]
    TSHub["tailscale-hub Subnet Router\n(tailscale0: 100.64.0.1, advertises 10.244.0.0/16 & 10.96.0.0/12)"]
    ConnMain["conn-tester-main\n(Pod IP: 10.244.x.x)"]
    OpenBao["OpenBao\n(openbao ns :8200)"]
    OTelMain["Central OTel Collector & LGTM"]
  end

  subgraph EdgeCluster["Standalone Edge Cluster (kind: k8s-edge-1, PodCIDR: 10.245.0.0/16, SvcCIDR: 10.112.0.0/16)"]
    TSSpoke["tailscale-spoke Subnet Router\n(tailscale0: 100.64.0.2, --accept-routes, advertises 10.245.0.0/16)"]
    ConnEdge["conn-tester-edge\n(Pod IP: 10.245.x.x)"]
    EdgeOTel["Edge OTel Agent & Sensor\n(observability / default)"]
  end

  CLI -->|"http://headscale.127.0.0.1.nip.io:8080"| MainGW --> Headscale
  CLI -->|"http://edge.127.0.0.1.nip.io:8080"| MainGW --> ConnEdge

  TSHub -.->|"Control Plane Registration & Route Approval"| Headscale
  TSSpoke -.->|"Pre-Auth Key Registration (:30880)"| Headscale

  TSSpoke ===>|"Encrypted Tailscale Mesh (tailscale0 / 100.64.0.0/10)"| TSHub
  ConnEdge -->|"Edge -> Main (conn-tester-main & OpenBao)"| TSSpoke
  EdgeOTel -->|"Edge -> Main OTLP (100.64.0.1:30317/:30318)"| TSSpoke
  TSHub --> ConnMain
  TSHub --> OpenBao
  TSHub --> MainGW --> OTelMain
```

---

## Folder Structure

```text
tailscale/
├── README.md                              # This guide
├── configs/
│   └── kind-edge.yaml                     # Standalone edge kind cluster configuration
├── manifests/
│   ├── headscale-server.yaml              # Headscale Deployment, NodePort Service & Gateway HTTPRoutes
│   ├── edge-otel-agent.yaml               # Edge cluster OpenTelemetry Collector DaemonSet & Service
│   └── samples/
│       ├── conn-tester-edge.yaml          # Deployment & Service for conn-tester-edge
│       └── edge-workload.yaml             # Sample edge sensor Deployment streaming OTLP logs over Tailscale
└── scripts/
    ├── setup-main.sh                      # Deploys Headscale, creates pre-auth key, deploys tailscale-hub & approves routes
    ├── add-edge.sh                        # Creates standalone edge kind cluster, joins Headscale via tailscale-spoke & wires services
    ├── remove-edge.sh                     # Deregisters node from Headscale and deletes standalone edge kind cluster
    ├── status.sh                          # Displays Headscale nodes/routes and Tailscale Hub/Spoke mesh status
    ├── test.sh                            # Verifies Headscale, Edge->Main (conn-tester, OpenBao, OTLP) & Main->Edge routing
    └── teardown.sh                        # Deletes all standalone edge kind clusters
```

---

## Usage Guide

### 1. Deploy the Main Cloud Cluster with the `tailscale` Profile

```bash
mise run setup-main -- --profile tailscale
```
*(Or using the `mise` profile flag: `mise -P tailscale run setup-main`, or alias `--profile headscale`)*

### 2. Provision and Connect a Standalone Edge Kind Cluster via Headscale/Tailscale

```bash
mise run add-edge -- --profile tailscale
```

Or specify a custom edge cluster name and pool label:

```bash
mise run add-edge -- --profile tailscale --name k8s-edge-site-1 --pool factory-pool
```

### 3. Inspect Headscale & Tailscale Mesh Status

```bash
mise run status -- --profile tailscale
```

You can also inspect Headscale directly using `kubectl`:

```bash
kubectl --context kind-k8s-main exec -n tailscale deployment/headscale -- headscale nodes list
kubectl --context kind-k8s-main exec -n tailscale deployment/headscale -- headscale nodes list-routes
```

### 4. Test Edge -> Main and Bidirectional Connectivity Over Tailscale

Run the automated end-to-end test suite:

```bash
mise run test -- --profile tailscale
```

Or test manually with `curl`:

```bash
# 1. Edge Cluster (conn-tester-edge) -> Tailscale Mesh -> Main Cluster (conn-tester-main)
curl -s -X POST http://edge.127.0.0.1.nip.io:8080/proxy \
  -H "Content-Type: application/json" \
  -d '{"service":"conn-tester-main","namespace":"default","port":8080,"path":"/ping","method":"GET"}' | jq

# 2. Edge Cluster (conn-tester-edge) -> Tailscale Mesh -> Main Cluster OpenBao
curl -s -X POST http://edge.127.0.0.1.nip.io:8080/proxy \
  -H "Content-Type: application/json" \
  -d '{"service":"openbao","namespace":"openbao","port":8200,"path":"/v1/sys/health","method":"GET"}' | jq

# 3. Host -> Main Istio Gateway -> Tailscale Mesh -> Edge Cluster (conn-tester-edge)
curl -s http://edge.127.0.0.1.nip.io:8080/ping | jq

# 4. Main Cluster (conn-tester-main) -> Tailscale Mesh -> Edge Cluster (conn-tester-edge)
curl -s -X POST http://conn-tester.127.0.0.1.nip.io:8080/proxy \
  -H "Content-Type: application/json" \
  -d '{"service":"conn-tester-edge","namespace":"default","port":8080,"path":"/ping","method":"GET"}' | jq
```

### 5. Remove an Edge Cluster

```bash
mise run remove-edge -- --profile tailscale --name k8s-edge-1
```
