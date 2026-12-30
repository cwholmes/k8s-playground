package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"sort"
	"strings"
	"sync"
	"time"
)

// EdgeVMTarget represents a remote edge cluster's WireGuard L3 endpoint where a
// KubeVirt VM Service (NodePort / Pod IP) may become active.
type EdgeVMTarget struct {
	ClusterName   string `json:"cluster_name"`
	EdgePool      string `json:"edge_pool,omitempty"`
	TunnelIP      string `json:"tunnel_ip"`
	ServicePort   int    `json:"service_port"`
	HealthPath    string `json:"health_path,omitempty"`
	Priority      int    `json:"priority,omitempty"`
	Healthy       bool   `json:"healthy"`
	LastLatencyMs int64  `json:"last_latency_ms"`
	LastChecked   string `json:"last_checked,omitempty"`
	LastError     string `json:"last_error,omitempty"`
	ActiveVMHost  string `json:"active_vm_host,omitempty"`
}

// EndpointUpdater abstracts updating Kubernetes Endpoints for the control-plane VM Service.
type EndpointUpdater interface {
	SyncEndpoints(ctx context.Context, namespace, serviceName string, targets []EdgeVMTarget) error
}

// KubeAPIEndpointUpdater updates a Kubernetes Endpoints object using the in-cluster
// ServiceAccount token and CA bundle with zero external client-go dependencies.
type KubeAPIEndpointUpdater struct {
	apiServer  string
	token      string
	httpClient *http.Client
}

func NewInClusterEndpointUpdater() (*KubeAPIEndpointUpdater, error) {
	host := os.Getenv("KUBERNETES_SERVICE_HOST")
	port := os.Getenv("KUBERNETES_SERVICE_PORT")
	if host == "" || port == "" {
		return nil, fmt.Errorf("in-cluster KUBERNETES_SERVICE_HOST/PORT not set")
	}
	tokenBytes, err := os.ReadFile("/var/run/secrets/kubernetes.io/serviceaccount/token")
	if err != nil {
		return nil, fmt.Errorf("failed reading serviceaccount token: %w", err)
	}
	caBytes, err := os.ReadFile("/var/run/secrets/kubernetes.io/serviceaccount/ca.crt")
	if err != nil {
		return nil, fmt.Errorf("failed reading serviceaccount ca.crt: %w", err)
	}
	pool := x509.NewCertPool()
	pool.AppendCertsFromPEM(caBytes)

	return &KubeAPIEndpointUpdater{
		apiServer: fmt.Sprintf("https://%s:%s", host, port),
		token:     strings.TrimSpace(string(tokenBytes)),
		httpClient: &http.Client{
			Timeout: 5 * time.Second,
			Transport: &http.Transport{
				TLSClientConfig: &tls.Config{RootCAs: pool},
			},
		},
	}, nil
}

