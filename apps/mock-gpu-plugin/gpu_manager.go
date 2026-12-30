package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"log"
	"math"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
)

// GPUConfig controls the simulated GPU inventory registered with kubelet.
type GPUConfig struct {
	ResourceName  string
	ModelName     string
	DeviceCount   int
	MemoryMiB     int
	NodeName      string
	ClusterName   string
	EdgePool      string
	SocketDir     string
	SocketName    string
	KubeletSocket string
}

// MockGPU represents one simulated GPU device exposed via the Kubernetes Device Plugin API
// and reported via DCGM-compatible Prometheus metrics.
type MockGPU struct {
	Index           int       `json:"index"`
	ID              string    `json:"id"`
	UUID            string    `json:"uuid"`
	PCIAddress      string    `json:"pci_address"`
	NUMANode        int64     `json:"numa_node"`
	ModelName       string    `json:"model_name"`
	MemoryTotalMiB  int       `json:"memory_total_mib"`
	Healthy         bool      `json:"healthy"`
	Allocated       bool      `json:"allocated"`
	AllocatedAt     string    `json:"allocated_at,omitempty"`
	AllocationCount int       `json:"allocation_count"`
	XIDError        int       `json:"xid_error"`
	ECCDoubleBitErr int       `json:"ecc_double_bit_errors"`
	FaultReason     string    `json:"fault_reason,omitempty"`
	LastUpdated     time.Time `json:"last_updated"`
}

// GPUManager implements DevicePluginServer, tracks GPU inventory & health,
// broadcasts ListAndWatch updates, and serves live telemetry snapshots.
type GPUManager struct {
	cfg GPUConfig

	mu          sync.RWMutex
	devices     map[string]*MockGPU
	order       []string
	watchers    map[chan struct{}]struct{}
	allocEvents int64
	faultEvents int64
}

func NewGPUManager(cfg GPUConfig) *GPUManager {
	if cfg.ResourceName == "" {
		cfg.ResourceName = "nvidia.com/gpu"
	}
	if cfg.ModelName == "" {
		cfg.ModelName = "NVIDIA-L4-MOCK"
	}
	if cfg.DeviceCount <= 0 {
		cfg.DeviceCount = 2
	}
	if cfg.MemoryMiB <= 0 {
		cfg.MemoryMiB = 24576
	}
	if cfg.NodeName == "" {
		cfg.NodeName, _ = os.Hostname()
	}
	if cfg.ClusterName == "" {
		cfg.ClusterName = "k8s-edge-1"
	}
	if cfg.EdgePool == "" {
		cfg.EdgePool = "edge-pool"
	}
	if cfg.SocketDir == "" {
		cfg.SocketDir = "/var/lib/kubelet/device-plugins"
	}
	if cfg.SocketName == "" {
		cfg.SocketName = "mock-gpu.sock"
	}
	if cfg.KubeletSocket == "" {
		cfg.KubeletSocket = filepath.Join(cfg.SocketDir, "kubelet.sock")
	}

	m := &GPUManager{
		cfg:      cfg,
		devices:  make(map[string]*MockGPU, cfg.DeviceCount),
		order:    make([]string, 0, cfg.DeviceCount),
		watchers: make(map[chan struct{}]struct{}),
	}

	now := time.Now().UTC()
	for i := 0; i < cfg.DeviceCount; i++ {
		id := fmt.Sprintf("mock-gpu-%d", i)
		uuid := deterministicGPUUUID(cfg.ClusterName, cfg.NodeName, id)
		dev := &MockGPU{
			Index:          i,
			ID:             id,
			UUID:           uuid,
			PCIAddress:     fmt.Sprintf("0000:0%x:00.0", i+1),
			NUMANode:       int64(i % 2),
			ModelName:      cfg.ModelName,
			MemoryTotalMiB: cfg.MemoryMiB,
			Healthy:        true,
			LastUpdated:    now,
		}
		m.devices[id] = dev
		m.order = append(m.order, id)
	}

	return m
}

