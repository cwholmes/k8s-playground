# Real-VM KubeVirt GPU Edge Fleet Profile (`kubevirt-gpu`)

This profile demonstrates a **multi-cluster Cloud-Edge Kubernetes architecture running on real Lima Linux VMs** (instead of `kind`) for **GPU-bound KubeVirt Virtual Machines**, featuring:

* **Real VM Kubernetes Nodes (`Lima` + `kubeadm`)**: Both the control plane cluster (`k8s-main`) and standalone edge clusters (`k8s-edge-1`, `k8s-edge-2`, ...) run on real Ubuntu LTS VMs connected over `lima:user-v2` with native Linux kernel WireGuard.
* **Custom Mock GPU Kubernetes Device Plugin (`apps/mock-gpu-plugin`)**: Wire-compatible `deviceplugin/v1beta1` gRPC server registering `nvidia.com/gpu` with `kubelet`, a `virt-launcher` MutatingAdmissionWebhook for KubeVirt GPU allocation, and a DCGM-compatible Prometheus exporter with live fault injection.
* **Multi-Cluster Scheduling & Automated Failover**: **Karmada** on `k8s-main` schedules KubeVirt `VirtualMachine`s onto GPU-enabled edge clusters and automatically fails them over when an edge cluster goes offline.
* **Control-Plane Networking with Automatic Connection Failover**: Encrypted **WireGuard L3 tunnels (`wg0`)** + **`vm-failover-router`** + **Istio `DestinationRule` outlier detection** automatically cut over client connections hitting `http://gpu-vm.127.0.0.1.nip.io:8080` to the new edge cluster hosting the VM.
* **Unified Observability**: Edge OTel Collectors scrape **Cluster/Node health**, **DCGM GPU telemetry**, and **KubeVirt VM metrics**, forwarding everything over WireGuard into **Grafana LGTM** with a pre-imported fleet dashboard.

For the full design, scheduling sequence, and failover architecture, read **[`ARCHITECTURE.md`](ARCHITECTURE.md)**.

---

## Prerequisites

