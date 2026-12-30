package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/test/bufconn"
)

// mockKubeletRegistration simulates kubelet's v1beta1.Registration gRPC server over a Unix socket.
type mockKubeletRegistration struct {
	mu   sync.Mutex
	reqs []*RegisterRequest
}

func (k *mockKubeletRegistration) Register(_ context.Context, req *RegisterRequest) (*Empty, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	k.reqs = append(k.reqs, req)
	return &Empty{}, nil
}

func TestDevicePluginGRPCFullLifecycle(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// 1. Start mock kubelet v1beta1.Registration gRPC server over bufconn (full HTTP/2 + wireProtoCodec)
	kubeletLis := bufconn.Listen(1 << 20)
	kubeletSrv := grpc.NewServer()
	mockKubelet := &mockKubeletRegistration{}
	RegisterRegistrationServer(kubeletSrv, mockKubelet)
	go func() { _ = kubeletSrv.Serve(kubeletLis) }()
	defer kubeletSrv.Stop()

	mgr := NewGPUManager(GPUConfig{
		ResourceName: "nvidia.com/gpu",
		ModelName:    "NVIDIA-L4-MOCK",
		DeviceCount:  2,
		MemoryMiB:    24576,
		NodeName:     "edge-node-1",
		ClusterName:  "k8s-edge-1",
		EdgePool:     "gpu-edge-pool",
		SocketName:   "mock-gpu.sock",
	})

	// Exercise Registration/Register RPC over gRPC with wire-compatible v1beta1 protobuf framing
	regConn, err := grpc.DialContext(
		ctx,
		"passthrough:///bufnet-kubelet",
		grpc.WithTransportCredentials(insecure.NewCredentials()),
		grpc.WithContextDialer(func(context.Context, string) (net.Conn, error) { return kubeletLis.Dial() }),
	)
	if err != nil {
		t.Fatalf("failed dialing mock kubelet: %v", err)
	}
	defer regConn.Close()

	_, err = NewRegistrationClient(regConn).Register(ctx, &RegisterRequest{
		Version:      DevicePluginVersion,
		Endpoint:     mgr.cfg.SocketName,
		ResourceName: mgr.cfg.ResourceName,
		Options: &DevicePluginOptions{
			PreStartRequired:                false,
			GetPreferredAllocationAvailable: true,
		},
	})
	if err != nil {
		t.Fatalf("Registration.Register RPC failed: %v", err)
	}

	mockKubelet.mu.Lock()
	if len(mockKubelet.reqs) != 1 {
		mockKubelet.mu.Unlock()
		t.Fatalf("expected 1 registration, got %d", len(mockKubelet.reqs))
	}
	reg := mockKubelet.reqs[0]
	mockKubelet.mu.Unlock()

	if reg.Version != "v1beta1" || reg.Endpoint != "mock-gpu.sock" || reg.ResourceName != "nvidia.com/gpu" {
		t.Fatalf("unexpected registration payload: %+v", reg)
	}
	if reg.Options == nil || !reg.Options.GetPreferredAllocationAvailable {
		t.Fatalf("expected GetPreferredAllocationAvailable=true, got %+v", reg.Options)
	}

	// 2. Start DevicePlugin gRPC server and exercise all v1beta1.DevicePlugin RPCs
	pluginLis := bufconn.Listen(1 << 20)
	pluginSrv := grpc.NewServer()
	RegisterDevicePluginServer(pluginSrv, mgr)
	go func() { _ = pluginSrv.Serve(pluginLis) }()
	defer pluginSrv.Stop()

	conn, err := grpc.DialContext(
		ctx,
		"passthrough:///bufnet-plugin",
		grpc.WithTransportCredentials(insecure.NewCredentials()),
		grpc.WithContextDialer(func(context.Context, string) (net.Conn, error) { return pluginLis.Dial() }),
	)
	if err != nil {
		t.Fatalf("failed dialing plugin server: %v", err)
	}
	defer conn.Close()
	client := NewDevicePluginClient(conn)

	// GetDevicePluginOptions
	opts, err := client.GetDevicePluginOptions(ctx, &Empty{})
	if err != nil || !opts.GetPreferredAllocationAvailable {
		t.Fatalf("GetDevicePluginOptions failed: opts=%+v err=%v", opts, err)
	}

	// ListAndWatch initial list + live fault update
	stream, err := client.ListAndWatch(ctx, &Empty{})
	if err != nil {
		t.Fatalf("ListAndWatch failed: %v", err)
	}
	initial, err := stream.Recv()
	if err != nil {
		t.Fatalf("ListAndWatch initial Recv failed: %v", err)
	}
	if len(initial.Devices) != 2 || initial.Devices[0].Health != HealthHealthy || initial.Devices[1].Health != HealthHealthy {
		t.Fatalf("unexpected initial devices: %+v", initial.Devices)
	}

	// GetPreferredAllocation
	pref, err := client.GetPreferredAllocation(ctx, &PreferredAllocationRequest{
		ContainerRequests: []*ContainerPreferredAllocationRequest{
			{
				AvailableDeviceIDs: []string{"mock-gpu-1", "mock-gpu-0"},
				AllocationSize:     1,
			},
		},
	})
	if err != nil || len(pref.ContainerResponses) != 1 || len(pref.ContainerResponses[0].DeviceIDs) != 1 {
		t.Fatalf("GetPreferredAllocation failed: %+v err=%v", pref, err)
	}
	if pref.ContainerResponses[0].DeviceIDs[0] != "mock-gpu-0" {
		t.Fatalf("expected deterministic mock-gpu-0, got %v", pref.ContainerResponses[0].DeviceIDs)
	}

	// Allocate
	alloc, err := client.Allocate(ctx, &AllocateRequest{
		ContainerRequests: []*ContainerAllocateRequest{
			{DevicesIDs: []string{"mock-gpu-0"}},
		},
	})
	if err != nil {
		t.Fatalf("Allocate failed: %v", err)
	}
	envs := alloc.ContainerResponses[0].Envs
	if envs["MOCK_GPU_IDS"] != "mock-gpu-0" || envs["MOCK_GPU_MODEL"] != "NVIDIA-L4-MOCK" || !strings.HasPrefix(envs["NVIDIA_VISIBLE_DEVICES"], "GPU-") {
		t.Fatalf("unexpected allocated envs: %+v", envs)
	}

	// Inject fault on mock-gpu-1 -> ListAndWatch must stream an Unhealthy update immediately
	if _, err := mgr.SetFault("mock-gpu-1", 79, 2, "PCIe link lost"); err != nil {
		t.Fatalf("SetFault failed: %v", err)
	}
	update, err := stream.Recv()
	if err != nil {
		t.Fatalf("ListAndWatch update Recv failed: %v", err)
	}
	if update.Devices[1].ID != "mock-gpu-1" || update.Devices[1].Health != HealthUnhealthy {
		t.Fatalf("expected mock-gpu-1 Unhealthy, got %+v", update.Devices[1])
	}

	// Attempting to allocate an unhealthy GPU must fail
	if _, err := client.Allocate(ctx, &AllocateRequest{
		ContainerRequests: []*ContainerAllocateRequest{{DevicesIDs: []string{"mock-gpu-1"}}},
	}); err == nil {
		t.Fatalf("expected Allocate to reject unhealthy GPU")
	}

	// PreStartContainer
	if _, err := client.PreStartContainer(ctx, &PreStartContainerRequest{DevicesIDs: []string{"mock-gpu-0"}}); err != nil {
		t.Fatalf("PreStartContainer failed: %v", err)
	}
}