func deterministicGPUUUID(cluster, node, id string) string {
	sum := sha256.Sum256([]byte(cluster + "/" + node + "/" + id))
	h := hex.EncodeToString(sum[:16])
	return fmt.Sprintf("GPU-%s-%s-%s-%s-%s", h[0:8], h[8:12], h[12:16], h[16:20], h[20:32])
}

func (m *GPUManager) Snapshot() []MockGPU {
	m.mu.RLock()
	defer m.mu.RUnlock()

	out := make([]MockGPU, 0, len(m.order))
	for _, id := range m.order {
		out = append(out, *m.devices[id])
	}
	return out
}

func (m *GPUManager) Stats() (total, healthy, allocated int, allocEvents, faultEvents int64) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	total = len(m.order)
	for _, id := range m.order {
		d := m.devices[id]
		if d.Healthy {
			healthy++
		}
		if d.Allocated {
			allocated++
		}
	}
	return total, healthy, allocated, m.allocEvents, m.faultEvents
}

func (m *GPUManager) SetFault(deviceID string, xidError int, eccErrors int, reason string) (MockGPU, error) {
	m.mu.Lock()
	dev, ok := m.devices[deviceID]
	if !ok {
		m.mu.Unlock()
		return MockGPU{}, fmt.Errorf("device %q not found", deviceID)
	}
	if xidError == 0 {
		xidError = 79 // NVIDIA XID 79: GPU has fallen off the bus
	}
	if reason == "" {
		reason = fmt.Sprintf("injected XID %d hardware fault", xidError)
	}
	dev.Healthy = false
	dev.XIDError = xidError
	dev.ECCDoubleBitErr += eccErrors
	dev.FaultReason = reason
	dev.LastUpdated = time.Now().UTC()
	m.faultEvents++
	snapshot := *dev
	m.notifyWatchersLocked()
	m.mu.Unlock()

	log.Printf("[MOCK-GPU] fault injected on device=%s uuid=%s xid=%d reason=%q", dev.ID, dev.UUID, dev.XIDError, dev.FaultReason)
	return snapshot, nil
}

func (m *GPUManager) Recover(deviceID string) (MockGPU, error) {
	m.mu.Lock()
	dev, ok := m.devices[deviceID]
	if !ok {
		m.mu.Unlock()
		return MockGPU{}, fmt.Errorf("device %q not found", deviceID)
	}
	dev.Healthy = true
	dev.XIDError = 0
	dev.FaultReason = ""
	dev.LastUpdated = time.Now().UTC()
	snapshot := *dev
	m.notifyWatchersLocked()
	m.mu.Unlock()

	log.Printf("[MOCK-GPU] device recovered device=%s uuid=%s", dev.ID, dev.UUID)
	return snapshot, nil
}

func (m *GPUManager) Release(deviceID string) (MockGPU, error) {
	m.mu.Lock()
	dev, ok := m.devices[deviceID]
	if !ok {
		m.mu.Unlock()
		return MockGPU{}, fmt.Errorf("device %q not found", deviceID)
	}
	dev.Allocated = false
	dev.AllocatedAt = ""
	dev.LastUpdated = time.Now().UTC()
	snapshot := *dev
	m.mu.Unlock()
	return snapshot, nil
}

func (m *GPUManager) subscribe() chan struct{} {
	ch := make(chan struct{}, 1)
	m.mu.Lock()
	m.watchers[ch] = struct{}{}
	m.mu.Unlock()
	return ch
}

func (m *GPUManager) unsubscribe(ch chan struct{}) {
	m.mu.Lock()
	delete(m.watchers, ch)
	m.mu.Unlock()
}

func (m *GPUManager) notifyWatchersLocked() {
	for ch := range m.watchers {
		select {
		case ch <- struct{}{}:
		default:
		}
	}
}

