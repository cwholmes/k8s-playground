package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

type FaultRequest struct {
	XIDError        int    `json:"xid_error"`
	ECCDoubleBitErr int    `json:"ecc_double_bit_errors"`
	Reason          string `json:"reason"`
}

// NewPluginHTTPMux serves:
//   - GET  /healthz              : readiness/liveness
//   - GET  /metrics              : NVIDIA DCGM-compatible Prometheus metrics
//   - GET  /devices              : JSON inventory of simulated GPUs
//   - POST /devices/{id}/fault   : inject GPU hardware/XID fault (triggers kubelet ListAndWatch)
//   - POST /devices/{id}/recover : recover GPU to Healthy (triggers kubelet ListAndWatch)
//   - POST /devices/{id}/release : mark simulated GPU as idle/unallocated
func NewPluginHTTPMux(mgr *GPUManager) *http.ServeMux {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		total, healthy, allocated, _, _ := mgr.Stats()
		writeJSON(w, http.StatusOK, map[string]any{
			"status":        "ok",
			"resource_name": mgr.cfg.ResourceName,
			"model_name":    mgr.cfg.ModelName,
			"cluster_name":  mgr.cfg.ClusterName,
			"node_name":     mgr.cfg.NodeName,
			"edge_pool":     mgr.cfg.EdgePool,
			"gpu_total":     total,
			"gpu_healthy":   healthy,
			"gpu_allocated": allocated,
			"timestamp":     time.Now().UTC().Format(time.RFC3339),
		})
	})

	mux.HandleFunc("/metrics", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
		_, _ = io.WriteString(w, RenderDCGMMetrics(mgr, time.Now().UTC()))
	})

	mux.HandleFunc("/devices", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"resource_name": mgr.cfg.ResourceName,
			"cluster_name":  mgr.cfg.ClusterName,
			"node_name":     mgr.cfg.NodeName,
			"edge_pool":     mgr.cfg.EdgePool,
			"devices":       mgr.Snapshot(),
			"timestamp":     time.Now().UTC().Format(time.RFC3339),
		})
	})

	mux.HandleFunc("/devices/", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
			return
		}
		trimmed := strings.TrimPrefix(r.URL.Path, "/devices/")
		parts := strings.Split(trimmed, "/")
		if len(parts) != 2 || parts[0] == "" {
			writeJSON(w, http.StatusNotFound, map[string]string{"error": "expected /devices/{id}/{fault|recover|release}"})
			return
		}
		deviceID, action := parts[0], parts[1]

		switch action {
		case "fault":
			var req FaultRequest
			if r.Body != nil {
				_ = json.NewDecoder(io.LimitReader(r.Body, 1<<16)).Decode(&req)
			}
			dev, err := mgr.SetFault(deviceID, req.XIDError, req.ECCDoubleBitErr, req.Reason)
			if err != nil {
				writeJSON(w, http.StatusNotFound, map[string]string{"error": err.Error()})
				return
			}
			writeJSON(w, http.StatusOK, map[string]any{"status": "fault_injected", "device": dev})

		case "recover":
			dev, err := mgr.Recover(deviceID)
			if err != nil {
				writeJSON(w, http.StatusNotFound, map[string]string{"error": err.Error()})
				return
			}
			writeJSON(w, http.StatusOK, map[string]any{"status": "recovered", "device": dev})

		case "release":
			dev, err := mgr.Release(deviceID)
			if err != nil {
				writeJSON(w, http.StatusNotFound, map[string]string{"error": err.Error()})
				return
			}
			writeJSON(w, http.StatusOK, map[string]any{"status": "released", "device": dev})

		default:
			writeJSON(w, http.StatusNotFound, map[string]string{"error": "unknown action: " + action})
		}
	})

	return mux
}