func TestPluginHTTPAndDCGMMetrics(t *testing.T) {
	mgr := NewGPUManager(GPUConfig{
		DeviceCount: 2,
		ClusterName: "k8s-edge-1",
		NodeName:    "lima-k8s-edge-1",
		EdgePool:    "gpu-pool",
	})
	mux := NewPluginHTTPMux(mgr)

	// Inject fault via HTTP POST
	req := httptest.NewRequest(http.MethodPost, "/devices/mock-gpu-0/fault", strings.NewReader(`{"xid_error":48,"reason":"double-bit ECC"}`))
	rec := httptest.NewRecorder()
	mux.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on fault injection, got %d: %s", rec.Code, rec.Body.String())
	}

	// Verify DCGM Prometheus metrics output
	mreq := httptest.NewRequest(http.MethodGet, "/metrics", nil)
	mrec := httptest.NewRecorder()
	mux.ServeHTTP(mrec, mreq)
	body := mrec.Body.String()

	for _, expected := range []string{
		"DCGM_FI_DEV_GPU_UTIL{",
		"DCGM_FI_DEV_FB_USED{",
		"DCGM_FI_DEV_GPU_TEMP{",
		"DCGM_FI_DEV_XID_ERRORS{",
		`mock_gpu_device_healthy{gpu="0"`,
		"} 48\n",
	} {
		if !strings.Contains(body, expected) {
			t.Fatalf("metrics output missing %q:\n%s", expected, body)
		}
	}

	// Recover via HTTP POST
	rreq := httptest.NewRequest(http.MethodPost, "/devices/mock-gpu-0/recover", nil)
	rrec := httptest.NewRecorder()
	mux.ServeHTTP(rrec, rreq)
	if rrec.Code != http.StatusOK {
		t.Fatalf("expected 200 on recover, got %d", rrec.Code)
	}
}