func (m *GPUManager) buildDeviceList() []*Device {
	m.mu.RLock()
	defer m.mu.RUnlock()

	devs := make([]*Device, 0, len(m.order))
	for _, id := range m.order {
		d := m.devices[id]
		health := HealthHealthy
		if !d.Healthy {
			health = HealthUnhealthy
		}
		devs = append(devs, &Device{
			ID:     d.ID,
			Health: health,
			Topology: &TopologyInfo{
				Nodes: []*NUMANode{{ID: d.NUMANode}},
			},
		})
	}
	return devs
}

// -----------------------------------------------------------------------------
// DevicePluginServer gRPC implementation
// -----------------------------------------------------------------------------

func (m *GPUManager) GetDevicePluginOptions(context.Context, *Empty) (*DevicePluginOptions, error) {
	return &DevicePluginOptions{
		PreStartRequired:                false,
		GetPreferredAllocationAvailable: true,
	}, nil
}

func (m *GPUManager) ListAndWatch(_ *Empty, stream DevicePlugin_ListAndWatchServer) error {
	ch := m.subscribe()
	defer m.unsubscribe(ch)

	if err := stream.Send(&ListAndWatchResponse{Devices: m.buildDeviceList()}); err != nil {
		return err
	}

	ctx := stream.Context()
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-ch:
			if err := stream.Send(&ListAndWatchResponse{Devices: m.buildDeviceList()}); err != nil {
				return err
			}
		}
	}
}

func (m *GPUManager) GetPreferredAllocation(_ context.Context, req *PreferredAllocationRequest) (*PreferredAllocationResponse, error) {
	resp := &PreferredAllocationResponse{
		ContainerResponses: make([]*ContainerPreferredAllocationResponse, 0, len(req.ContainerRequests)),
	}
	for _, creq := range req.ContainerRequests {
		selected := make([]string, 0, creq.AllocationSize)
		seen := make(map[string]struct{})
		for _, id := range creq.MustIncludeDeviceIDs {
			if _, ok := seen[id]; !ok {
				seen[id] = struct{}{}
				selected = append(selected, id)
			}
		}
		avail := append([]string(nil), creq.AvailableDeviceIDs...)
		sort.Strings(avail)
		for _, id := range avail {
			if int32(len(selected)) >= creq.AllocationSize {
				break
			}
			if _, ok := seen[id]; !ok {
				seen[id] = struct{}{}
				selected = append(selected, id)
			}
		}
		resp.ContainerResponses = append(resp.ContainerResponses, &ContainerPreferredAllocationResponse{
			DeviceIDs: selected,
		})
	}
	return resp, nil
}

func (m *GPUManager) Allocate(_ context.Context, req *AllocateRequest) (*AllocateResponse, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	now := time.Now().UTC()
	resp := &AllocateResponse{
		ContainerResponses: make([]*ContainerAllocateResponse, 0, len(req.ContainerRequests)),
	}

	for _, creq := range req.ContainerRequests {
		uuids := make([]string, 0, len(creq.DevicesIDs))
		pciAddrs := make([]string, 0, len(creq.DevicesIDs))
		for _, id := range creq.DevicesIDs {
			dev, ok := m.devices[id]
			if !ok {
				return nil, fmt.Errorf("requested unknown GPU device %q", id)
			}
			if !dev.Healthy {
				return nil, fmt.Errorf("requested GPU device %q is unhealthy (xid=%d)", id, dev.XIDError)
			}
			dev.Allocated = true
			dev.AllocatedAt = now.Format(time.RFC3339)
			dev.AllocationCount++
			dev.LastUpdated = now
			m.allocEvents++
			uuids = append(uuids, dev.UUID)
			pciAddrs = append(pciAddrs, dev.PCIAddress)
		}

		envs := map[string]string{
			"NVIDIA_VISIBLE_DEVICES": strings.Join(uuids, ","),
			"MOCK_GPU_IDS":           strings.Join(creq.DevicesIDs, ","),
			"MOCK_GPU_UUIDS":         strings.Join(uuids, ","),
			"MOCK_GPU_PCI_ADDRS":     strings.Join(pciAddrs, ","),
			"MOCK_GPU_MODEL":         m.cfg.ModelName,
			"MOCK_GPU_MEMORY_MIB":    fmt.Sprintf("%d", m.cfg.MemoryMiB),
			"MOCK_GPU_CLUSTER":       m.cfg.ClusterName,
			"MOCK_GPU_NODE":          m.cfg.NodeName,
		}
		annotations := map[string]string{
			"mock-gpu.k8s-playground.io/allocated-ids":   strings.Join(creq.DevicesIDs, ","),
			"mock-gpu.k8s-playground.io/allocated-uuids": strings.Join(uuids, ","),
		}

		log.Printf("[MOCK-GPU] allocated devices=%v uuids=%v node=%s cluster=%s",
			creq.DevicesIDs, uuids, m.cfg.NodeName, m.cfg.ClusterName)

		resp.ContainerResponses = append(resp.ContainerResponses, &ContainerAllocateResponse{
			Envs:        envs,
			Annotations: annotations,
		})
	}

	return resp, nil
}