func (u *KubeAPIEndpointUpdater) SyncEndpoints(ctx context.Context, namespace, serviceName string, targets []EdgeVMTarget) error {
	subsets := make([]map[string]any, 0, len(targets))
	for _, t := range targets {
		subsets = append(subsets, map[string]any{
			"addresses": []map[string]any{{"ip": t.TunnelIP}},
			"ports": []map[string]any{
				{"name": "http", "port": t.ServicePort, "protocol": "TCP"},
			},
		})
	}

	epObj := map[string]any{
		"apiVersion": "v1",
		"kind":       "Endpoints",
		"metadata": map[string]any{
			"name":      serviceName,
			"namespace": namespace,
			"labels": map[string]string{
				"app.kubernetes.io/managed-by": "vm-failover-router",
			},
		},
		"subsets": subsets,
	}
	payload, err := json.Marshal(epObj)
	if err != nil {
		return err
	}

	putURL := fmt.Sprintf("%s/api/v1/namespaces/%s/endpoints/%s", u.apiServer, namespace, serviceName)
	req, err := http.NewRequestWithContext(ctx, http.MethodPut, putURL, bytes.NewReader(payload))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+u.token)
	req.Header.Set("Content-Type", "application/json")

	resp, err := u.httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound {
		createURL := fmt.Sprintf("%s/api/v1/namespaces/%s/endpoints", u.apiServer, namespace)
		creq, err := http.NewRequestWithContext(ctx, http.MethodPost, createURL, bytes.NewReader(payload))
		if err != nil {
			return err
		}
		creq.Header.Set("Authorization", "Bearer "+u.token)
		creq.Header.Set("Content-Type", "application/json")
		cresp, err := u.httpClient.Do(creq)
		if err != nil {
			return err
		}
		defer cresp.Body.Close()
		if cresp.StatusCode < 200 || cresp.StatusCode >= 300 {
			body, _ := io.ReadAll(io.LimitReader(cresp.Body, 4096))
			return fmt.Errorf("POST endpoints returned HTTP %d: %s", cresp.StatusCode, strings.TrimSpace(string(body)))
		}
		return nil
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return fmt.Errorf("PUT endpoints returned HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	return nil
}

// VMFailoverRouter probes registered edge clusters over the control-plane WireGuard tunnel,
// tracks which edge cluster is currently running the healthy KubeVirt VM, and reconciles
// the control-plane Kubernetes Endpoints object so Istio Gateway traffic fails over automatically.
type VMFailoverRouter struct {
	namespace      string
	serviceName    string
	probeTimeout   time.Duration
	probeClient    *http.Client
	updater        EndpointUpdater
	mu             sync.RWMutex
	targets        map[string]*EdgeVMTarget
	activeCluster  string
	failoverCount  int64
	lastFailoverAt string
}

func NewVMFailoverRouter(namespace, serviceName string, updater EndpointUpdater) *VMFailoverRouter {
	if namespace == "" {
		namespace = "default"
	}
	if serviceName == "" {
		serviceName = "gpu-vm-edge"
	}
	return &VMFailoverRouter{
		namespace:    namespace,
		serviceName:  serviceName,
		probeTimeout: 2 * time.Second,
		probeClient:  &http.Client{Timeout: 2 * time.Second},
		updater:      updater,
		targets:      make(map[string]*EdgeVMTarget),
	}
}

func (r *VMFailoverRouter) UpsertTarget(t EdgeVMTarget) error {
	t.ClusterName = strings.TrimSpace(t.ClusterName)
	t.TunnelIP = strings.TrimSpace(t.TunnelIP)
	if t.ClusterName == "" || t.TunnelIP == "" {
		return fmt.Errorf("cluster_name and tunnel_ip are required")
	}
	if t.ServicePort <= 0 {
		t.ServicePort = 30900
	}
	if t.HealthPath == "" {
		t.HealthPath = "/healthz"
	}
	if t.EdgePool == "" {
		t.EdgePool = "edge-pool"
	}

	r.mu.Lock()
	defer r.mu.Unlock()
	cp := t
	r.targets[t.ClusterName] = &cp
	log.Printf("[VM-ROUTER] registered edge target cluster=%s tunnel=%s:%d pool=%s",
		t.ClusterName, t.TunnelIP, t.ServicePort, t.EdgePool)
	return nil
}

func (r *VMFailoverRouter) RemoveTarget(clusterName string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	if _, ok := r.targets[clusterName]; !ok {
		return false
	}
	delete(r.targets, clusterName)
	log.Printf("[VM-ROUTER] removed edge target cluster=%s", clusterName)
	return true
}

func (r *VMFailoverRouter) probeTarget(ctx context.Context, t *EdgeVMTarget) (bool, int64, string, string) {
	url := fmt.Sprintf("http://%s:%d%s", t.TunnelIP, t.ServicePort, t.HealthPath)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return false, 0, "", err.Error()
	}
	start := time.Now()
	resp, err := r.probeClient.Do(req)
	latency := time.Since(start).Milliseconds()
	if err != nil {
		return false, latency, "", err.Error()
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return false, latency, "", fmt.Sprintf("HTTP %d", resp.StatusCode)
	}
	var parsed struct {
		Hostname string `json:"hostname"`
		VMName   string `json:"vm_name"`
	}
	_ = json.Unmarshal(body, &parsed)
	host := parsed.Hostname
	if host == "" {
		host = parsed.VMName
	}
	return true, latency, host, ""
}