* **[Lima (`limactl`)](https://lima-vm.io/)** installed (`brew install lima` on macOS)
* **Docker** or **Podman** (used to build the local `conn-tester`, `wg-tunnel`, and `mock-gpu-plugin` container images before importing them into Lima VM containerd)
* **CLI tools** installed via `mise install` (`kubectl`, `helm`, `jq`, `yq`, `openssl`)
* **Recommended host resources**: At least **12–16 GB RAM** for running `k8s-main` (6 GiB) + two edge VMs (4 GiB each) simultaneously

---

## Folder Structure

```text
kubevirt-gpu/
├── README.md                              # Quick-start & operational usage guide
├── ARCHITECTURE.md                        # Deep-dive architecture, scheduling & failover document
├── configs/
│   ├── lima-main.yaml                     # Real Ubuntu LTS Lima VM template for k8s-main
│   └── lima-edge.yaml                     # Real Ubuntu LTS Lima VM template for edge clusters (+ workers)
├── manifests/
│   ├── cloud-hub-network.yaml             # WireGuard Hub, vm-failover-router, gpu-vm-edge Service, Istio DestinationRule & HTTPRoutes
│   ├── karmada-gpu-policy.yaml            # Karmada PropagationPolicy with GPU affinity & automated clusterFailover
│   ├── kubevirt-cr.yaml                   # KubeVirt operator CR (auto-detects /dev/kvm vs QEMU emulation)
│   ├── mock-gpu-plugin.yaml               # Custom mock GPU Device Plugin DaemonSet & virt-launcher MutatingWebhook
│   ├── edge-otel-agent.yaml               # Edge OTel Collector scraping host/K8s + DCGM GPU + KubeVirt VM metrics
│   ├── hub-otel-scraper.yaml              # Hub OTel scraper for vm-failover-router metrics
│   ├── grafana-dashboard.json             # Pre-built Grafana dashboard for Edge Clusters, GPUs, VMs & Failover
│   └── samples/
│       ├── gpu-vm.yaml                    # KubeVirt GPU VirtualMachine + NodePort Service (30900)
│       └── conn-tester-edge.yaml          # Cross-cluster connectivity tester workload
└── scripts/
    ├── setup-main.sh                      # Installs WireGuard Hub, vm-failover-router, Karmada & Grafana dashboard
    ├── add-edge.sh                        # Provisions Lima edge VM(s), KubeVirt, mock GPU plugin, OTel, WireGuard & Karmada join
    ├── remove-edge.sh                     # Deregisters and deletes an edge VM cluster
    ├── status.sh                          # Displays VMs, WireGuard peers, Karmada clusters, GPUs, KubeVirt VMs & active route
    ├── test.sh                            # End-to-end verification + optional live offline failover test (TEST_FAILOVER=true)
    └── teardown.sh                        # Deletes all edge Lima VMs and Karmada kubeconfig
```

---

## Usage Guide

### 1. Provision the Main Control Plane VM Cluster (`k8s-main`)

```bash
mise run setup-main -- --profile kubevirt-gpu
# or:
mise -P kubevirt-gpu run setup-main
```

### 2. Provision Two Standalone Edge VM Clusters (`k8s-edge-1` & `k8s-edge-2`)

```bash
mise run add-edge -- --profile kubevirt-gpu --name k8s-edge-1 --pool gpu-edge-pool
mise run add-edge -- --profile kubevirt-gpu --name k8s-edge-2 --pool gpu-edge-pool
```

*(Optional: add `--workers 1` directly to `./kubevirt-gpu/scripts/add-edge.sh --name k8s-edge-1 --workers 1` to create a multi-node edge VM cluster capable of intra-cluster KubeVirt live migration as well as inter-cluster failover.)*

### 3. Inspect Fleet Status, GPU Capacity & Active Routing

```bash
mise run status -- --profile kubevirt-gpu
```

### 4. Deploy the GPU KubeVirt VM & Run End-to-End Verification

```bash
mise run test -- --profile kubevirt-gpu
```

To also run the **live automatic failover test** (which stops the active edge Lima VM, waits for Karmada to reschedule `gpu-inference-vm` onto the standby edge cluster, and verifies traffic cuts over automatically through `main-gateway`):

```bash
TEST_FAILOVER=true mise run test -- --profile kubevirt-gpu
```

### 5. Control-Plane Endpoints & Observability

| Service | Endpoint | Purpose |
| :--- | :--- | :--- |
| **Active KubeVirt GPU VM** | `http://gpu-vm.127.0.0.1.nip.io:8080/` | Routed through `k8s-main` Istio Gateway → WireGuard → active edge cluster VM (auto-fails over!) |
| **VM Failover Router API** | `http://gpu-router.127.0.0.1.nip.io:8080/status` | Active edge cluster, health probe latencies, and failover counter |
| **WireGuard Hub API** | `http://wg-tunnel.127.0.0.1.nip.io:8080/status` | Connected edge VM peers and L3 kernel routes |
| **Grafana Fleet Dashboard** | `http://grafana.127.0.0.1.nip.io:8080/d/kubevirt-gpu-edge-fleet` | Edge cluster health, DCGM GPU metrics/XID faults, KubeVirt VMIs, and failover metrics |

### 6. Inject a Mock GPU Hardware Fault (XID 79)

```bash
PLUGIN_POD=$(kubectl --context lima-k8s-edge-1 get pod -n gpu-system -l app.kubernetes.io/name=mock-gpu-device-plugin -o jsonpath='{.items[0].metadata.name}')

# Inject XID 79 fault on mock-gpu-1 (triggers kubelet ListAndWatch Unhealthy + DCGM_FI_DEV_XID_ERRORS=79)
kubectl --context lima-k8s-edge-1 exec -n gpu-system "${PLUGIN_POD}" -- \
  wget -qO- --post-data='{"xid_error":79,"reason":"PCIe link lost"}' http://127.0.0.1:9400/devices/mock-gpu-1/fault

# Observe reduced allocatable GPUs on the edge VM node
kubectl --context lima-k8s-edge-1 get nodes -o custom-columns="NAME:.metadata.name,CAP:.status.capacity.nvidia\.com/gpu,ALLOC:.status.allocatable.nvidia\.com/gpu"

# Recover mock-gpu-1
kubectl --context lima-k8s-edge-1 exec -n gpu-system "${PLUGIN_POD}" -- \
  wget -qO- --post-data='' http://127.0.0.1:9400/devices/mock-gpu-1/recover
```

### 7. Tear Down All Lima VMs

```bash
mise run teardown -- --profile kubevirt-gpu
```
