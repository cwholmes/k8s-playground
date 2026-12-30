# Architecture, Scheduling, Observability & Automatic VM Connection Failover (`kubevirt-gpu`)

This document describes the end-to-end design for running **GPU-bound KubeVirt Virtual Machines** across a fleet of **autonomous, real VM-based edge Kubernetes clusters** managed from a central **control plane cluster (`k8s-main`)**, with **unified observability** and **automatic failover for client connections** when an edge node or edge cluster goes offline.

---

## 1. High-Level System Architecture

Unlike single-cluster edge topologies (where edge worker nodes join the cloud `kube-apiserver`) or container-in-container (`kind`) emulations, the `kubevirt-gpu` profile provisions **real Ubuntu LTS Linux VMs via Lima + `kubeadm`**:

* **Control Plane Cluster (`k8s-main`)**:
  * Runs on a dedicated Lima VM (`kubevirt-gpu/configs/lima-main.yaml`) attached to the shared `lima:user-v2` L2/L3 network.
  * Hosts the common cloud platform (`common/`): **Istio + Kubernetes Gateway API** (`main-gateway`), **OpenBao**, **Central OpenTelemetry Collector**, and **Grafana LGTM**.
  * Hosts the multi-cluster fleet and connectivity control plane:
    * **Karmada** (`karmada-system`): Fleet-wide CRD scheduler & health-driven failover orchestrator managing KubeVirt `VirtualMachine` placement across edge clusters.
    * **WireGuard L3 Hub (`wg-tunnel-hub`)**: Terminates encrypted L3 WireGuard tunnels (`wg0`, `10.100.0.1/24`) from every edge cluster, providing direct Pod/Service/API reachability across non-overlapping CIDRs.
    * **Control-Plane VM Failover Router (`vm-failover-router`)**: Continuously probes edge KubeVirt VM endpoints over `wg0`, updates `Endpoints/gpu-vm-edge` on `k8s-main`, and exports failover metrics.
* **Autonomous Edge Clusters (`k8s-edge-1`, `k8s-edge-2`, ...)**:
  * Each edge site runs its own independent Kubernetes control plane (`kubeadm` + Flannel) on real Lima VMs (`kubevirt-gpu/configs/lima-edge.yaml`), optionally scaled with additional GPU worker VMs (`--workers N`).
  * Runs **KubeVirt** (native `/dev/kvm` when nested virtualization is available, automatic QEMU software emulation fallback otherwise), the custom **`mock-gpu-plugin`** (`deviceplugin/v1beta1` gRPC server + DCGM exporter + `virt-launcher` mutating webhook), **`wg-tunnel-spoke`**, and **`edge-otel-agent`**.

```mermaid
flowchart TB
  Client["External Client\nhttp://gpu-vm.127.0.0.1.nip.io:8080"] --> MainGW

  subgraph MainCluster["Control Plane Cluster — Lima VM: k8s-main (10.244.0.0/16 | wg0: 10.100.0.1)"]
    MainGW["Istio main-gateway\n(HTTPRoute: gpu-vm-edge-route)\n+ DestinationRule outlierDetection"]
    SvcVM["Selectorless Service:\ndefault/gpu-vm-edge"]
    Router["vm-failover-router\n(Probes edge VMs over wg0,\nsyncs Endpoints/gpu-vm-edge)"]
    Karmada["Karmada Control Plane\n(PropagationPolicy + clusterFailover)"]
    WGHub["wg-tunnel-hub\n(WireGuard wg0: 10.100.0.1/24)"]
    OTelMain["Central OTel Collector"]
    LGTM["Grafana LGTM\n(Cluster + DCGM GPU + KubeVirt Dashboards)"]

    MainGW --> SvcVM
    Router -.->|"Updates active\nEndpoint IP:Port"| SvcVM
    SvcVM --> WGHub
    Router -->|"Health Probes"| WGHub
    Karmada -->|"API & Health Checks"| WGHub
    OTelMain --> LGTM
  end

  subgraph Edge1["Edge Cluster 1 — Lima VM(s): k8s-edge-1 (10.245.0.0/16 | wg0: 10.100.0.2)"]
    WG1["wg-tunnel-spoke\n(10.100.0.2)"]
    KV1["KubeVirt + mock-gpu-plugin\n(2x NVIDIA-L4-MOCK)\nActive VM: gpu-inference-vm\nNodePort :30900"]
    OTel1["edge-otel-agent\n(Host + K8s + DCGM + KubeVirt)"]
    WG1 --- KV1
    OTel1 -->|"OTLP :30317"| WG1
  end

  subgraph Edge2["Edge Cluster 2 — Lima VM(s): k8s-edge-2 (10.246.0.0/16 | wg0: 10.100.0.3)"]
    WG2["wg-tunnel-spoke\n(10.100.0.3)"]
    KV2["KubeVirt + mock-gpu-plugin\n(2x NVIDIA-L4-MOCK)\nStandby GPU Capacity\n(Failover Target)"]
    OTel2["edge-otel-agent\n(Host + K8s + DCGM + KubeVirt)"]
    WG2 --- KV2
    OTel2 -->|"OTLP :30317"| WG2
  end

  WGHub <==>|"WireGuard UDP :51820\n10.100.0.1 <-> 10.100.0.2"| WG1
  WGHub <==>|"WireGuard UDP :51820\n10.100.0.1 <-> 10.100.0.3"| WG2
  WGHub -->|"OTLP Telemetry"| OTelMain
```

