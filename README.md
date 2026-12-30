# Kubernetes Cloud-Edge Playground (`k8s-playground`)

A modular local cloud-edge Kubernetes testing environment built on **kind**, **Istio (Kubernetes Gateway API)**, **OpenBao**, **OpenTelemetry Collector**, and the **Grafana LGTM** observability stack—orchestrated with **[mise](https://mise.jdx.dev/)** and **`mise-tasks`**.

The playground separates common cloud platform services (`common/`) from pluggable edge orchestration profiles (such as [`openyurt/`](openyurt/README.md)), allowing multiple edge architectures to share a unified cloud control plane, ingress gateway, secrets manager, and observability pipeline.

---

## Architecture Overview

The environment models a hybrid **Cloud + Edge** Kubernetes topology:

1. **Main Cloud Cluster (`k8s-main`)**:
   - Runs the Kubernetes control plane and cloud worker node(s) (`workload-tier=cloud`).
   - Hosts core cloud platform and control services pinned to cloud nodes (`workload-tier: "cloud"`):
     - **Istio + Kubernetes Gateway API**: Ingress gateway exposing HTTP (`8080`), HTTPS (`8443`), OTLP gRPC (`4317`), and OTLP HTTP (`4318`) to the host and external edge networks.
     - **OpenBao**: Secrets and PKI management (`openbao` namespace) exposed via `HTTPRoute` and pre-seeded with sample edge configuration secrets.
     - **Grafana LGTM (`grafana/otel-lgtm`)**: Unified observability backend providing **L**oki (logs), **G**rafana (dashboards), **T**empo (traces), and **M**imir/Prometheus (metrics).
     - **Central OpenTelemetry Collector**: Receives OTLP telemetry (gRPC & HTTP) from both cluster-internal services and remote/edge agents, enriches telemetry attributes, and exports pipelines to the Grafana LGTM backend.
     - **Edge Orchestration Control Plane**: Installed according to the selected edge deployment profile to manage edge node lifecycles, logical edge node groups/pools, edge workload controllers, and cloud-edge connectivity.
2. **Edge Nodes (`k8s-main-edge-N`)**:
   - Dynamically provisioned worker node containers (`workload-tier=edge`) attached to the cluster via `mise run add-edge`.
   - Managed by the active edge deployment profile:
     - Runs a local edge proxy/cache component to maintain **edge node autonomy** during cloud-edge network partitions.
     - Organized into logical edge pools/groups (e.g., `edge-pool`, `factory-pool`, `retail-pool`) for multi-site workload targeting and device management.
     - Automatically runs an **Edge OpenTelemetry Agent** (`DaemonSet` in `observability`) to scrape edge node host metrics, collect local workload/device telemetry, and forward OTLP signals to the central collector.

### Topology Diagram

```mermaid
flowchart TB
  subgraph Host["Host / External Clients"]
    Browser["Browser / CLI"]
  end

  subgraph CloudCluster["Main Kubernetes Cluster (kind: k8s-main)"]
    subgraph ControlPlane["Control Plane"]
      APIServer["kube-apiserver"]
      EdgeCtrl["Edge Control Plane\n(Profile-Specific)"]
    end

    subgraph CloudTier["Cloud Worker Tier (workload-tier=cloud)"]
      Gateway["Istio K8s Gateway\n(main-gateway)"]
      OpenBao["OpenBao\n(Secrets & PKI)"]
      OTelCentral["Central OTel Collector\n(OTLP gRPC 4317 / HTTP 4318)"]
      LGTM["Grafana LGTM Stack\n(Loki, Grafana, Tempo, Prometheus)"]
    end
  end

  subgraph EdgeTier["Edge Worker Tier (workload-tier=edge)"]
    subgraph EdgeNode1["Edge Node 1 (k8s-main-edge-1)"]
      EdgeAgent1["Edge Autonomy Proxy & Cache"]
      EdgeOTel1["Edge OTel Agent\n(DaemonSet)"]
      EdgeApp1["Edge Workloads & Device Drivers"]
    end

    subgraph EdgeNodeN["Edge Node N (k8s-main-edge-N)"]
      EdgeAgentN["Edge Autonomy Proxy & Cache"]
      EdgeOTelN["Edge OTel Agent\n(DaemonSet)"]
      EdgeAppN["Edge Workloads & Device Drivers"]
    end
  end

  Browser -->|"HTTP :8080 / OTLP :4317,:4318"| Gateway
  Gateway -->|"HTTPRoute: grafana.127.0.0.1.nip.io"| LGTM
  Gateway -->|"HTTPRoute: openbao.127.0.0.1.nip.io"| OpenBao
  Gateway -->|"HTTPRoute / GRPCRoute"| OTelCentral
  OTelCentral -->|"OTLP Export"| LGTM

  EdgeAgent1 <-->|"Proxies & Caches"| APIServer
  EdgeAgentN <-->|"Proxies & Caches"| APIServer
  EdgeCtrl -->|"Reconciles Edge Nodes & Workloads"| APIServer

  EdgeApp1 -->|"Telemetry"| EdgeOTel1
  EdgeAppN -->|"Telemetry"| EdgeOTelN
  EdgeOTel1 -->|"OTLP"| OTelCentral
  EdgeOTelN -->|"OTLP"| OTelCentral
```

### Edge Node Onboarding Workflow (`mise run add-edge`)

```mermaid
sequenceDiagram
  autonumber
  participant User
  participant Task as mise-tasks/add-edge
  participant Runtime as Docker / Podman
  participant CP as Main Control Plane
  participant Edge as New Edge Node
  participant EdgeCtrl as Edge Control Plane

  User->>Task: mise run add-edge -- --profile <profile> --name edge-1 --pool edge-pool
  Task->>CP: Ensure target edge pool/group 'edge-pool' exists
  Task->>Runtime: Launch kindest/node container on 'kind' network
  Task->>CP: Generate bootstrap token & CA cert hash
  Task->>Edge: Join node to cluster with edge tier & pool labels
  Edge->>CP: Register Node & wait for Ready
  Task->>Edge: Configure profile-specific edge proxy/agent & autonomy
  EdgeCtrl->>CP: Assign node to edge pool & schedule edge DaemonSets / workloads
```

---

## Repository Structure

```text
.
├── mise.toml                          # Tool versions (kubectl, helm, kind, istioctl, jq, yq) & default env vars
├── mise.openyurt.toml                 # Mise environment profile for OpenYurt (`mise -P openyurt ...`)
├── mise.istio-tunnel.toml             # Mise environment profile for Istio + Reverse Tunnel (`mise -P istio-tunnel ...`)
├── mise.wireguard.toml                # Mise environment profile for WireGuard L3 Tunnel (`mise -P wireguard ...`)
├── mise.skupper.toml                  # Mise environment profile for Skupper VAN (`mise -P skupper ...`)
├── mise.tailscale.toml                # Mise environment profile for Headscale / Tailscale Mesh (`mise -P tailscale ...`)
├── mise.kubevirt-gpu.toml             # Mise environment profile for Real-VM KubeVirt GPU Edge Fleet (`mise -P kubevirt-gpu ...`)
├── apps/
│   ├── conn-tester/                   # Go connectivity testing service (/ping & /proxy), Dockerfile, and unit tests
│   ├── wg-tunnel/                     # Go WireGuard L3 tunnel controller (/status, /peers, /routes), Dockerfile, and unit tests
│   ├── wg-tunnel-c/                   # C WireGuard L3 tunnel controller using the embeddable WireGuard C library & Netlink directly
│   └── mock-gpu-plugin/               # Go Kubernetes v1beta1 GPU Device Plugin, DCGM exporter, KubeVirt webhook & VM failover router
├── mise-tasks/                        # Executable mise tasks accepting --profile / --type
│   ├── setup-main                     # Provision main cluster + common cloud stack + profile edge control plane
│   ├── add-edge                       # Provision and join an edge node using the selected profile
│   ├── remove-edge                    # Drain and remove an edge node
│   ├── status                         # Inspect cluster nodes, Gateway routes, common services, and edge status
│   ├── test                           # Run end-to-end verification across common services and edge workloads
│   └── teardown                       # Remove all edge nodes and delete the main kind cluster
├── scripts/
│   └── lib/
│       └── common.sh                  # Shared logging, deployment profile validation, runtime detection, kubectl helpers
├── common/                            # Shared main cluster cloud platform components
│   ├── configs/
│   │   ├── kind-main.yaml             # Kind cluster config with Gateway port mappings & cloud node labels
│   │   ├── openbao-values.yaml        # Helm values for OpenBao
│   │   └── otel-collector-values.yaml # Helm values for central OpenTelemetry Collector
│   ├── manifests/
│   │   ├── conn-tester/
│   │   │   └── conn-tester.yaml       # Main cluster Deployment & Service for conn-tester-main
│   │   ├── gateway/
│   │   │   ├── gateway.yaml           # Kubernetes Gateway API Gateway & ReferenceGrants
│   │   │   └── routes.yaml            # HTTPRoutes & GRPCRoutes for Grafana, OpenBao, OTel Collector, and conn-tester
│   │   └── lgtm/
│   │       └── otel-lgtm.yaml         # Grafana LGTM all-in-one deployment & service
│   └── scripts/
│       ├── setup-main.sh              # Deploys the kind cluster, common cloud services, and conn-tester-main
│       ├── status.sh                  # Displays common cluster and gateway status
│       ├── test.sh                    # Verifies Grafana, OpenBao, OTel ingestion, and conn-tester-main via the Gateway
│       └── teardown.sh                # Cleans up edge containers and deletes the main kind cluster
└── openyurt/                          # OpenYurt edge deployment profile (configs, manifests, scripts, README)
    └── README.md                      # Detailed guide on OpenYurt architecture, components, nodes, and devices
└── istio-tunnel/                      # Standalone edge kind cluster + Istio Gateway & reverse tunnel profile
    └── README.md                      # Detailed guide on multi-cluster Istio + reverse tunnel architecture
└── wireguard/                         # Standalone edge kind cluster + WireGuard L3 tunnel profile
    └── README.md                      # Detailed guide on multi-cluster WireGuard L3 tunnel architecture
└── skupper/                           # Standalone edge kind cluster + Skupper Virtual Application Network profile
    └── README.md                      # Detailed guide on multi-cluster Skupper VAN architecture
└── tailscale/                         # Standalone edge kind cluster + Headscale / Tailscale Mesh VPN profile
    └── README.md                      # Detailed guide on multi-cluster Headscale / Tailscale architecture
└── kubevirt-gpu/                      # Real Lima VM clusters + KubeVirt + Mock GPU Plugin + Karmada + WireGuard failover profile
    ├── README.md                      # Quick-start guide for real-VM KubeVirt GPU edge fleet
    └── ARCHITECTURE.md                # Detailed architecture, GPU scheduling, observability & automatic VM connection failover guide
```

---

## Edge Deployment Profiles

The scripts and `mise` tasks accept a deployment profile/type parameter (`--profile <profile>` or `--type <type>`, or via `mise -P <profile>`).

| Profile / Type | Folder | Documentation | Status |
| :--- | :--- | :--- | :--- |
| **`openyurt`** (default) | [`openyurt/`](openyurt/) | [OpenYurt Architecture & Usage Guide](openyurt/README.md) | Supported |
| **`istio-tunnel`** | [`istio-tunnel/`](istio-tunnel/) | [Istio + Reverse Tunnel Multi-Cluster Edge Guide](istio-tunnel/README.md) | Supported |
| **`wireguard`** | [`wireguard/`](wireguard/) | [WireGuard L3 Tunnel Multi-Cluster Edge Guide](wireguard/README.md) | Supported |
| **`skupper`** | [`skupper/`](skupper/) | [Skupper Virtual Application Network (VAN) Edge Guide](skupper/README.md) | Supported |
| **`tailscale`** (alias: `headscale`) | [`tailscale/`](tailscale/) | [Headscale / Tailscale Mesh VPN Edge Guide](tailscale/README.md) | Supported |
| **`kubevirt-gpu`** (alias: `kubevirt`) | [`kubevirt-gpu/`](kubevirt-gpu/) | [Real-VM KubeVirt GPU Edge Fleet Guide](kubevirt-gpu/README.md) & [Architecture Doc](kubevirt-gpu/ARCHITECTURE.md) | Supported |

---

## Prerequisites

- **[mise](https://mise.jdx.dev/)** installed on your machine
- **Docker** or **Podman** container runtime (automatically detected by `scripts/lib/common.sh`)

Install all pinned CLI tools (`kubectl`, `helm`, `kind`, `istioctl`, `jq`, `yq`) via `mise`:

```bash
mise trust
mise install
```

View all available project tasks:

```bash
mise tasks
```

---

## Usage Guide

All tasks support selecting the edge deployment profile via `--profile <profile>` (or `--type <type>`), or by activating a `mise` profile (`mise -P <profile> run <task>`).

### 1. Setup the Main Cluster

Run the `setup-main` task to create the `k8s-main` cluster, install the common cloud services (`common/`), and deploy the selected edge control plane:

```bash
mise run setup-main -- --profile openyurt
```

*(Or using the `mise` profile flag: `mise -P openyurt run setup-main`)*

### 2. Add Edge Nodes

Add an edge node using the selected profile with automatic naming (`k8s-main-edge-1`, `k8s-main-edge-2`, ...) in the default `edge-pool`:

```bash
mise run add-edge -- --profile openyurt
```

Or specify a custom node name, custom edge pool, and autonomy setting:

```bash
mise run add-edge -- --profile openyurt --name edge-factory-1 --pool factory-pool --autonomy true
```

### 3. Check Cluster & Edge Status

Inspect all nodes, edge pools, Gateway routes, and component pods:

```bash
mise run status -- --profile openyurt
```

### 4. Run End-to-End Verification

Deploy the sample edge workload onto the edge pool and verify Grafana, OpenBao, and OTel trace ingestion through the Istio Gateway:

```bash
mise run test -- --profile openyurt
```

### 5. Remove an Edge Node

Drain and remove a specific edge node from the cluster:

```bash
mise run remove-edge -- --profile openyurt --name edge-factory-1
```

### 6. Tear Down the Environment

Delete all edge node containers and tear down the main `kind` cluster:

```bash
mise run teardown -- --profile openyurt
```

---

## Gateway Endpoints & Access Table

All core cloud services are exposed through the **Istio Kubernetes Gateway** (`main-gateway` in `istio-ingress`). The `*.127.0.0.1.nip.io` hostnames resolve automatically to `127.0.0.1` without modifying `/etc/hosts`.

| Service | Protocol / Route | URL / Endpoint | Credentials / Notes |
| :--- | :--- | :--- | :--- |
| **Grafana (LGTM UI)** | `HTTPRoute` (`:8080`) | `http://grafana.127.0.0.1.nip.io:8080` | Anonymous Admin enabled (`admin` / `admin`) |
| **OpenBao UI & API** | `HTTPRoute` (`:8080`) | `http://openbao.127.0.0.1.nip.io:8080` | Root Token: `root` (Seeded secret: `secret/edge/config`) |
| **OTel Collector (HTTP via Host)** | `HTTPRoute` (`:8080`) | `http://otel.127.0.0.1.nip.io:8080/v1/traces` | Accepts `/v1/traces`, `/v1/metrics`, `/v1/logs` |
| **OTel Collector (Direct OTLP/HTTP)** | `HTTPRoute` (`:4318`) | `http://127.0.0.1:4318/v1/traces` | Direct OTLP HTTP listener on port `4318` |
| **OTel Collector (Direct OTLP/gRPC)** | `GRPCRoute` (`:4317`) | `127.0.0.1:4317` | Direct OTLP gRPC listener on port `4317` |
| **Connectivity Tester (`conn-tester-main`)** | `HTTPRoute` (`:8080`) | `http://conn-tester.127.0.0.1.nip.io:8080` | `/ping` (static check + requester logging) & `/proxy` (cross-service proxy test) |

---

## Testing Main <-> Edge Connectivity with `conn-tester`

The [`apps/conn-tester`](apps/conn-tester/README.md) Go service is automatically built, loaded into cluster nodes, and deployed to both the **main cloud tier** (`conn-tester-main`) and **edge nodes** (`conn-tester-edge`).

1. **Validate static connectivity (`/ping`)**:
   ```bash
   curl -s http://conn-tester.127.0.0.1.nip.io:8080/ping | jq
   ```
2. **Test Main -> Edge connectivity (`/proxy`)**:
   ```bash
   curl -s -X POST http://conn-tester.127.0.0.1.nip.io:8080/proxy \
     -H "Content-Type: application/json" \
     -d '{"service":"conn-tester-edge","namespace":"default","port":8080,"path":"/ping","method":"GET"}' | jq
   ```
3. **Test Edge -> Main connectivity (`/proxy` from edge to cloud)**:
   ```bash
   curl -s -X POST http://conn-tester.127.0.0.1.nip.io:8080/proxy \
     -H "Content-Type: application/json" \
     -d '{"service":"conn-tester-edge","namespace":"default","port":8080,"path":"/proxy","method":"POST","body":"{\"service\":\"conn-tester-main\",\"namespace\":\"default\",\"port\":8080,\"path\":\"/ping\",\"method\":\"GET\"}"}' | jq
   ```