// ReconcileOnce probes all registered edge clusters, updates active cluster failover state,
// and synchronizes the control-plane Kubernetes Endpoints resource.
func (r *VMFailoverRouter) ReconcileOnce(ctx context.Context) error {
	r.mu.RLock()
	snapshot := make([]EdgeVMTarget, 0, len(r.targets))
	for _, t := range r.targets {
		snapshot = append(snapshot, *t)
	}
	r.mu.RUnlock()

	sort.Slice(snapshot, func(i, j int) bool {
		if snapshot[i].Priority != snapshot[j].Priority {
			return snapshot[i].Priority < snapshot[j].Priority
		}
		return snapshot[i].ClusterName < snapshot[j].ClusterName
	})

	now := time.Now().UTC().Format(time.RFC3339)
	var healthyTargets []EdgeVMTarget

	for i := range snapshot {
		t := &snapshot[i]
		pctx, cancel := context.WithTimeout(ctx, r.probeTimeout)
		ok, latMs, vmHost, errStr := r.probeTarget(pctx, t)
		cancel()

		t.Healthy = ok
		t.LastLatencyMs = latMs
		t.LastChecked = now
		t.LastError = errStr
		t.ActiveVMHost = vmHost
		if ok {
			healthyTargets = append(healthyTargets, *t)
		}
	}

	r.mu.Lock()
	for i := range snapshot {
		if existing, ok := r.targets[snapshot[i].ClusterName]; ok {
			*existing = snapshot[i]
		}
	}

	nextActive := ""
	if len(healthyTargets) > 0 {
		nextActive = healthyTargets[0].ClusterName
	}
	if r.activeCluster != "" && nextActive != "" && r.activeCluster != nextActive {
		r.failoverCount++
		r.lastFailoverAt = now
		log.Printf("[VM-ROUTER] FAILOVER DETECTED: switched active VM route from %s -> %s (total_failovers=%d)",
			r.activeCluster, nextActive, r.failoverCount)
	} else if r.activeCluster != nextActive {
		log.Printf("[VM-ROUTER] active VM route changed: %q -> %q", r.activeCluster, nextActive)
	}
	r.activeCluster = nextActive
	r.mu.Unlock()

	if r.updater != nil {
		if err := r.updater.SyncEndpoints(ctx, r.namespace, r.serviceName, healthyTargets); err != nil {
			return fmt.Errorf("failed syncing Endpoints %s/%s: %w", r.namespace, r.serviceName, err)
		}
	}
	return nil
}

func (r *VMFailoverRouter) Status() map[string]any {
	r.mu.RLock()
	defer r.mu.RUnlock()

	list := make([]EdgeVMTarget, 0, len(r.targets))
	for _, t := range r.targets {
		list = append(list, *t)
	}
	sort.Slice(list, func(i, j int) bool {
		return list[i].ClusterName < list[j].ClusterName
	})

	return map[string]any{
		"status":           "ok",
		"service":          fmt.Sprintf("%s/%s", r.namespace, r.serviceName),
		"active_cluster":   r.activeCluster,
		"failover_count":   r.failoverCount,
		"last_failover_at": r.lastFailoverAt,
		"targets":          list,
		"timestamp":        time.Now().UTC().Format(time.RFC3339),
	}
}