---

## 2. Two-Tier GPU Scheduling Architecture

Scheduling a GPU-bound KubeVirt VM across a multi-cluster edge fleet happens in **two cooperating tiers**:

### Tier 1: Inter-Cluster Placement (Karmada on `k8s-main`)

1. The user submits `VirtualMachine/gpu-inference-vm` and `Service/gpu-vm-service` alongside `PropagationPolicy/gpu-vm-failover-policy` (`kubevirt-gpu/manifests/karmada-gpu-policy.yaml`) to the **Karmada API server** on `k8s-main`.
2. Karmada evaluates candidate member clusters using:
   * **`clusterAffinity`**: Selects only edge clusters labeled `k8s-playground.io/gpu-enabled=true` (and optionally a site-specific `k8s-playground.io/edge-pool`).
   * **`spreadConstraints` (`minGroups: 1`, `maxGroups: 1`) + `replicaScheduling` (`dynamicWeight: AvailableReplicas`)**: Selects a single healthy edge cluster with available capacity.
   * **Cluster Health Taints (`cluster.karmada.io/not-ready`, `cluster.karmada.io/unreachable`)**: Configured with `tolerationSeconds: 20` and `failover.cluster.purgeMode: Directly`.
3. Karmada pushes the `VirtualMachine` and `Service` manifests over the WireGuard tunnel (`https://10.100.0.<N+1>:6443`) to the winning edge cluster (e.g., `k8s-edge-1`).

### Tier 2: Intra-Cluster GPU Scheduling & Allocation (`kube-scheduler` + Custom `mock-gpu-plugin`)

Once the `VirtualMachine` lands on an edge cluster, our custom Go service [`apps/mock-gpu-plugin`](../apps/mock-gpu-plugin/README.md) bridges KubeVirt VMs with Kubernetes' native Device Plugin scheduling pipeline without requiring physical PCIe VFIO hardware:

```mermaid
sequenceDiagram
  autonumber
  participant Karmada as Karmada (k8s-main)
  participant VC as KubeVirt virt-controller
  participant WH as mock-gpu-webhook
  participant Sched as kube-scheduler
  participant Kubelet as kubelet (Edge VM)
  participant Plugin as mock-gpu-plugin (gRPC v1beta1)
  participant QEMU as virt-launcher / QEMU VM

  Note over Kubelet,Plugin: At node boot: Plugin registers nvidia.com/gpu (count=2) over kubelet.sock
  Karmada->>VC: Propagate VirtualMachine (annotation gpu.k8s-playground.io/count=1)
  VC->>WH: CREATE Pod virt-launcher-gpu-inference-vm-*
  WH-->>VC: JSONPatch: add nvidia.com/gpu=1 to compute requests & limits
  Sched->>Kubelet: Bind virt-launcher to node with allocatable nvidia.com/gpu >= 1
  Kubelet->>Plugin: gRPC Allocate(["mock-gpu-0"])
  Plugin-->>Kubelet: Envs (NVIDIA_VISIBLE_DEVICES, MOCK_GPU_IDS, PCI_ADDRS)
  Note over Plugin: Marks mock-gpu-0 allocated -> DCGM util rises to ~76%
  Kubelet->>QEMU: Launch virt-launcher + boot Alpine/CirrOS VM
```