func TestVirtLauncherMutatingWebhook(t *testing.T) {
	mux := NewWebhookHTTPMux("nvidia.com/gpu")

	review := AdmissionReview{
		APIVersion: "admission.k8s.io/v1",
		Kind:       "AdmissionReview",
		Request: &AdmissionRequest{
			UID:       "req-123",
			Namespace: "default",
			Object: json.RawMessage(`{
				"metadata": {
					"name": "virt-launcher-gpu-inference-vm-abcde",
					"annotations": {
						"gpu.k8s-playground.io/count": "1",
						"gpu.k8s-playground.io/resource": "nvidia.com/gpu"
					}
				},
				"spec": {
					"containers": [
						{
							"name": "compute",
							"resources": {
								"requests": {"memory": "512Mi"}
							}
						}
					]
				}
			}`),
		},
	}
	payload, _ := json.Marshal(review)
	req := httptest.NewRequest(http.MethodPost, "/mutate", bytes.NewReader(payload))
	rec := httptest.NewRecorder()
	mux.ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected HTTP 200, got %d: %s", rec.Code, rec.Body.String())
	}

	var out AdmissionReview
	if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil {
		t.Fatalf("failed decoding response: %v", err)
	}
	if out.Response == nil || !out.Response.Allowed || out.Response.Patch == "" {
		t.Fatalf("expected allowed response with JSONPatch, got %+v", out.Response)
	}

	patchBytes, err := base64.StdEncoding.DecodeString(out.Response.Patch)
	if err != nil {
		t.Fatalf("invalid base64 patch: %v", err)
	}
	var ops []jsonPatchOp
	if err := json.Unmarshal(patchBytes, &ops); err != nil {
		t.Fatalf("invalid patch JSON: %v", err)
	}
	if len(ops) != 2 {
		t.Fatalf("expected 2 patch ops (requests + limits), got %+v", ops)
	}
	if ops[0].Path != "/spec/containers/0/resources/requests/nvidia.com~1gpu" || ops[0].Value != "1" {
		t.Fatalf("unexpected request patch op: %+v", ops[0])
	}
}

type recordingUpdater struct {
	mu      sync.Mutex
	synced  []EdgeVMTarget
	updates int
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(req *http.Request) (*http.Response, error) {
	return f(req)
}

func (u *recordingUpdater) SyncEndpoints(_ context.Context, _, _ string, targets []EdgeVMTarget) error {
	u.mu.Lock()
	defer u.mu.Unlock()
	u.synced = append([]EdgeVMTarget(nil), targets...)
	u.updates++
	return nil
}

func TestVMFailoverRouterAutomaticCutover(t *testing.T) {
	// Edge 1 starts healthy, then fails; Edge 2 becomes healthy (Karmada failover target).
	// Use an in-process RoundTripper so the test runs reliably even in loopback-restricted sandboxes.
	edge1Healthy := true
	edge2Healthy := false

	updater := &recordingUpdater{}
	router := NewVMFailoverRouter("default", "gpu-vm-edge", updater)
	router.probeClient = &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			switch req.URL.Host {
			case "10.100.0.2:30900":
				if !edge1Healthy {
					rec.WriteHeader(http.StatusServiceUnavailable)
				} else {
					writeJSON(rec, http.StatusOK, map[string]string{"status": "ok", "vm_name": "gpu-inference-vm-e1"})
				}
			case "10.100.0.3:30900":
				if !edge2Healthy {
					rec.WriteHeader(http.StatusServiceUnavailable)
				} else {
					writeJSON(rec, http.StatusOK, map[string]string{"status": "ok", "vm_name": "gpu-inference-vm-e2"})
				}
			default:
				rec.WriteHeader(http.StatusBadGateway)
			}
			return rec.Result(), nil
		}),
	}
	_ = router.UpsertTarget(EdgeVMTarget{ClusterName: "k8s-edge-1", TunnelIP: "10.100.0.2", ServicePort: 30900, Priority: 1})
	_ = router.UpsertTarget(EdgeVMTarget{ClusterName: "k8s-edge-2", TunnelIP: "10.100.0.3", ServicePort: 30900, Priority: 2})

	// Initial reconcile -> edge 1 active
	if err := router.ReconcileOnce(context.Background()); err != nil {
		t.Fatalf("ReconcileOnce #1 failed: %v", err)
	}
	if got := router.Status()["active_cluster"]; got != "k8s-edge-1" {
		t.Fatalf("expected active_cluster=k8s-edge-1, got %v", got)
	}
	if len(updater.synced) != 1 || updater.synced[0].ClusterName != "k8s-edge-1" {
		t.Fatalf("expected synced endpoint k8s-edge-1, got %+v", updater.synced)
	}

	// Simulate edge 1 going offline and VM booting on edge 2
	edge1Healthy = false
	edge2Healthy = true

	if err := router.ReconcileOnce(context.Background()); err != nil {
		t.Fatalf("ReconcileOnce #2 failed: %v", err)
	}
	st := router.Status()
	if st["active_cluster"] != "k8s-edge-2" {
		t.Fatalf("expected active_cluster=k8s-edge-2 after failover, got %v", st["active_cluster"])
	}
	if st["failover_count"] != int64(1) {
		t.Fatalf("expected failover_count=1, got %v", st["failover_count"])
	}
	if len(updater.synced) != 1 || updater.synced[0].ClusterName != "k8s-edge-2" {
		t.Fatalf("expected synced endpoint k8s-edge-2, got %+v", updater.synced)
	}
	if !strings.Contains(router.RenderMetrics(), `controlplane_vm_failover_total{service="default/gpu-vm-edge"} 1`) {
		t.Fatalf("expected failover counter metric in:\n%s", router.RenderMetrics())
	}
}