func (r *VMFailoverRouter) RenderMetrics() string {
	r.mu.RLock()
	defer r.mu.RUnlock()

	list := make([]EdgeVMTarget, 0, len(r.targets))
	for _, t := range r.targets {
		list = append(list, *t)
	}
	sort.Slice(list, func(i, j int) bool {
		return list[i].ClusterName < list[j].ClusterName
	})

	var sb strings.Builder
	sb.WriteString("# HELP controlplane_edge_vm_target_healthy Whether the KubeVirt VM endpoint on an edge cluster is healthy over the control-plane tunnel.\n")
	sb.WriteString("# TYPE controlplane_edge_vm_target_healthy gauge\n")
	for _, t := range list {
		val := 0
		if t.Healthy {
			val = 1
		}
		fmt.Fprintf(&sb, "controlplane_edge_vm_target_healthy{cluster=%q,edge_pool=%q,tunnel_ip=%q} %d\n",
			t.ClusterName, t.EdgePool, t.TunnelIP, val)
	}

	sb.WriteString("# HELP controlplane_edge_vm_active Whether this edge cluster is the currently active control-plane route for the VM.\n")
	sb.WriteString("# TYPE controlplane_edge_vm_active gauge\n")
	for _, t := range list {
		val := 0
		if t.ClusterName == r.activeCluster {
			val = 1
		}
		fmt.Fprintf(&sb, "controlplane_edge_vm_active{cluster=%q,edge_pool=%q} %d\n",
			t.ClusterName, t.EdgePool, val)
	}

	sb.WriteString("# HELP controlplane_edge_vm_probe_latency_ms Last HTTP health probe latency to the edge VM over the control-plane tunnel.\n")
	sb.WriteString("# TYPE controlplane_edge_vm_probe_latency_ms gauge\n")
	for _, t := range list {
		fmt.Fprintf(&sb, "controlplane_edge_vm_probe_latency_ms{cluster=%q,edge_pool=%q} %d\n",
			t.ClusterName, t.EdgePool, t.LastLatencyMs)
	}

	sb.WriteString("# HELP controlplane_vm_failover_total Total number of automatic VM connection failovers between edge clusters.\n")
	sb.WriteString("# TYPE controlplane_vm_failover_total counter\n")
	fmt.Fprintf(&sb, "controlplane_vm_failover_total{service=%q} %d\n",
		fmt.Sprintf("%s/%s", r.namespace, r.serviceName), r.failoverCount)

	return sb.String()
}

func (r *VMFailoverRouter) NewHTTPMux() *http.ServeMux {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, req *http.Request) {
		writeJSON(w, http.StatusOK, map[string]string{"status": "ok", "mode": "router"})
	})
	mux.HandleFunc("/status", func(w http.ResponseWriter, req *http.Request) {
		writeJSON(w, http.StatusOK, r.Status())
	})
	mux.HandleFunc("/metrics", func(w http.ResponseWriter, req *http.Request) {
		w.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
		_, _ = io.WriteString(w, r.RenderMetrics())
	})
	mux.HandleFunc("/targets", func(w http.ResponseWriter, req *http.Request) {
		switch req.Method {
		case http.MethodGet:
			writeJSON(w, http.StatusOK, r.Status())
		case http.MethodPost, http.MethodPut:
			var t EdgeVMTarget
			if err := json.NewDecoder(io.LimitReader(req.Body, 1<<16)).Decode(&t); err != nil {
				writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
				return
			}
			if err := r.UpsertTarget(t); err != nil {
				writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
				return
			}
			_ = r.ReconcileOnce(req.Context())
			writeJSON(w, http.StatusOK, r.Status())
		case http.MethodDelete:
			name := req.URL.Query().Get("cluster")
			if name == "" {
				writeJSON(w, http.StatusBadRequest, map[string]string{"error": "query parameter 'cluster' is required"})
				return
			}
			r.RemoveTarget(name)
			_ = r.ReconcileOnce(req.Context())
			writeJSON(w, http.StatusOK, r.Status())
		default:
			writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		}
	})
	return mux
}