func (m *GPUManager) PreStartContainer(context.Context, *PreStartContainerRequest) (*PreStartContainerResponse, error) {
	return &PreStartContainerResponse{}, nil
}

// -----------------------------------------------------------------------------
// Telemetry synthesis for DCGM metrics
// -----------------------------------------------------------------------------

type GPUTelemetry struct {
	UtilPct       float64
	MemUsedMiB    float64
	MemFreeMiB    float64
	TempC         float64
	PowerWatts    float64
	SMClockMHz    float64
}

func (m *GPUManager) SampleTelemetry(dev MockGPU, now time.Time) GPUTelemetry {
	phase := float64(now.Unix()%60)/60.0*2*math.Pi + float64(dev.Index)*1.3
	jitter := math.Sin(phase)

	if !dev.Healthy {
		return GPUTelemetry{
			UtilPct:    0,
			MemUsedMiB: 0,
			MemFreeMiB: float64(dev.MemoryTotalMiB),
			TempC:      92.0 + math.Abs(jitter)*3.0,
			PowerWatts: 18.0,
			SMClockMHz: 210.0,
		}
	}

	if dev.Allocated {
		util := 76.0 + jitter*12.0
		used := float64(dev.MemoryTotalMiB)*0.68 + jitter*512.0
		if used < 0 {
			used = 0
		}
		if used > float64(dev.MemoryTotalMiB) {
			used = float64(dev.MemoryTotalMiB)
		}
		return GPUTelemetry{
			UtilPct:    math.Round(util*10) / 10,
			MemUsedMiB: math.Round(used),
			MemFreeMiB: math.Round(float64(dev.MemoryTotalMiB) - used),
			TempC:      math.Round((71.0+jitter*4.5)*10) / 10,
			PowerWatts: math.Round((62.0+jitter*6.0)*10) / 10,
			SMClockMHz: math.Round(1980.0 + jitter*60.0),
		}
	}

	used := 256.0
	return GPUTelemetry{
		UtilPct:    math.Round((2.0+math.Abs(jitter)*2.0)*10) / 10,
		MemUsedMiB: used,
		MemFreeMiB: float64(dev.MemoryTotalMiB) - used,
		TempC:      math.Round((36.0+jitter*1.5)*10) / 10,
		PowerWatts: math.Round((14.5+jitter*1.0)*10) / 10,
		SMClockMHz: 315.0,
	}
}

// -----------------------------------------------------------------------------
// Unix Socket gRPC Server & Kubelet Registration Lifecycle
// -----------------------------------------------------------------------------

func dialUnix(ctx context.Context, socketPath string) (*grpc.ClientConn, error) {
	return grpc.DialContext(
		ctx,
		"passthrough:///unix://"+socketPath,
		grpc.WithTransportCredentials(insecure.NewCredentials()),
		grpc.WithContextDialer(func(ctx context.Context, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, "unix", socketPath)
		}),
	)
}

