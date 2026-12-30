package main

import (
	"context"
	"encoding/json"
	"flag"
	"log"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func envOrDefault(key, fallback string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return fallback
}

func envIntOrDefault(key string, fallback int) int {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		if parsed, err := strconv.Atoi(v); err == nil {
			return parsed
		}
	}
	return fallback
}

func main() {
	mode := flag.String("mode", envOrDefault("MODE", "plugin"), "Operation mode: plugin | webhook | router")
	flag.Parse()

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	switch *mode {
	case "plugin":
		runPluginMode(ctx)
	case "webhook":
		runWebhookMode(ctx)
	case "router":
		runRouterMode(ctx)
	default:
		log.Fatalf("unsupported mode %q (expected plugin, webhook, or router)", *mode)
	}
}

func runPluginMode(ctx context.Context) {
	cfg := GPUConfig{
		ResourceName:  envOrDefault("GPU_RESOURCE_NAME", "nvidia.com/gpu"),
		ModelName:     envOrDefault("GPU_MODEL_NAME", "NVIDIA-L4-MOCK"),
		DeviceCount:   envIntOrDefault("GPU_COUNT", 2),
		MemoryMiB:     envIntOrDefault("GPU_MEMORY_MIB", 24576),
		NodeName:      envOrDefault("NODE_NAME", ""),
		ClusterName:   envOrDefault("CLUSTER_NAME", "k8s-edge-1"),
		EdgePool:      envOrDefault("EDGE_POOL", "edge-pool"),
		SocketDir:     envOrDefault("DEVICE_PLUGIN_DIR", "/var/lib/kubelet/device-plugins"),
		SocketName:    envOrDefault("DEVICE_PLUGIN_SOCKET", "mock-gpu.sock"),
		KubeletSocket: envOrDefault("KUBELET_SOCKET", "/var/lib/kubelet/device-plugins/kubelet.sock"),
	}

	mgr := NewGPUManager(cfg)

	metricsPort := envOrDefault("METRICS_PORT", "9400")
	httpSrv := &http.Server{
		Addr:              ":" + metricsPort,
		Handler:           NewPluginHTTPMux(mgr),
		ReadHeaderTimeout: 5 * time.Second,
	}

	go func() {
		log.Printf("[MOCK-GPU] DCGM metrics & fault-injection HTTP API listening on :%s", metricsPort)
		if err := httpSrv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			log.Fatalf("[MOCK-GPU] HTTP server error: %v", err)
		}
	}()

	skipKubelet := strings.EqualFold(envOrDefault("SKIP_KUBELET_REGISTER", "false"), "true")
	if !skipKubelet {
		go func() {
			if err := mgr.RunDevicePluginLoop(ctx); err != nil && ctx.Err() == nil {
				log.Printf("[MOCK-GPU] device plugin loop stopped: %v", err)
			}
		}()
	} else {
		log.Printf("[MOCK-GPU] SKIP_KUBELET_REGISTER=true; running HTTP/DCGM exporter only")
	}

	<-ctx.Done()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = httpSrv.Shutdown(shutdownCtx)
}

func runWebhookMode(ctx context.Context) {
	port := envOrDefault("PORT", "8443")
	defaultRes := envOrDefault("GPU_RESOURCE_NAME", "nvidia.com/gpu")
	certFile := envOrDefault("TLS_CERT_FILE", "/certs/tls.crt")
	keyFile := envOrDefault("TLS_KEY_FILE", "/certs/tls.key")

	srv := &http.Server{
		Addr:              ":" + port,
		Handler:           NewWebhookHTTPMux(defaultRes),
		ReadHeaderTimeout: 5 * time.Second,
	}

	go func() {
		if _, err := os.Stat(certFile); err == nil {
			log.Printf("[GPU-WEBHOOK] HTTPS MutatingAdmissionWebhook listening on :%s", port)
			if err := srv.ListenAndServeTLS(certFile, keyFile); err != nil && err != http.ErrServerClosed {
				log.Fatalf("[GPU-WEBHOOK] HTTPS server failed: %v", err)
			}
		} else {
			log.Printf("[GPU-WEBHOOK] TLS cert %s not found; falling back to HTTP on :%s", certFile, port)
			if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
				log.Fatalf("[GPU-WEBHOOK] HTTP server failed: %v", err)
			}
		}
	}()

	<-ctx.Done()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = srv.Shutdown(shutdownCtx)
}

func runRouterMode(ctx context.Context) {
	port := envOrDefault("PORT", "8095")
	ns := envOrDefault("TARGET_NAMESPACE", "default")
	svc := envOrDefault("TARGET_SERVICE", "gpu-vm-edge")
	intervalSec := envIntOrDefault("RECONCILE_INTERVAL_SECONDS", 3)

	var updater EndpointUpdater
	if u, err := NewInClusterEndpointUpdater(); err == nil {
		updater = u
		log.Printf("[VM-ROUTER] connected to in-cluster Kubernetes API for Endpoints %s/%s", ns, svc)
	} else {
		log.Printf("[VM-ROUTER] running without in-cluster Kubernetes API (%v); dry-run mode", err)
	}

	router := NewVMFailoverRouter(ns, svc, updater)

	if initialJSON := strings.TrimSpace(os.Getenv("INITIAL_TARGETS_JSON")); initialJSON != "" {
		var list []EdgeVMTarget
		if err := json.Unmarshal([]byte(initialJSON), &list); err == nil {
			for _, t := range list {
				_ = router.UpsertTarget(t)
			}
		}
	}

	srv := &http.Server{
		Addr:              ":" + port,
		Handler:           router.NewHTTPMux(),
		ReadHeaderTimeout: 5 * time.Second,
	}

	go func() {
		log.Printf("[VM-ROUTER] control-plane VM failover router API & metrics listening on :%s", port)
		if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			log.Fatalf("[VM-ROUTER] HTTP server failed: %v", err)
		}
	}()

	ticker := time.NewTicker(time.Duration(intervalSec) * time.Second)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			_ = srv.Shutdown(shutdownCtx)
			return
		case <-ticker.C:
			if err := router.ReconcileOnce(ctx); err != nil {
				log.Printf("[VM-ROUTER] reconcile warning: %v", err)
			}
		}
	}
}
