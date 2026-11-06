package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestStaticConnectivityEndpoint(t *testing.T) {
	mux := NewServerMux()
	srv := httptest.NewServer(mux)
	defer srv.Close()

	req, err := http.NewRequest(http.MethodGet, srv.URL+"/ping", nil)
	if err != nil {
		t.Fatalf("failed to create request: %v", err)
	}
	req.Header.Set("X-Requester-Hostname", "edge-node-1")

	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("request failed: %v", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected status 200, got %d", resp.StatusCode)
	}

	var body StaticResponse
	if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
		t.Fatalf("failed to decode JSON response: %v", err)
	}

	if body.Status != "ok" {
		t.Errorf("expected status 'ok', got %q", body.Status)
	}
	if body.Requester.IP == "" {
		t.Errorf("expected requester IP to be populated")
	}
	if body.Requester.Hostname != "edge-node-1" {
		t.Errorf("expected requester hostname 'edge-node-1', got %q", body.Requester.Hostname)
	}
}

func TestProxyEndpoint(t *testing.T) {
	// Target service instance
	targetSrv := httptest.NewServer(NewServerMux())
	defer targetSrv.Close()

	// Proxy caller instance
	proxySrv := httptest.NewServer(NewServerMux())
	defer proxySrv.Close()

	payload, _ := json.Marshal(ProxyRequest{
		URL:    targetSrv.URL + "/ping",
		Method: http.MethodGet,
	})

	resp, err := http.Post(proxySrv.URL+"/proxy", "application/json", bytes.NewReader(payload))
	if err != nil {
		t.Fatalf("proxy request failed: %v", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected status 200, got %d", resp.StatusCode)
	}

	var proxyResp ProxyResponse
	if err := json.NewDecoder(resp.Body).Decode(&proxyResp); err != nil {
		t.Fatalf("failed to decode proxy response: %v", err)
	}

	if !proxyResp.Success {
		t.Fatalf("expected proxy success=true, got false (error: %s)", proxyResp.Error)
	}
	if proxyResp.Response == nil {
		t.Fatalf("expected upstream response details, got nil")
	}
	if proxyResp.Response.StatusCode != http.StatusOK {
		t.Errorf("expected upstream status 200, got %d", proxyResp.Response.StatusCode)
	}
}