// ServeAndRegister starts the gRPC DevicePlugin Unix socket server and registers
// with kubelet. It returns the active gRPC server and the full plugin socket path.
func (m *GPUManager) ServeAndRegister(ctx context.Context) (*grpc.Server, string, error) {
	if err := os.MkdirAll(m.cfg.SocketDir, 0o755); err != nil {
		return nil, "", fmt.Errorf("failed creating socket dir %s: %w", m.cfg.SocketDir, err)
	}
	pluginSocket := filepath.Join(m.cfg.SocketDir, m.cfg.SocketName)
	_ = os.Remove(pluginSocket)

	lis, err := net.Listen("unix", pluginSocket)
	if err != nil {
		return nil, "", fmt.Errorf("failed listening on %s: %w", pluginSocket, err)
	}
	_ = os.Chmod(pluginSocket, 0o660)

	srv := grpc.NewServer()
	RegisterDevicePluginServer(srv, m)

	go func() {
		if err := srv.Serve(lis); err != nil {
			log.Printf("[MOCK-GPU] gRPC server exited: %v", err)
		}
	}()

	// Verify our own gRPC socket is accepting connections before registering with kubelet.
	probeCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	probeConn, err := dialUnix(probeCtx, pluginSocket)
	if err != nil {
		srv.Stop()
		return nil, "", fmt.Errorf("failed self-probing plugin socket %s: %w", pluginSocket, err)
	}
	_, err = NewDevicePluginClient(probeConn).GetDevicePluginOptions(probeCtx, &Empty{})
	_ = probeConn.Close()
	if err != nil {
		srv.Stop()
		return nil, "", fmt.Errorf("self-probe GetDevicePluginOptions failed: %w", err)
	}

	if err := m.registerWithKubelet(ctx); err != nil {
		srv.Stop()
		return nil, "", err
	}

	log.Printf("[MOCK-GPU] registered resource=%q count=%d socket=%s with kubelet=%s",
		m.cfg.ResourceName, m.cfg.DeviceCount, pluginSocket, m.cfg.KubeletSocket)
	return srv, pluginSocket, nil
}

func (m *GPUManager) registerWithKubelet(ctx context.Context) error {
	regCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()

	conn, err := dialUnix(regCtx, m.cfg.KubeletSocket)
	if err != nil {
		return fmt.Errorf("failed dialing kubelet socket %s: %w", m.cfg.KubeletSocket, err)
	}
	defer conn.Close()

	client := NewRegistrationClient(conn)
	_, err = client.Register(regCtx, &RegisterRequest{
		Version:      DevicePluginVersion,
		Endpoint:     m.cfg.SocketName,
		ResourceName: m.cfg.ResourceName,
		Options: &DevicePluginOptions{
			PreStartRequired:                false,
			GetPreferredAllocationAvailable: true,
		},
	})
	if err != nil {
		return fmt.Errorf("kubelet registration failed: %w", err)
	}
	return nil
}

// RunDevicePluginLoop serves the DevicePlugin gRPC server and automatically restarts/re-registers
// if kubelet restarts and removes our socket file (standard Kubernetes device plugin lifecycle).
func (m *GPUManager) RunDevicePluginLoop(ctx context.Context) error {
	for {
		srv, pluginSocket, err := m.ServeAndRegister(ctx)
		if err != nil {
			log.Printf("[MOCK-GPU] ServeAndRegister error (retrying in 5s): %v", err)
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(5 * time.Second):
				continue
			}
		}

		ticker := time.NewTicker(3 * time.Second)
		reRegister := false
		for !reRegister {
			select {
			case <-ctx.Done():
				ticker.Stop()
				srv.GracefulStop()
				_ = os.Remove(pluginSocket)
				return nil
			case <-ticker.C:
				if _, statErr := os.Stat(pluginSocket); os.IsNotExist(statErr) {
					log.Printf("[MOCK-GPU] plugin socket %s disappeared (kubelet restart detected); re-registering...", pluginSocket)
					reRegister = true
				}
			}
		}
		ticker.Stop()
		srv.Stop()
	}
}