#### How `mock-gpu-plugin` Works vs. Real Hardware

| Capability | Local Lima VM Example (`mock-gpu-plugin`) | Production Bare-Metal / PCIe GPU Node |
| :--- | :--- | :--- |
| **Kubelet Registration** | Real Kubernetes `deviceplugin/v1beta1` gRPC server over `/var/lib/kubelet/device-plugins/mock-gpu.sock` registering `nvidia.com/gpu` | NVIDIA GPU Operator (`nvidia-device-plugin` / KubeVirt `vfio-pci` or vGPU device plugin) |
| **VM GPU Request Path** | `VirtualMachine` carries annotation `gpu.k8s-playground.io/count: "1"`; `mock-gpu-webhook` mutates the `virt-launcher` pod's `compute` container to request `nvidia.com/gpu: 1` | `VirtualMachine.spec.template.spec.domain.devices.gpus` references `nvidia.com/<model>` permitted in `KubeVirt.spec.configuration.permittedHostDevices`; `virt-controller` adds the resource request and libvirt attaches `<hostdev>` |
| **Health Monitoring & Faults** | `POST /devices/{id}/fault` injects an XID/ECC error and immediately streams `Health: "Unhealthy"` over `ListAndWatch` so `kubelet` decrements `Allocatable` GPUs | NVIDIA GPU Feature Discovery / DCGM health checks stream `Unhealthy` to `kubelet` on real XID 48/79/94 faults |
| **Metrics Exposition** | Built-in `:9400/metrics` emitting standard `DCGM_FI_DEV_*` Prometheus metrics | NVIDIA `dcgm-exporter` DaemonSet on `:9400/metrics` |

---

## 3. Control-Plane Networking & Automatic Connection Failover

A core challenge in multi-cluster edge architectures is keeping **client connections stable** when a KubeVirt VM moves from one edge cluster (`k8s-edge-1`) to another (`k8s-edge-2`) after an outage.

### 3.1 Network Addressing & Overlay Design

Every cluster receives strictly non-overlapping CIDRs so packets route natively across Layer 3 without NAT collisions:

| Cluster | Provider | Pod CIDR | Service CIDR | WireGuard (`wg0`) IP | Host API Port |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `k8s-main` | Lima VM | `10.244.0.0/16` | `10.96.0.0/12` | `10.100.0.1/24` | `6443` |
| `k8s-edge-1` | Lima VM(s) | `10.245.0.0/16` | `10.112.0.0/16` | `10.100.0.2/24` | `6444` |
| `k8s-edge-2` | Lima VM(s) | `10.246.0.0/16` | `10.113.0.0/16` | `10.100.0.3/24` | `6445` |
| `k8s-edge-N` | Lima VM(s) | `10.<244+N>.0.0/16` | `10.<111+N>.0.0/16` | `10.100.0.<N+1>/24` | `6443+N` |

* Because each node is a real Ubuntu LTS Lima VM with the kernel `wireguard` module loaded, `wg-tunnel-hub` and `wg-tunnel-spoke` establish encrypted kernel-space WireGuard tunnels over `lima:user-v2`.
* External clients **never connect directly to edge sites** (which may sit behind NAT/firewalls). All north-south traffic terminates at `main-gateway` on `k8s-main` (`http://gpu-vm.127.0.0.1.nip.io:8080`, or TCP/gRPC/SSH via `TCPRoute`/`GRPCRoute`).

### 3.2 Two-Layer Automatic Connection Failover

To achieve fast, zero-manual-intervention connection cutover, `k8s-main` combines **data-plane** and **control-plane** failover:

1. **Control-Plane Authoritative Route Sync (`vm-failover-router`):**
   * Each edge cluster exposes the KubeVirt VM via a deterministic `Service/gpu-vm-service` (`NodePort: 30900`), reachable from `k8s-main` at `http://10.100.0.<N+1>:30900`.
   * `vm-failover-router` on `k8s-main` polls each registered edge target every 3 seconds over `wg0`.
   * It reconciles the selectorless Kubernetes `Endpoints/gpu-vm-edge` in `k8s-main` to contain **only** the healthy edge cluster(s) where `gpu-inference-vm` is actively serving traffic.
   * When active cluster ownership shifts (`k8s-edge-1` → `k8s-edge-2`), it increments `controlplane_vm_failover_total` and flips `controlplane_edge_vm_active`.
2. **Data-Plane Fast Ejection (Istio `DestinationRule`):**
   * `DestinationRule/gpu-vm-edge-failover` configures Envoy with `connectTimeout: 2s`, `maxRetries: 3`, and aggressive `outlierDetection` (`consecutive5xxErrors: 1`, `consecutiveGatewayErrors: 1`, `interval: 3s`, `baseEjectionTime: 15s`, `maxEjectionPercent: 100`).
   * If a live request hits a dying edge tunnel before the next control-plane reconcile tick, Envoy immediately ejects the dead endpoint and retries.

### 3.3 End-to-End Offline Failover Sequence

```mermaid
sequenceDiagram
  autonumber
  participant Client as External Client
  participant GW as k8s-main Istio Gateway
  participant Router as vm-failover-router
  participant Karmada as Karmada Control Plane
  participant E1 as Edge 1 (k8s-edge-1)
  participant E2 as Edge 2 (k8s-edge-2)

  Client->>GW: GET http://gpu-vm.127.0.0.1.nip.io:8080
  GW->>E1: WireGuard wg0 -> 10.100.0.2:30900
  E1-->>Client: 200 OK (vm_name=gpu-inference-vm on k8s-edge-1)

  Note over E1: Edge 1 goes offline (limactl stop k8s-edge-1 / WAN cut)
  Router->>E1: Health probe 10.100.0.2:30900/healthz (timeout)
  Router->>GW: Remove 10.100.0.2 from Endpoints/gpu-vm-edge
  Karmada->>E1: API heartbeat timeout -> Cluster Ready=False/Unknown
  Note over Karmada: After tolerationSeconds (20s), clusterFailover triggers
  Karmada->>E2: Reschedule VirtualMachine/gpu-inference-vm + Service/gpu-vm-service
  Note over E2: mock-gpu-webhook + mock-gpu-plugin allocate GPU; KubeVirt boots VM
  Router->>E2: Health probe 10.100.0.3:30900/healthz -> 200 OK
  Router->>GW: Update Endpoints/gpu-vm-edge -> 10.100.0.3:30900
  Client->>GW: GET http://gpu-vm.127.0.0.1.nip.io:8080
  GW->>E2: WireGuard wg0 -> 10.100.0.3:30900
  E2-->>Client: 200 OK (vm_name=gpu-inference-vm on k8s-edge-2)
```

### 3.4 Intra-Cluster Live Migration vs. Offline Node/Cluster Failover

| Failure Scenario | Trigger | Recovery Mechanism | GPU & Storage Considerations |
| :--- | :--- | :--- | :--- |
| **Planned edge node drain / maintenance** (within a multi-node edge cluster created via `--workers 1`) | `kubectl drain <edge-node>` | KubeVirt **`LiveMigrate`** (`evictionStrategy: LiveMigrate`) transfers VM memory live to a healthy peer node in the same edge cluster | Live migration requires shared RWX storage (or `containerDisk`) and mediated/vGPU devices (PCIe passthrough GPUs require hot-unplug or cold restart) |
| **Unplanned single edge worker outage** (within a multi-node edge cluster) | Worker VM crashes or loses network | Kubernetes `node.kubernetes.io/unreachable` taint + Node Health Check fences the dead node; KubeVirt `runStrategy: Always` **recreates** the VMI on a surviving GPU node | Cannot live-migrate from a dead node; cold restart onto another GPU node recovers the VM |
| **Entire edge cluster / site offline** | Edge site power/WAN loss (`limactl stop k8s-edge-1`) | **Karmada `clusterFailover`** evicts the VM from `k8s-edge-1` and reschedules it to `k8s-edge-2`; **`vm-failover-router`** cuts over `Endpoints/gpu-vm-edge` | Stateless/`containerDisk` VMs boot immediately; stateful VM disks use **CDI + S3/MinIO snapshots** or **VolSync** async PVC replication |

