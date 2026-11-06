# OpenYurt Edge Deployment Profile (`openyurt`)

This folder contains the configurations, Kubernetes manifests, sample workloads/device definitions, and lifecycle scripts for demonstrating **[OpenYurt](https://openyurt.io/)** as the cloud-edge orchestration layer in `k8s-playground`.

---

## How OpenYurt Achieves the Cloud-Edge Architecture

OpenYurt extends upstream Kubernetes non-intrusively to manage edge nodes and devices across unreliable or intermittent wide-area networks while preserving standard Kubernetes APIs:

1. **Cloud-Edge Node Separation**:
   - Main cluster cloud nodes (`workload-tier=cloud`) are labeled with `openyurt.io/is-edge-worker=false` and grouped into the `cloud-pool` `NodePool`. Core platform services (Istio Gateway, OpenBao, Grafana LGTM, Central OTel Collector, and `yurt-manager`) run exclusively on cloud nodes.
   - Edge worker nodes (`workload-tier=edge`) are labeled with `openyurt.io/is-edge-worker=true` and assigned to edge `NodePool`s (`edge-pool` by default, or site-specific pools such as `factory-pool`).
2. **Edge Node Autonomy via `YurtHub`**:
   - In standard Kubernetes, losing connectivity to `kube-apiserver` causes `kubelet` to fail health checks and the control plane to evict pods from disconnected nodes.
   - OpenYurt deploys **`YurtHub`** as a local static pod on every edge node. `YurtHub` acts as a transparent local proxy (`127.0.0.1:10261`) between edge components (`kubelet`, `kube-proxy`, edge pods) and the cloud `kube-apiserver`, caching API responses locally on disk (`/var/lib/yurthub`).
   - When an edge node is annotated with `node.openyurt.io/autonomy=true`, `yurt-manager` prevents pod eviction during cloud-edge network partitions, and `YurtHub` serves cached state locally so edge workloads and device drivers continue running—even across edge node reboots.
3. **Site-Scoped Pool Management (`NodePool` & `YurtAppSet`)**:
   - Edge sites are modeled as **`NodePool`** custom resources. Nodes joining a `NodePool` automatically inherit pool-level labels, annotations, and taints.
   - Workloads and device services are deployed across multiple edge pools using **`YurtAppSet`**, which automatically reconciles per-pool `Deployment`s or `StatefulSet`s with pool-specific topology affinities.
4. **End-to-End Edge Telemetry**:
   - The **`edge-otel-agent`** `DaemonSet` automatically schedules onto every node with `openyurt.io/is-edge-worker=true`, scraping host resource metrics and exposing local OTLP ports (`14317` gRPC / `14318` HTTP) for edge workloads and device drivers before forwarding telemetry to the central OpenTelemetry Collector in the main cluster.

### OpenYurt Architecture Diagram

```mermaid
flowchart TB
  subgraph CloudCluster["Main Cluster (k8s-main)"]
    subgraph ControlPlane["Kubernetes Control Plane"]
      APIServer["kube-apiserver"]
      YurtMgr["OpenYurt yurt-manager\n(NodePool, YurtAppSet, Autonomy Controllers)"]
    end

    subgraph CloudPool["OpenYurt NodePool: cloud-pool (openyurt.io/is-edge-worker=false)"]
      Gateway["Istio K8s Gateway"]
      OpenBao["OpenBao"]
      OTelCentral["Central OTel Collector"]
      LGTM["Grafana LGTM Stack"]
    end
  end

  subgraph EdgePool["OpenYurt NodePool: edge-pool (openyurt.io/is-edge-worker=true)"]
    subgraph EdgeNode["Edge Node (k8s-main-edge-N)"]
      YurtHub["YurtHub Static Pod\n(Proxy :10261 + Local Cache /var/lib/yurthub)"]
      Kubelet["kubelet"]
      EdgeOTel["Edge OTel Agent\n(DaemonSet :14317/:14318)"]
      YurtApp["Edge Workloads\n(YurtAppSet)"]
      EdgeDevice["Edge Device Driver / Simulator\n(Modbus / MQTT / EdgeX)"]
    end
  end

  Kubelet -->|"API Requests"| YurtHub
  YurtApp -->|"In-Cluster API"| YurtHub
  YurtHub <-->|"Proxies when online /\nCaches when offline"| APIServer
  YurtMgr -->|"Reconciles NodePools,\nYurtAppSets & Autonomy"| APIServer

  YurtApp -->|"OTLP"| EdgeOTel
  EdgeDevice -->|"OTLP Device Metrics"| EdgeOTel
  EdgeOTel -->|"OTLP gRPC"| OTelCentral
  OTelCentral -->|"OTLP"| LGTM
```

---

## OpenYurt Components Used

| Component | Kind / Location | Role in the Architecture |
| :--- | :--- | :--- |
| **`yurt-manager`** | `Deployment` (`kube-system`) | Central OpenYurt controller manager running on cloud nodes. Includes controllers for `NodePool`, `YurtAppSet`, `YurtStaticSet`, `YurtAppDaemon`, `PlatformAdmin` (IoT/EdgeX), node autonomy/lifecycle, and CSR approval. |
| **`YurtHub`** | Static `Pod` (`kube-system/yurthub-<node>`) | Runs on each edge node (`--working-mode=edge`). Proxies traffic to `kube-apiserver` and persists responses under `/var/lib/yurthub` to provide offline autonomy. |
| **`NodePool`** | CRD (`apps.openyurt.io/v1beta1`) | Groups nodes into logical pools (`cloud-pool` of type `Cloud`, `edge-pool` of type `Edge`, or custom pools). Manages pool-wide labels, annotations, and taints. |
| **`YurtAppSet`** | CRD (`apps.openyurt.io/v1beta1`) | Multi-pool workload controller that creates and manages independent `Deployment` or `StatefulSet` instances per target `NodePool`. |
| **`YurtStaticSet`** | CRD (`apps.openyurt.io/v1beta1`) | Manages and upgrades static pods (such as `YurtHub`) across edge nodes. |
| **`edge-otel-agent`** | `DaemonSet` (`observability`) | Targets `openyurt.io/is-edge-worker=true` nodes to collect edge host metrics and receive local OTLP traces/metrics/logs from edge apps and devices. |

---

## Folder Structure

```text
openyurt/
├── README.md                            # This guide
├── configs/
│   └── openyurt-values.yaml             # Helm values for OpenYurt yurt-manager
├── manifests/
│   ├── nodepools.yaml                   # Default OpenYurt NodePools (cloud-pool, edge-pool)
│   ├── edge-otel-agent.yaml             # Edge OpenTelemetry Collector DaemonSet & ConfigMap
│   └── samples/
│       ├── conn-tester-edge.yaml        # YurtAppSet & Service for the Go connectivity tester on edge-pool
│       ├── edge-workload.yaml           # Sample YurtAppSet telemetry workload
│       └── edge-device.yaml             # Sample edge device profile & YurtAppSet device driver
└── scripts/
    ├── setup-main.sh                    # Labels cloud nodes, installs yurt-manager, applies NodePools, edge OTel agent & conn-tester-edge
    ├── add-edge.sh                      # Provisions a kind edge container, loads conn-tester image, joins cluster, deploys YurtHub & autonomy
    ├── remove-edge.sh                   # Drains and removes an OpenYurt edge node container
    ├── status.sh                        # Displays OpenYurt NodePools, node labels, yurt-manager, yurthub, and YurtAppSets
    ├── test.sh                          # Verifies OpenYurt edge nodes, deploys YurtAppSet workloads, and tests Main <-> Edge connectivity
    └── teardown.sh                      # Removes all OpenYurt edge node containers
```

---

## Deploying the Main Cluster & Adding Edge Nodes

### 1. Deploy the Main Cluster with the `openyurt` Profile

From the repository root, run `setup-main` with `--profile openyurt` (or `mise -P openyurt`):

```bash
mise run setup-main -- --profile openyurt
```

This executes `common/scripts/setup-main.sh` followed by `openyurt/scripts/setup-main.sh`, which:
1. Labels cloud nodes with `openyurt.io/is-edge-worker=false` and assigns cloud workers to `cloud-pool`.
2. Installs `yurt-manager` in `kube-system` using `openyurt/configs/openyurt-values.yaml`.
3. Applies `openyurt/manifests/nodepools.yaml` (`cloud-pool` and `edge-pool`), `openyurt/manifests/edge-otel-agent.yaml`, and `openyurt/manifests/samples/conn-tester-edge.yaml`.

### 2. Deploy a New Edge Node

To provision a new edge node container and join it to the default `edge-pool`:

```bash
mise run add-edge -- --profile openyurt
```

To deploy a named edge node into a custom `NodePool` (for example, `factory-pool`) with node autonomy enabled:

```bash
mise run add-edge -- --profile openyurt --name edge-factory-1 --pool factory-pool --autonomy true
```

Under the hood, `openyurt/scripts/add-edge.sh` performs the following steps:
1. Creates the target `NodePool` (`factory-pool`) if it does not already exist.
2. Starts a new `kindest/node` container on the `kind` network labeled with `openyurt.io/edge-node=true`.
3. Generates a `kubeadm` bootstrap token from the control plane and joins the node with `openyurt.io/is-edge-worker=true` and `apps.openyurt.io/desired-nodepool=<pool>`.
4. Deploys the `YurtHub` static pod manifest (`/etc/kubernetes/manifests/yurthub.yaml`) configured in `edge` working mode with local cache storage at `/var/lib/yurthub`.
5. Annotates the node with `node.openyurt.io/autonomy=true`.

### 3. Inspect Edge Nodes and NodePools

```bash
mise run status -- --profile openyurt
```

Or directly via `kubectl`:

```bash
kubectl get nodes -L openyurt.io/is-edge-worker,apps.openyurt.io/desired-nodepool,workload-tier
kubectl get nodepools
kubectl get pods -n kube-system -l k8s-app=yurthub -o wide
```

### 4. Remove an Edge Node

```bash
mise run remove-edge -- --profile openyurt --name edge-factory-1
```

---

## Adding Devices and Deploying Device Workloads

OpenYurt supports two complementary patterns for onboarding and managing edge devices across `NodePool`s:

### Pattern 1: Pool-Scoped Device Drivers & Simulators (`YurtAppSet`)

You can model device profiles (`ConfigMap`) and deploy protocol drivers (Modbus, MQTT, OPC-UA, BACnet, or simulated sensors) across specific `NodePool`s using `YurtAppSet`.

A ready-to-use example is provided in [`openyurt/manifests/samples/edge-device.yaml`](manifests/samples/edge-device.yaml), which defines:
- **`edge-device-profile-thermostat` (`ConfigMap`)**: Models a Modbus `TH-4000` industrial thermostat with `TemperatureCelsius` and `TargetSetpointCelsius` device resources.
- **`edge-device-thermostat` (`YurtAppSet`)**: Deploys the device driver onto every edge pool listed under `spec.pools` (default: `edge-pool`), tolerates `node.openyurt.io/autonomy`, and streams OTLP device metrics (`edge.device.temperature.celsius`) to the node-local `edge-otel-agent` (`hostPort: 14318`), which forwards them to the central collector and Grafana LGTM.

#### Deploy the Sample Edge Device

```bash
# Ensure at least one OpenYurt edge node is running in 'edge-pool'
mise run add-edge -- --profile openyurt

# Deploy the device profile and YurtAppSet device driver
kubectl apply -f openyurt/manifests/samples/edge-device.yaml

# Verify the YurtAppSet and device driver pod on the edge node
kubectl get yurtappset edge-device-thermostat
kubectl get pods -l app=edge-device-thermostat -o wide
```

#### Target Devices on a Specific Edge Site / NodePool

To attach a device to a dedicated site (e.g., `factory-pool`):
1. Provision the edge node in that pool:
   ```bash
   mise run add-edge -- --profile openyurt --name edge-factory-1 --pool factory-pool
   ```
2. Label the node with hardware/device capabilities if the device is physically attached to a single node:
   ```bash
   kubectl label node edge-factory-1 iot.openyurt.io/has-modbus-bus=true
   ```
3. Add `factory-pool` to `spec.pools` in `openyurt/manifests/samples/edge-device.yaml` and re-apply:
   ```bash
   kubectl apply -f openyurt/manifests/samples/edge-device.yaml
   ```

### Pattern 2: OpenYurt IoT Dock (`yurt-iot-dock` & EdgeX Foundry Integration)

For full lifecycle management of industrial IoT devices as native Kubernetes CRDs (`Device`, `DeviceProfile`, `DeviceService`), OpenYurt provides **`yurt-iot-dock`** controlled by the `PlatformAdmin` CRD in `yurt-manager`:

1. **`PlatformAdmin` CRD (`iot.openyurt.io`)**: Automatically deploys EdgeX Foundry core services and the `yurt-iot-dock` shim into a target OpenYurt `NodePool`.
2. **`DeviceProfile` & `DeviceService` CRDs**: Define the capabilities and protocol driver (e.g., `device-virtual`, `device-modbus`, `device-mqtt`, `device-rest`) synchronized between Kubernetes and the edge node.
3. **`Device` CRD**: Represents an individual physical or virtual device instance in Kubernetes. Users can inspect device readings via `kubectl get device -o yaml` and update desired device actuation states directly through `kubectl patch device`.

### Passing Physical Host Devices (USB / Serial / GPIO) into Edge Node Containers

When testing with physical hardware connected to your Linux host (such as a USB serial adapter `/dev/ttyUSB0` or video device `/dev/video0`):
1. Mount the device into the edge node container or pass it via a Kubernetes `hostPath` volume in your `YurtAppSet` pod template:
   ```yaml
   volumeMounts:
     - name: usb-serial
       mountPath: /dev/ttyUSB0
   volumes:
     - name: usb-serial
       hostPath:
         path: /dev/ttyUSB0
         type: CharDevice
   ```
2. Use `nodeSelector` or `NodePool` placement in the `YurtAppSet` to schedule the driver pod onto the edge node where the device is attached.
