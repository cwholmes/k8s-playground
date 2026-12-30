# Mock GPU Device Plugin, KubeVirt GPU Webhook & Failover Router (`mock-gpu-plugin`)

A multi-mode Go service built for the [`kubevirt-gpu`](../../kubevirt-gpu/README.md) edge profile in `k8s-playground`.

## Modes

| Mode (`--mode`) | Where It Runs | Responsibility |
| :--- | :--- | :--- |
| **`plugin`** (default) | Edge cluster `DaemonSet` (`gpu-system`) | Implements a wire-compatible Kubernetes **`deviceplugin/v1beta1`** gRPC server registering simulated `nvidia.com/gpu` devices with `kubelet`, serves **NVIDIA DCGM-compatible Prometheus metrics** on `:9400/metrics`, and exposes a REST API (`/devices`, `/devices/{id}/fault`, `/devices/{id}/recover`) to inject GPU XID/ECC faults and trigger live `ListAndWatch` health updates. |
| **`webhook`** | Edge cluster `Deployment` (`gpu-system`) | `MutatingAdmissionWebhook` targeting KubeVirt `virt-launcher` pods. Reads `gpu.k8s-playground.io/count` and `gpu.k8s-playground.io/resource` annotations and injects `nvidia.com/gpu` resource requests/limits onto the `compute` container so `kube-scheduler` and `kubelet` enforce real GPU scheduling and allocation for KubeVirt VMs without physical PCIe VFIO hardware. |
| **`router`** | Main cluster `Deployment` (`kubevirt-hub`) | Control-plane **VM Connection Failover Router**. Probes registered edge clusters over the WireGuard L3 tunnel (`wg0`), detects when an edge cluster goes offline and the KubeVirt VM becomes healthy on a standby edge cluster, updates the control-plane `Endpoints/gpu-vm-edge` resource, and exports failover metrics on `:8095/metrics`. |

## Running Unit Tests

```bash
cd apps/mock-gpu-plugin
go test -v -race ./...
```