---

## 4. Unified Observability Pipeline

All three observability domains stream into `k8s-main`'s Central OpenTelemetry Collector and **Grafana LGTM** (`http://grafana.127.0.0.1.nip.io:8080/d/kubevirt-gpu-edge-fleet`), enriched with `k8s.cluster.name`, `k8s.node.name`, and `edge.pool`:

1. **Edge Cluster & Node Health**:
   * Collected on each edge cluster by `edge-otel-agent` (`hostmetrics` + `k8s_cluster` receivers reporting CPU, memory, disk, network, and Kubernetes `Node` Ready/Pressure conditions) and pushed over WireGuard (`10.100.0.1:30317`).
   * Control-plane cluster reachability and failover latency are scraped on `k8s-main` from `vm-failover-router:8095/metrics` (`controlplane_edge_vm_target_healthy`, `controlplane_edge_vm_active`, `controlplane_edge_vm_probe_latency_ms`, `controlplane_vm_failover_total`).
2. **GPU Health & Telemetry (DCGM)**:
   * `edge-otel-agent`'s `prometheus` receiver scrapes `mock-gpu-dcgm-exporter.gpu-system.svc.cluster.local:9400/metrics` every 10s, shipping `DCGM_FI_DEV_GPU_UTIL`, `DCGM_FI_DEV_FB_USED`, `DCGM_FI_DEV_FB_FREE`, `DCGM_FI_DEV_GPU_TEMP`, `DCGM_FI_DEV_POWER_USAGE`, `DCGM_FI_DEV_SM_CLOCK`, `DCGM_FI_DEV_XID_ERRORS`, `DCGM_FI_DEV_ECC_DBE_VOL_TOTAL`, `mock_gpu_device_healthy`, and `mock_gpu_device_allocated`.
3. **KubeVirt VM Health**:
   * `edge-otel-agent`'s `prometheus` receiver discovers KubeVirt `virt-handler`, `virt-controller`, and `virt-api` pods in namespace `kubevirt` and scrapes `:8443/metrics` (`kubevirt_vmi_phase_count`, `kubevirt_vmi_cpu_usage_seconds_total`, `kubevirt_vmi_memory_used_bytes`, `kubevirt_vmi_migration_*`, `kubevirt_vm_error_status_*`).

---

## 5. Extending This Example Toward Production

* **Pull-Mode Karmada (`karmada-agent`)**: In production behind strict outbound-only edge firewalls, switch the Karmada `Cluster` `syncMode` from `Push` to `Pull` (or pair with Tailscale/Headscale) so edge sites never need to expose port `6443`, even over the tunnel.
* **Stateful VM Disks Across Sites**: Deploy **CDI (Containerized Data Importer)** with **VolSync** (Restic/Rclone/Syncthing) or MinIO/S3-backed periodic VM snapshots (`VirtualMachineSnapshot`) so failed-over VMs restore from their most recent disk checkpoint.
* **Node Fencing Inside Multi-Node Edge Clusters**: Add **Node Health Check (NHC)** + **Self Node Remediation (SNR)** / IPMI fence agents to prevent split-brain RWX storage access before KubeVirt recreates a stateful VMI on a healthy node.
* **Non-HTTP VM Protocols (SSH / VNC / gRPC)**: Add Kubernetes Gateway API `TCPRoute` / `TLSRoute` / `GRPCRoute` rules on `main-gateway` pointing to `Service/gpu-vm-edge` (and add matching ports to `gpu-vm-service` and `vm-failover-router`) so SSH, SPICE/VNC console, and gRPC inference streams all fail over transparently through `k8s-main`.
