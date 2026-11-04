# Kubernetes Cloud-Edge Playground (`k8s-playground`)

A local cloud-edge Kubernetes testing environment built on **kind**, **OpenYurt**, **Istio (Kubernetes Gateway API)**, **OpenBao**, **OpenTelemetry Collector**, and the **Grafana LGTM** observability stack—orchestrated with **[mise](https://mise.jdx.dev/)** and **`mise-tasks`**.

---

## Architecture Overview

The setup models a hybrid **Cloud + Edge** Kubernetes topology:

1. **Main Cloud Cluster (`k8s-main`)**:
   - Runs the Kubernetes control plane and cloud worker node(s) (`cloud-pool`).
   - Hosts core platform and control services pinned to cloud nodes (`openyurt.io/is-edge-worker=false`):
     - **Istio + Kubernetes Gateway API**: Ingress gateway exposing HTTP (`8080`), HTTPS (`8443`), OTLP gRPC (`4317`), and OTLP HTTP (`4318`) to the host and external edge networks.
     - **OpenBao**: Secrets and PKI management (`openbao` namespace) exposed via `HTTPRoute` and pre-seeded with sample edge configuration secrets.
     - **Grafana LGTM (`grafana/otel-lgtm`)**: Unified observability backend providing **L**oki (logs), **G**rafana (dashboards), **T**empo (traces), and **M**imir/Prometheus (metrics).
     - **Central OpenTelemetry Collector**: Receives OTLP telemetry (gRPC & HTTP) from both cluster-internal services and remote/edge agents, enriches telemetry attributes, and exports pipelines to the Grafana LGTM backend.
     - **OpenYurt Control Plane (`yurt-manager`)**: Manages `NodePool`s (`cloud-pool`, `edge-pool`), edge workload controllers (`YurtAppSet`, `YurtStaticSet`), and edge node autonomy lifecycles.
2. **Edge Nodes (`k8s-main-edge-N`)**:
   - Dynamically provisioned worker node containers attached to the cluster via `mise run add-edge`.
   - Managed by **OpenYurt**:
     - Runs **YurtHub** (`127.0.0.1:10261`) as a static pod on each edge node to proxy and locally cache API server responses (`/var/lib/yurthub`), enabling **edge node autonomy** (`node.openyurt.io/autonomy=true`) during cloud-edge network partitions.
     - Organized into logical **OpenYurt `NodePool`s** (default: `edge-pool`, or custom pools like `factory-floor`, `retail-store`).
     - Automatically runs the **Edge OpenTelemetry Agent** (`DaemonSet` in `observability`) to scrape edge node host metrics and forward edge workload telemetry to the central collector.

### Topology Diagram

```mermaid
flowchart TB
  subgraph Host["Host / External Clients"]
    Browser["Browser / CLI"]
  end

  subgraph CloudCluster["Main Kubernetes Cluster (kind: k8s-main)"]
    subgraph ControlPlane["Control Plane"]
      APIServer["kube-apiserver"]
      YurtMgr["OpenYurt yurt-manager"]
    end

    subgraph CloudPool["OpenYurt NodePool: cloud-pool (openyurt.io/is-edge-worker=false)"]
      Gateway["Istio K8s Gateway\n(main-gateway)"]
      OpenBao["OpenBao\n(Secrets & PKI)"]
      OTelCentral["Central OTel Collector\n(OTLP gRPC 4317 / HTTP 4318)"]
      LGTM["Grafana LGTM Stack\n(Loki, Grafana, Tempo, Prometheus)"]
    end
  end

  subgraph EdgePool["OpenYurt NodePool: edge-pool (openyurt.io/is-edge-worker=true)"]
    subgraph EdgeNode1["Edge Node 1 (k8s-main-edge-1)"]
      YurtHub1["YurtHub Proxy & Local Cache\n(Node Autonomy)"]
      EdgeOTel1["Edge OTel Agent\n(DaemonSet)"]
      EdgeApp1["Edge Workloads\n(YurtAppSet)"]
    end

    subgraph EdgeNodeN["Edge Node N (k8s-main-edge-N)"]
      YurtHubN["YurtHub Proxy & Local Cache\n(Node Autonomy)"]
      EdgeOTelN["Edge OTel Agent\n(DaemonSet)"]
      EdgeAppN["Edge Workloads\n(YurtAppSet)"]
    end
  end

  Browser -->|"HTTP :8080 / OTLP :4317,:4318"| Gateway
  Gateway -->|"HTTPRoute: grafana.127.0.0.1.nip.io"| LGTM
  Gateway -->|"HTTPRoute: openbao.127.0.0.1.nip.io"| OpenBao
  Gateway -->|"HTTPRoute / GRPCRoute"| OTelCentral
  OTelCentral -->|"OTLP Export"| LGTM

  YurtHub1 <-->|"Proxies & Caches"| APIServer
  YurtHubN <-->|"Proxies & Caches"| APIServer
  YurtMgr -->|"Reconciles NodePools & YurtAppSets"| APIServer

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
  participant Yurt as OpenYurt (yurt-manager)

  User->>Task: mise run add-edge -- --name edge-1 --pool edge-pool
  Task->>CP: Ensure OpenYurt NodePool 'edge-pool' exists
  Task->>Runtime: Launch kindest/node container on 'kind' network
  Task->>CP: kubeadm token create + CA cert hash discovery
  Task->>Edge: kubeadm join with edge labels & desired-nodepool
  Edge->>CP: Register Node & wait for Ready
  Task->>Edge: Deploy OpenYurt YurtHub static pod (/etc/kubernetes/manifests/yurthub.yaml)
  Task->>CP: Annotate node with node.openyurt.io/autonomy=true
  Yurt->>CP: Assign node to NodePool & schedule edge DaemonSets / YurtAppSets
```

---

## Repository Structure

```text
.
├── mise.toml                          # Tool versions (kubectl, helm, kind, istioctl, jq, yq) & env vars
├── mise-tasks/                        # Executable mise tasks
│   ├── setup-main                     # Provision main cluster + Istio Gateway, OpenBao, LGTM, OTel, OpenYurt
│   ├── add-edge                       # Provision and join an OpenYurt edge node to the main cluster
│   ├── remove-edge                    # Drain and remove an OpenYurt edge node
│   ├── status                         # Inspect cluster nodes, NodePools, Gateway routes, and pods
│   ├── test                           # Run end-to-end tests across Gateway, OpenBao, OTel, LGTM, and Edge
│   └── teardown                       # Remove all edge nodes and delete the main kind cluster
├── scripts/
│   └── lib/
│       └── common.sh                  # Shared logging, container runtime detection (Docker/Podman), kubectl helpers
├── configs/
│   ├── kind-main.yaml                 # Kind cluster config with Gateway port mappings & kubeadm patches
│   ├── openbao-values.yaml            # Helm values for OpenBao
│   ├── otel-collector-values.yaml     # Helm values for central OpenTelemetry Collector
│   └── openyurt-values.yaml           # Helm values for OpenYurt yurt-manager
└── manifests/
    ├── gateway/
    │   ├── gateway.yaml               # Kubernetes Gateway API Gateway & ReferenceGrants
    │   └── routes.yaml                # HTTPRoutes & GRPCRoutes for Grafana, OpenBao, and OTel Collector
    ├── lgtm/
    │   └── otel-lgtm.yaml             # Grafana LGTM all-in-one deployment & service
    ├── openyurt/
    │   ├── nodepools.yaml             # Default OpenYurt NodePools (cloud-pool, edge-pool)
    │   └── edge-otel-agent.yaml       # Edge OTel Collector DaemonSet for edge nodes
    └── samples/
        └── edge-workload.yaml         # Sample OpenYurt YurtAppSet edge telemetry generator
```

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

### 1. Setup the Main Cluster

Run the `setup-main` task to create the `k8s-main` cluster and install the Istio Kubernetes Gateway, OpenBao, Grafana LGTM, OpenTelemetry Collector, and OpenYurt control plane:

```bash
mise run setup-main
```

### 2. Add OpenYurt Edge Nodes

Add an edge node with automatic naming (`k8s-main-edge-1`, `k8s-main-edge-2`, ...) in the default `edge-pool`:

```bash
mise run add-edge
```

Or specify a custom node name, custom OpenYurt `NodePool` (created automatically if it does not exist), and autonomy setting:

```bash
mise run add-edge -- --name edge-factory-1 --pool factory-pool --autonomy true
```

### 3. Check Cluster & Edge Status

Inspect all nodes, OpenYurt `NodePool` memberships, Gateway routes, and component pods:

```bash
mise run status
```

### 4. Run End-to-End Verification

Deploy the sample OpenYurt `YurtAppSet` (`edge-sensor-simulator`) onto the edge pool and verify Grafana, OpenBao, and OTel trace ingestion through the Istio Gateway:

```bash
mise run test
```

### 5. Remove an Edge Node

Drain and remove a specific edge node from the cluster:

```bash
mise run remove-edge -- --name edge-factory-1
```

### 6. Tear Down the Environment

Delete all edge node containers and tear down the main `kind` cluster:

```bash
mise run teardown
```

---

## Gateway Endpoints & Access Table

All core services are exposed through the **Istio Kubernetes Gateway** (`main-gateway` in `istio-ingress`). The `*.127.0.0.1.nip.io` hostnames resolve automatically to `127.0.0.1` without modifying `/etc/hosts`.

| Service | Protocol / Route | URL / Endpoint | Credentials / Notes |
| :--- | :--- | :--- | :--- |
| **Grafana (LGTM UI)** | `HTTPRoute` (`:8080`) | `http://grafana.127.0.0.1.nip.io:8080` | Anonymous Admin enabled (`admin` / `admin`) |
| **OpenBao UI & API** | `HTTPRoute` (`:8080`) | `http://openbao.127.0.0.1.nip.io:8080` | Root Token: `root` (Seeded secret: `secret/edge/config`) |
| **OTel Collector (HTTP via Host)** | `HTTPRoute` (`:8080`) | `http://otel.127.0.0.1.nip.io:8080/v1/traces` | Accepts `/v1/traces`, `/v1/metrics`, `/v1/logs` |
| **OTel Collector (Direct OTLP/HTTP)** | `HTTPRoute` (`:4318`) | `http://127.0.0.1:4318/v1/traces` | Direct OTLP HTTP listener on port `4318` |
| **OTel Collector (Direct OTLP/gRPC)** | `GRPCRoute` (`:4317`) | `127.0.0.1:4317` | Direct OTLP gRPC listener on port `4317` |

---

## Deploying Edge Workloads with OpenYurt

OpenYurt organizes nodes into `NodePool`s (`cloud-pool` and `edge-pool` out of the box). You can deploy pool-scoped workloads across edge sites using `YurtAppSet` (see `manifests/samples/edge-workload.yaml`):

```bash
kubectl apply -f manifests/samples/edge-workload.yaml
kubectl get yurtappset
kubectl get pods -l app=edge-sensor-simulator -o wide
```

Each edge node also runs:
- **YurtHub** (`kube-system/yurthub-<node>`): caches Kubernetes API state locally on the edge node (`/var/lib/yurthub`) so workloads continue operating if the edge node loses connectivity to the main cluster.
- **Edge OTel Agent** (`observability/edge-otel-agent`): collects edge host metrics (CPU, memory, disk, network) and forwards OTLP signals to the central collector in the main cluster.
