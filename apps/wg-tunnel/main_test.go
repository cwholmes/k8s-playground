package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestGenerateAndDeriveKeyPair(t *testing.T) {
	priv, pub, err := GenerateKeyPair()
	if err != nil {
		t.Fatalf("GenerateKeyPair failed: %v", err)
	}
	if err := ValidatePublicKey(pub); err != nil {
		t.Fatalf("ValidatePublicKey failed: %v", err)
	}
	derived, err := DerivePublicKey(priv)
	if err != nil {
		t.Fatalf("DerivePublicKey failed: %v", err)
	}
	if derived != pub {
		t.Fatalf("expected derived public key %q to equal %q", derived, pub)
	}
}

func TestHealthAndStatusEndpoints(t *testing.T) {
	backend := NewMemoryBackend()
	mgr, err := NewTunnelManager(backend, InterfaceConfig{
		Interface:  "wg0",
		Address:    "10.100.0.1/24",
		ListenPort: 51820,
		LocalCIDRs: []string{"10.244.0.0/16", "10.96.0.0/12"},
		Masquerade: true,
	})
	if err != nil {
		t.Fatalf("NewTunnelManager failed: %v", err)
	}

	srv := httptest.NewServer(mgr.NewServerMux())
	defer srv.Close()

	resp, err := http.Get(srv.URL + "/ping")
	if err != nil {
		t.Fatalf("GET /ping failed: %v", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected status 200, got %d", resp.StatusCode)
	}

	var health HealthResponse
	if err := json.NewDecoder(resp.Body).Decode(&health); err != nil {
		t.Fatalf("failed decoding /ping response: %v", err)
	}
	if health.Status != "ok" || health.Interface != "wg0" || health.Address != "10.100.0.1/24" || health.PublicKey == "" {
		t.Fatalf("unexpected health response: %+v", health)
	}
}

func TestPeersAndRoutesLifecycle(t *testing.T) {
	backend := NewMemoryBackend()
	mgr, err := NewTunnelManager(backend, InterfaceConfig{
		Interface:  "wg0",
		Address:    "10.100.0.1/24",
		ListenPort: 51820,
		LocalCIDRs: []string{"10.244.0.0/16"},
	})
	if err != nil {
		t.Fatalf("NewTunnelManager failed: %v", err)
	}

	srv := httptest.NewServer(mgr.NewServerMux())
	defer srv.Close()

	_, peerPub, err := GenerateKeyPair()
	if err != nil {
		t.Fatalf("GenerateKeyPair failed: %v", err)
	}

	// Register a peer without specifying tunnel_ip (should auto-allocate 10.100.0.2/24)
	peerReq := PeerConfig{
		Name:       "k8s-edge-1",
		Cluster:    "k8s-edge-1",
		PublicKey:  peerPub,
		Endpoint:   "172.18.0.5:51820",
		AllowedIPs: []string{"10.245.0.0/16", "10.97.0.0/12"},
	}
	body, _ := json.Marshal(peerReq)
	resp, err := http.Post(srv.URL+"/peers", "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatalf("POST /peers failed: %v", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected status 200, got %d", resp.StatusCode)
	}

	var regResp PeerRegistrationResponse
	if err := json.NewDecoder(resp.Body).Decode(&regResp); err != nil {
		t.Fatalf("decode failed: %v", err)
	}
	if regResp.AssignedTunnelIP != "10.100.0.2/24" {
		t.Fatalf("expected assigned tunnel IP 10.100.0.2/24, got %q", regResp.AssignedTunnelIP)
	}
	if regResp.Peer.TunnelIP != "10.100.0.2" {
		t.Fatalf("expected peer tunnel IP 10.100.0.2, got %q", regResp.Peer.TunnelIP)
	}
	if regResp.Hub.PublicKey != mgr.cfg.PublicKey {
		t.Fatalf("expected hub public key %q, got %q", mgr.cfg.PublicKey, regResp.Hub.PublicKey)
	}

	// Verify routes were programmed
	statusResp, err := http.Get(srv.URL + "/status")
	if err != nil {
		t.Fatalf("GET /status failed: %v", err)
	}
	defer statusResp.Body.Close()

	var status TunnelStatusResponse
	if err := json.NewDecoder(statusResp.Body).Decode(&status); err != nil {
		t.Fatalf("decode /status failed: %v", err)
	}
	if len(status.Peers) != 1 {
		t.Fatalf("expected 1 peer, got %d", len(status.Peers))
	}
	if len(status.Routes) < 3 {
		t.Fatalf("expected at least 3 programmed L3 routes, got %v", status.Routes)
	}

	// Add an explicit static route via POST /routes
	routePayload, _ := json.Marshal(RouteRequest{CIDRs: []string{"10.250.0.0/16"}})
	routeResp, err := http.Post(srv.URL+"/routes", "application/json", bytes.NewReader(routePayload))
	if err != nil {
		t.Fatalf("POST /routes failed: %v", err)
	}
	routeResp.Body.Close()
	if routeResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 from POST /routes, got %d", routeResp.StatusCode)
	}

	// Delete the peer by name
	delReq, _ := http.NewRequest(http.MethodDelete, srv.URL+"/peers?name=k8s-edge-1", nil)
	delResp, err := http.DefaultClient.Do(delReq)
	if err != nil {
		t.Fatalf("DELETE /peers failed: %v", err)
	}
	delResp.Body.Close()
	if delResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 from DELETE /peers, got %d", delResp.StatusCode)
	}
}

func TestSpokeRegisterWithHub(t *testing.T) {
	hubBackend := NewMemoryBackend()
	hubMgr, err := NewTunnelManager(hubBackend, InterfaceConfig{
		Interface:  "wg0",
		Address:    "10.100.0.1/24",
		ListenPort: 51820,
		LocalCIDRs: []string{"10.244.0.0/16", "10.96.0.0/12"},
	})
	if err != nil {
		t.Fatalf("hub NewTunnelManager failed: %v", err)
	}
	hubMgr.clusterName = "k8s-main"
	hubMgr.role = "hub"

	hubSrv := httptest.NewServer(hubMgr.NewServerMux())
	defer hubSrv.Close()

	spokeBackend := NewMemoryBackend()
	spokeMgr, err := NewTunnelManager(spokeBackend, InterfaceConfig{
		Interface:  "wg0",
		ListenPort: 51820,
		LocalCIDRs: []string{"10.245.0.0/16", "10.97.0.0/12"},
	})
	if err != nil {
		t.Fatalf("spoke NewTunnelManager failed: %v", err)
	}
	spokeMgr.clusterName = "k8s-edge-1"
	spokeMgr.role = "spoke"

	err = spokeMgr.RegisterWithHub(context.Background(), hubSrv.URL, "172.18.0.2:51820", "172.18.0.3:51820")
	if err != nil {
		t.Fatalf("RegisterWithHub failed: %v", err)
	}

	// Verify spoke received auto-allocated tunnel IP 10.100.0.2/24 and configured hub peer
	if spokeMgr.cfg.Address != "10.100.0.2/24" {
		t.Fatalf("expected spoke address 10.100.0.2/24, got %q", spokeMgr.cfg.Address)
	}
	if len(spokeMgr.peers) != 1 {
		t.Fatalf("expected spoke to have 1 hub peer configured, got %d", len(spokeMgr.peers))
	}
	if len(hubMgr.peers) != 1 {
		t.Fatalf("expected hub to have 1 spoke peer configured, got %d", len(hubMgr.peers))
	}
}