// RenderDCGMMetrics renders NVIDIA DCGM Exporter compatible Prometheus exposition text
// along with mock device plugin health and allocation gauges.
func RenderDCGMMetrics(mgr *GPUManager, now time.Time) string {
	devs := mgr.Snapshot()
	_, _, _, allocEvents, faultEvents := mgr.Stats()

	var sb strings.Builder
	sb.WriteString("# HELP DCGM_FI_DEV_GPU_UTIL GPU utilization (in %).\n")
	sb.WriteString("# TYPE DCGM_FI_DEV_GPU_UTIL gauge\n")
	for _, d := range devs {
		t := mgr.SampleTelemetry(d, now)
		fmt.Fprintf(&sb, "DCGM_FI_DEV_GPU_UTIL{%s} %.1f\n", dcgmLabels(mgr, d), t.UtilPct)
	}

	sb.WriteString("# HELP DCGM_FI_DEV_FB_USED Framebuffer memory used (in MiB).\n")
	sb.WriteString("# TYPE DCGM_FI_DEV_FB_USED gauge\n")
	for _, d := range devs {
		t := mgr.SampleTelemetry(d, now)
		fmt.Fprintf(&sb, "DCGM_FI_DEV_FB_USED{%s} %.0f\n", dcgmLabels(mgr, d), t.MemUsedMiB)
	}

	sb.WriteString("# HELP DCGM_FI_DEV_FB_FREE Framebuffer memory free (in MiB).\n")
	sb.WriteString("# TYPE DCGM_FI_DEV_FB_FREE gauge\n")
	for _, d := range devs {
		t := mgr.SampleTelemetry(d, now)
		fmt.Fprintf(&sb, "DCGM_FI_DEV_FB_FREE{%s} %.0f\n", dcgmLabels(mgr, d), t.MemFreeMiB)
	}

	sb.WriteString("# HELP DCGM_FI_DEV_GPU_TEMP GPU temperature (in C).\n")
	sb.WriteString("# TYPE DCGM_FI_DEV_GPU_TEMP gauge\n")
	for _, d := range devs {
		t := mgr.SampleTelemetry(d, now)
		fmt.Fprintf(&sb, "DCGM_FI_DEV_GPU_TEMP{%s} %.1f\n", dcgmLabels(mgr, d), t.TempC)
	}

	sb.WriteString("# HELP DCGM_FI_DEV_POWER_USAGE Power draw (in W).\n")
	sb.WriteString("# TYPE DCGM_FI_DEV_POWER_USAGE gauge\n")
	for _, d := range devs {
		t := mgr.SampleTelemetry(d, now)
		fmt.Fprintf(&sb, "DCGM_FI_DEV_POWER_USAGE{%s} %.1f\n", dcgmLabels(mgr, d), t.PowerWatts)
	}

	sb.WriteString("# HELP DCGM_FI_DEV_SM_CLOCK SM clock frequency (in MHz).\n")
	sb.WriteString("# TYPE DCGM_FI_DEV_SM_CLOCK gauge\n")
	for _, d := range devs {
		t := mgr.SampleTelemetry(d, now)
		fmt.Fprintf(&sb, "DCGM_FI_DEV_SM_CLOCK{%s} %.0f\n", dcgmLabels(mgr, d), t.SMClockMHz)
	}

	sb.WriteString("# HELP DCGM_FI_DEV_XID_ERRORS Value of the last XID error encountered (0 when healthy).\n")
	sb.WriteString("# TYPE DCGM_FI_DEV_XID_ERRORS gauge\n")
	for _, d := range devs {
		fmt.Fprintf(&sb, "DCGM_FI_DEV_XID_ERRORS{%s} %d\n", dcgmLabels(mgr, d), d.XIDError)
	}

	sb.WriteString("# HELP DCGM_FI_DEV_ECC_DBE_VOL_TOTAL Total double-bit volatile ECC errors.\n")
	sb.WriteString("# TYPE DCGM_FI_DEV_ECC_DBE_VOL_TOTAL counter\n")
	for _, d := range devs {
		fmt.Fprintf(&sb, "DCGM_FI_DEV_ECC_DBE_VOL_TOTAL{%s} %d\n", dcgmLabels(mgr, d), d.ECCDoubleBitErr)
	}

	sb.WriteString("# HELP mock_gpu_device_healthy Mock GPU health state (1=Healthy, 0=Unhealthy).\n")
	sb.WriteString("# TYPE mock_gpu_device_healthy gauge\n")
	for _, d := range devs {
		val := 0
		if d.Healthy {
			val = 1
		}
		fmt.Fprintf(&sb, "mock_gpu_device_healthy{%s} %d\n", dcgmLabels(mgr, d), val)
	}

	sb.WriteString("# HELP mock_gpu_device_allocated Mock GPU allocation state (1=Allocated, 0=Idle).\n")
	sb.WriteString("# TYPE mock_gpu_device_allocated gauge\n")
	for _, d := range devs {
		val := 0
		if d.Allocated {
			val = 1
		}
		fmt.Fprintf(&sb, "mock_gpu_device_allocated{%s} %d\n", dcgmLabels(mgr, d), val)
	}

	sb.WriteString("# HELP mock_gpu_plugin_allocations_total Total kubelet Allocate calls handled.\n")
	sb.WriteString("# TYPE mock_gpu_plugin_allocations_total counter\n")
	fmt.Fprintf(&sb, "mock_gpu_plugin_allocations_total{cluster=%q,Hostname=%q,edge_pool=%q} %d\n",
		mgr.cfg.ClusterName, mgr.cfg.NodeName, mgr.cfg.EdgePool, allocEvents)

	sb.WriteString("# HELP mock_gpu_plugin_faults_total Total GPU fault events recorded.\n")
	sb.WriteString("# TYPE mock_gpu_plugin_faults_total counter\n")
	fmt.Fprintf(&sb, "mock_gpu_plugin_faults_total{cluster=%q,Hostname=%q,edge_pool=%q} %d\n",
		mgr.cfg.ClusterName, mgr.cfg.NodeName, mgr.cfg.EdgePool, faultEvents)

	return sb.String()
}

func dcgmLabels(mgr *GPUManager, d MockGPU) string {
	return fmt.Sprintf(
		`gpu="%d",UUID=%q,device="nvidia%d",modelName=%q,pci_bus_id=%q,Hostname=%q,cluster=%q,edge_pool=%q`,
		d.Index, d.UUID, d.Index, d.ModelName, d.PCIAddress, mgr.cfg.NodeName, mgr.cfg.ClusterName, mgr.cfg.EdgePool,
	)
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}
