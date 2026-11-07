package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

// HealthResponse is returned by GET /, GET /ping, and GET /healthz.
type HealthResponse struct {
	Status      string   `json:"status"`
	ServiceName string   `json:"service_name"`
	ClusterName string   `json:"cluster_name,omitempty"`
	NodeName    string   `json:"node_name,omitempty"`
	Role        string   `json:"role"`
	Interface   string   `json:"interface"`
	Address     string   `json:"address"`
	PublicKey   string   `json:"public_key"`
	ListenPort  int      `json:"listen_port"`
	Mode        string   `json:"mode"`
	LocalCIDRs  []string `json:"local_cidrs,omitempty"`
	PeerCount   int      `json:"peer_count"`
	Timestamp   string   `json:"timestamp"`
}

// TunnelStatusResponse is returned by GET /status.
type TunnelStatusResponse struct {
	Status      string          `json:"status"`
	ServiceName string          `json:"service_name"`
	ClusterName string          `json:"cluster_name,omitempty"`
	NodeName    string          `json:"node_name,omitempty"`
	Role        string          `json:"role"`
	Interface   InterfaceConfig `json:"interface"`
	Peers       []PeerStatus    `json:"peers"`
	Routes      []string        `json:"routes"`
	Timestamp   string          `json:"timestamp"`
}

// ConfigureRequest allows configuring the interface and an optional set of peers via POST /configure.
type ConfigureRequest struct {
	Interface  string       `json:"interface,omitempty"`
	Address    string       `json:"address,omitempty"`
	ListenPort int          `json:"listen_port,omitempty"`
	MTU        int          `json:"mtu,omitempty"`
	PrivateKey string       `json:"private_key,omitempty"`
	LocalCIDRs []string     `json:"local_cidrs,omitempty"`
	Masquerade *bool        `json:"masquerade,omitempty"`
	Peers      []PeerConfig `json:"peers,omitempty"`
	Routes     []string     `json:"routes,omitempty"`
}

// HubSummary describes the local tunnel node so a registering peer can configure its return path.
type HubSummary struct {
	ClusterName string   `json:"cluster_name,omitempty"`
	NodeName    string   `json:"node_name,omitempty"`
	PublicKey   string   `json:"public_key"`
	Address     string   `json:"address"`
	TunnelIP    string   `json:"tunnel_ip"`
	ListenPort  int      `json:"listen_port"`
	LocalCIDRs  []string `json:"local_cidrs,omitempty"`
}

// PeerRegistrationResponse is returned by POST /peers.
type PeerRegistrationResponse struct {
	Status           string     `json:"status"`
	AssignedTunnelIP string     `json:"assigned_tunnel_ip,omitempty"`
	Peer             PeerConfig `json:"peer"`
	Hub              HubSummary `json:"hub"`
	Timestamp        string     `json:"timestamp"`
}

// TunnelManager coordinates the WireGuard backend, peer state, IP allocation, and HTTP API.
type TunnelManager struct {
	mu          sync.RWMutex
	backend     Backend
	serviceName string
	clusterName string
	nodeName    string
	role        string
	cfg         InterfaceConfig
	peers       map[string]PeerConfig
}

// NewTunnelManager creates and initializes a TunnelManager with the given backend and initial config.
func NewTunnelManager(backend Backend, cfg InterfaceConfig) (*TunnelManager, error) {
	if cfg.Interface == "" {
		cfg.Interface = "wg0"
	}
	if cfg.ListenPort == 0 {
		cfg.ListenPort = 51820
	}
	if cfg.MTU == 0 {
		cfg.MTU = 1420
	}
	if cfg.PrivateKey == "" {
		priv, pub, err := GenerateKeyPair()
		if err != nil {
			return nil, err
		}
		cfg.PrivateKey = priv
		cfg.PublicKey = pub
	} else {
		pub, err := DerivePublicKey(cfg.PrivateKey)
		if err != nil {
			return nil, err
		}
		cfg.PublicKey = pub
	}

	if cfg.Address != "" {
		if _, _, err := ValidateInterfaceAddress(cfg.Address); err != nil {
			return nil, err
		}
	}

	mode, err := backend.ConfigureInterface(cfg)
	if err != nil {
		return nil, err
	}
	cfg.Mode = mode

	return &TunnelManager{
		backend:     backend,
		serviceName: envOrDefault("SERVICE_NAME", "wg-tunnel"),
		clusterName: envOrDefault("CLUSTER_NAME", "k8s-main"),
		nodeName:    os.Getenv("NODE_NAME"),
		role:        envOrDefault("WG_ROLE", "hub"),
		cfg:         cfg,
		peers:       make(map[string]PeerConfig),
	}, nil
}

// UpsertPeer validates and applies a WireGuard peer and programs its L3 routes.
func (m *TunnelManager) UpsertPeer(peer PeerConfig) (PeerConfig, string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	peer.PublicKey = strings.TrimSpace(peer.PublicKey)
	if err := ValidatePublicKey(peer.PublicKey); err != nil {
		return peer, "", err
	}

	// Preserve or allocate a TunnelIP for this peer if we have a valid interface subnet
	if existing, ok := m.peers[peer.PublicKey]; ok && peer.TunnelIP == "" {
		peer.TunnelIP = existing.TunnelIP
	}

	var assignedCIDR string
	if peer.TunnelIP == "" && m.cfg.Address != "" {
		allocatedIP, maskLen, err := m.allocateTunnelIPLocked()
		if err == nil && allocatedIP != "" {
			peer.TunnelIP = allocatedIP
			assignedCIDR = fmt.Sprintf("%s/%d", allocatedIP, maskLen)
		}
	} else if peer.TunnelIP != "" {
		if strings.Contains(peer.TunnelIP, "/") {
			ip, ipNet, err := net.ParseCIDR(peer.TunnelIP)
			if err != nil {
				return peer, "", fmt.Errorf("invalid tunnel_ip %q: %w", peer.TunnelIP, err)
			}
			ones, _ := ipNet.Mask.Size()
			peer.TunnelIP = ip.String()
			assignedCIDR = fmt.Sprintf("%s/%d", ip.String(), ones)
		} else {
			ip := net.ParseIP(peer.TunnelIP)
			if ip == nil {
				return peer, "", fmt.Errorf("invalid tunnel_ip %q", peer.TunnelIP)
			}
			peer.TunnelIP = ip.String()
			maskLen := 24
			if _, ipNet, err := net.ParseCIDR(m.cfg.Address); err == nil {
				maskLen, _ = ipNet.Mask.Size()
			}
			assignedCIDR = fmt.Sprintf("%s/%d", ip.String(), maskLen)
		}
	}

	// Normalize AllowedIPs and ensure TunnelIP/32 is included
	allowedMap := make(map[string]struct{})
	var normalizedAllowed []string
	addAllowed := func(raw string) error {
		norm, err := NormalizeCIDR(raw)
		if err != nil {
			return err
		}
		if _, exists := allowedMap[norm]; !exists {
			allowedMap[norm] = struct{}{}
			normalizedAllowed = append(normalizedAllowed, norm)
		}
		return nil
	}

	if peer.TunnelIP != "" {
		if err := addAllowed(peer.TunnelIP + "/32"); err != nil {
			return peer, "", err
		}
	}
	for _, cidr := range peer.AllowedIPs {
		if strings.TrimSpace(cidr) == "" {
			continue
		}
		if err := addAllowed(cidr); err != nil {
			return peer, "", fmt.Errorf("invalid allowed_ip %q: %w", cidr, err)
		}
	}
	for _, cidr := range peer.Routes {
		if strings.TrimSpace(cidr) == "" {
			continue
		}
		if err := addAllowed(cidr); err != nil {
			return peer, "", fmt.Errorf("invalid route %q: %w", cidr, err)
		}
	}

	if len(normalizedAllowed) == 0 {
		return peer, "", fmt.Errorf("at least one allowed_ip, route, or tunnel_ip is required")
	}

	peer.AllowedIPs = normalizedAllowed
	if peer.PersistentKeepalive <= 0 {
		peer.PersistentKeepalive = 25
	}
	peer.UpdatedAt = time.Now().UTC().Format(time.RFC3339)

	if err := m.backend.ApplyPeer(m.cfg.Interface, peer); err != nil {
		return peer, "", err
	}

	m.peers[peer.PublicKey] = peer
	log.Printf("[WG] configured peer name=%q cluster=%q pubkey=%s endpoint=%q tunnel_ip=%q allowed_ips=%v",
		peer.Name, peer.Cluster, peer.PublicKey, peer.Endpoint, peer.TunnelIP, peer.AllowedIPs)

	return peer, assignedCIDR, nil
}

// allocateTunnelIPLocked finds the next unused IPv4 host address in the local interface's subnet.
func (m *TunnelManager) allocateTunnelIPLocked() (string, int, error) {
	selfIP, ipNet, err := net.ParseCIDR(m.cfg.Address)
	if err != nil {
		return "", 0, err
	}
	ip4 := selfIP.To4()
	net4 := ipNet.IP.To4()
	if ip4 == nil || net4 == nil {
		return "", 0, fmt.Errorf("IPv4 subnet required for auto-allocation")
	}
	ones, bits := ipNet.Mask.Size()
	if bits != 32 || ones >= 31 {
		return "", 0, fmt.Errorf("subnet mask /%d too small for auto-allocation", ones)
	}

	used := map[string]bool{
		ip4.String(): true,
	}
	for _, p := range m.peers {
		if p.TunnelIP != "" {
			used[p.TunnelIP] = true
		}
		for _, a := range p.AllowedIPs {
			if strings.HasSuffix(a, "/32") {
				used[strings.TrimSuffix(a, "/32")] = true
			}
		}
	}

	base := binary.BigEndian.Uint32(net4)
	hostCount := uint32(1) << uint(32-ones)
	for offset := uint32(2); offset < hostCount-1; offset++ {
		cand := make(net.IP, 4)
		binary.BigEndian.PutUint32(cand, base+offset)
		candStr := cand.String()
		if !used[candStr] {
			return candStr, ones, nil
		}
	}
	return "", 0, fmt.Errorf("no free tunnel IPs in %s", ipNet.String())
}

// RemovePeer deletes a peer by public key or name and cleans up its kernel L3 routes.
func (m *TunnelManager) RemovePeer(publicKey string, name string) (PeerConfig, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	targetKey := strings.TrimSpace(publicKey)
	if targetKey == "" && name != "" {
		for k, p := range m.peers {
			if p.Name == name || p.Cluster == name {
				targetKey = k
				break
			}
		}
	}
	if targetKey == "" {
		return PeerConfig{}, fmt.Errorf("public_key or name is required")
	}

	peer, exists := m.peers[targetKey]
	if !exists {
		return PeerConfig{}, fmt.Errorf("peer %q not found", targetKey)
	}

	routes := append([]string{}, peer.AllowedIPs...)
	routes = append(routes, peer.Routes...)
	if err := m.backend.RemovePeer(m.cfg.Interface, targetKey, routes); err != nil {
		return peer, err
	}
	delete(m.peers, targetKey)
	log.Printf("[WG] removed peer name=%q pubkey=%s", peer.Name, targetKey)
	return peer, nil
}

// Reconfigure updates the WireGuard interface and optional peers/routes.
func (m *TunnelManager) Reconfigure(req ConfigureRequest) error {
	m.mu.Lock()
	nextCfg := m.cfg
	if req.Interface != "" {
		nextCfg.Interface = req.Interface
	}
	if req.Address != "" {
		if _, _, err := ValidateInterfaceAddress(req.Address); err != nil {
			m.mu.Unlock()
			return err
		}
		nextCfg.Address = req.Address
	}
	if req.ListenPort > 0 {
		nextCfg.ListenPort = req.ListenPort
	}
	if req.MTU > 0 {
		nextCfg.MTU = req.MTU
	}
	if req.PrivateKey != "" {
		pub, err := DerivePublicKey(req.PrivateKey)
		if err != nil {
			m.mu.Unlock()
			return err
		}
		nextCfg.PrivateKey = req.PrivateKey
		nextCfg.PublicKey = pub
	}
	if len(req.LocalCIDRs) > 0 {
		var cleanCIDRs []string
		for _, c := range req.LocalCIDRs {
			norm, err := NormalizeCIDR(c)
			if err != nil {
				m.mu.Unlock()
				return fmt.Errorf("invalid local_cidr %q: %w", c, err)
			}
			cleanCIDRs = append(cleanCIDRs, norm)
		}
		nextCfg.LocalCIDRs = cleanCIDRs
	}
	if req.Masquerade != nil {
		nextCfg.Masquerade = *req.Masquerade
	}

	mode, err := m.backend.ConfigureInterface(nextCfg)
	if err != nil {
		m.mu.Unlock()
		return err
	}
	nextCfg.Mode = mode
	m.cfg = nextCfg
	m.mu.Unlock()

	for _, r := range req.Routes {
		if err := m.backend.AddRoute(nextCfg.Interface, r, ""); err != nil {
			return err
		}
	}
	for _, p := range req.Peers {
		if _, _, err := m.UpsertPeer(p); err != nil {
			return err
		}
	}
	return nil
}

// RegisterWithHub registers this spoke node with a remote hub's HTTP API and configures the return WireGuard tunnel + L3 routes.
func (m *TunnelManager) RegisterWithHub(ctx context.Context, hubAPIURL string, hubEndpoint string, spokeEndpoint string) error {
	m.mu.RLock()
	myPubKey := m.cfg.PublicKey
	myAddr := m.cfg.Address
	myLocalCIDRs := append([]string{}, m.cfg.LocalCIDRs...)
	myCluster := m.clusterName
	myNode := m.nodeName
	m.mu.RUnlock()

	var myTunnelIP string
	if myAddr != "" {
		if ip, _, err := net.ParseCIDR(myAddr); err == nil {
			myTunnelIP = ip.String()
		}
	}

	reqBody := PeerConfig{
		Name:       myCluster,
		Cluster:    myCluster,
		PublicKey:  myPubKey,
		Endpoint:   spokeEndpoint,
		TunnelIP:   myTunnelIP,
		AllowedIPs: myLocalCIDRs,
	}
	payload, err := json.Marshal(reqBody)
	if err != nil {
		return err
	}

	targetURL := strings.TrimRight(strings.TrimSpace(hubAPIURL), "/") + "/peers"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, targetURL, bytes.NewReader(payload))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	if myNode != "" {
		req.Header.Set("X-Requester-Node", myNode)
	}

	client := &http.Client{Timeout: 10 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return fmt.Errorf("POST %s failed: %w", targetURL, err)
	}
	defer resp.Body.Close()

	bodyBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("hub %s returned HTTP %d: %s", targetURL, resp.StatusCode, strings.TrimSpace(string(bodyBytes)))
	}

	var regResp PeerRegistrationResponse
	if err := json.Unmarshal(bodyBytes, &regResp); err != nil {
		return fmt.Errorf("failed decoding hub response: %w", err)
	}

	// If this spoke did not have an interface address yet, configure the hub-assigned tunnel IP
	if myAddr == "" && regResp.AssignedTunnelIP != "" {
		if err := m.Reconfigure(ConfigureRequest{Address: regResp.AssignedTunnelIP}); err != nil {
			return fmt.Errorf("failed applying assigned tunnel IP %s: %w", regResp.AssignedTunnelIP, err)
		}
	}

	// Build AllowedIPs for the hub peer (hub tunnel IP + hub tunnel subnet + hub local CIDRs)
	var hubAllowed []string
	if regResp.Hub.TunnelIP != "" {
		hubAllowed = append(hubAllowed, regResp.Hub.TunnelIP+"/32")
	}
	if regResp.Hub.Address != "" {
		if _, ipNet, err := net.ParseCIDR(regResp.Hub.Address); err == nil {
			hubAllowed = append(hubAllowed, ipNet.String())
		}
	}
	hubAllowed = append(hubAllowed, regResp.Hub.LocalCIDRs...)

	hubPeer := PeerConfig{
		Name:                regResp.Hub.ClusterName,
		Cluster:             regResp.Hub.ClusterName,
		PublicKey:           regResp.Hub.PublicKey,
		Endpoint:            hubEndpoint,
		TunnelIP:            regResp.Hub.TunnelIP,
		AllowedIPs:          hubAllowed,
		PersistentKeepalive: 25,
	}
	if _, _, err := m.UpsertPeer(hubPeer); err != nil {
		return fmt.Errorf("failed configuring hub peer on spoke: %w", err)
	}

	log.Printf("[WG] registered spoke %q with hub %q (assigned_ip=%s, hub_pubkey=%s, hub_endpoint=%s, hub_cidrs=%v)",
		myCluster, regResp.Hub.ClusterName, regResp.AssignedTunnelIP, regResp.Hub.PublicKey, hubEndpoint, hubAllowed)
	return nil
}

// NewServerMux constructs the HTTP router for the WireGuard L3 tunnel service.
func (m *TunnelManager) NewServerMux() *http.ServeMux {
	mux := http.NewServeMux()
	mux.HandleFunc("/", m.handleHealth)
	mux.HandleFunc("/ping", m.handleHealth)
	mux.HandleFunc("/healthz", m.handleHealth)
	mux.HandleFunc("/status", m.handleStatus)
	mux.HandleFunc("/configure", m.handleConfigure)
	mux.HandleFunc("/peers", m.handlePeers)
	mux.HandleFunc("/routes", m.handleRoutes)
	return mux
}

func (m *TunnelManager) handleHealth(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" && r.URL.Path != "/ping" && r.URL.Path != "/healthz" {
		http.NotFound(w, r)
		return
	}

	m.mu.RLock()
	resp := HealthResponse{
		Status:      "ok",
		ServiceName: m.serviceName,
		ClusterName: m.clusterName,
		NodeName:    m.nodeName,
		Role:        m.role,
		Interface:   m.cfg.Interface,
		Address:     m.cfg.Address,
		PublicKey:   m.cfg.PublicKey,
		ListenPort:  m.cfg.ListenPort,
		Mode:        m.cfg.Mode,
		LocalCIDRs:  m.cfg.LocalCIDRs,
		PeerCount:   len(m.peers),
		Timestamp:   time.Now().UTC().Format(time.RFC3339),
	}
	m.mu.RUnlock()

	writeJSON(w, http.StatusOK, resp)
}

func (m *TunnelManager) handleStatus(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}

	m.mu.RLock()
	redactedCfg := m.cfg
	redactedCfg.PrivateKey = ""
	peersCopy := make([]PeerConfig, 0, len(m.peers))
	for _, p := range m.peers {
		pCopy := p
		pCopy.PresharedKey = ""
		peersCopy = append(peersCopy, pCopy)
	}
	iface := m.cfg.Interface
	m.mu.RUnlock()

	liveStats, _ := m.backend.PeerStats(iface)
	routes, _ := m.backend.ListRoutes(iface)

	peerStatuses := make([]PeerStatus, 0, len(peersCopy))
	for _, p := range peersCopy {
		ps := PeerStatus{PeerConfig: p}
		if st, ok := liveStats[p.PublicKey]; ok {
			stCopy := st
			ps.Stats = &stCopy
		}
		peerStatuses = append(peerStatuses, ps)
	}

	resp := TunnelStatusResponse{
		Status:      "ok",
		ServiceName: m.serviceName,
		ClusterName: m.clusterName,
		NodeName:    m.nodeName,
		Role:        m.role,
		Interface:   redactedCfg,
		Peers:       peerStatuses,
		Routes:      routes,
		Timestamp:   time.Now().UTC().Format(time.RFC3339),
	}
	writeJSON(w, http.StatusOK, resp)
}

func (m *TunnelManager) handleConfigure(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost && r.Method != http.MethodPut {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}

	var req ConfigureRequest
	if err := decodeJSONBody(r, &req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}

	if err := m.Reconfigure(req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}

	m.handleStatus(w, &http.Request{Method: http.MethodGet, URL: r.URL})
}

func (m *TunnelManager) handlePeers(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		m.mu.RLock()
		iface := m.cfg.Interface
		peersCopy := make([]PeerConfig, 0, len(m.peers))
		for _, p := range m.peers {
			pCopy := p
			pCopy.PresharedKey = ""
			peersCopy = append(peersCopy, pCopy)
		}
		m.mu.RUnlock()

		liveStats, _ := m.backend.PeerStats(iface)
		peerStatuses := make([]PeerStatus, 0, len(peersCopy))
		for _, p := range peersCopy {
			ps := PeerStatus{PeerConfig: p}
			if st, ok := liveStats[p.PublicKey]; ok {
				stCopy := st
				ps.Stats = &stCopy
			}
			peerStatuses = append(peerStatuses, ps)
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"peers":     peerStatuses,
			"count":     len(peerStatuses),
			"timestamp": time.Now().UTC().Format(time.RFC3339),
		})

	case http.MethodPost, http.MethodPut:
		var peer PeerConfig
		if err := decodeJSONBody(r, &peer); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		applied, assignedCIDR, err := m.UpsertPeer(peer)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		applied.PresharedKey = ""

		m.mu.RLock()
		var hubTunnelIP string
		if m.cfg.Address != "" {
			if ip, _, err := net.ParseCIDR(m.cfg.Address); err == nil {
				hubTunnelIP = ip.String()
			}
		}
		hubSummary := HubSummary{
			ClusterName: m.clusterName,
			NodeName:    m.nodeName,
			PublicKey:   m.cfg.PublicKey,
			Address:     m.cfg.Address,
			TunnelIP:    hubTunnelIP,
			ListenPort:  m.cfg.ListenPort,
			LocalCIDRs:  append([]string{}, m.cfg.LocalCIDRs...),
		}
		m.mu.RUnlock()

		writeJSON(w, http.StatusOK, PeerRegistrationResponse{
			Status:           "ok",
			AssignedTunnelIP: assignedCIDR,
			Peer:             applied,
			Hub:              hubSummary,
			Timestamp:        time.Now().UTC().Format(time.RFC3339),
		})

	case http.MethodDelete:
		pubKey := r.URL.Query().Get("public_key")
		name := r.URL.Query().Get("name")
		if pubKey == "" && name == "" && r.Body != nil && r.ContentLength != 0 {
			var body struct {
				PublicKey string `json:"public_key"`
				Name      string `json:"name"`
			}
			if err := decodeJSONBody(r, &body); err == nil {
				pubKey = body.PublicKey
				name = body.Name
			}
		}
		removed, err := m.RemovePeer(pubKey, name)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"status":       "deleted",
			"removed_peer": removed,
			"timestamp":    time.Now().UTC().Format(time.RFC3339),
		})

	default:
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
	}
}

func (m *TunnelManager) handleRoutes(w http.ResponseWriter, r *http.Request) {
	m.mu.RLock()
	iface := m.cfg.Interface
	m.mu.RUnlock()

	switch r.Method {
	case http.MethodGet:
		routes, err := m.backend.ListRoutes(iface)
		if err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"interface": iface,
			"routes":    routes,
			"timestamp": time.Now().UTC().Format(time.RFC3339),
		})

	case http.MethodPost, http.MethodPut:
		var req RouteRequest
		if err := decodeJSONBody(r, &req); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		if len(req.CIDRs) == 0 {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "at least one CIDR in 'cidrs' is required"})
			return
		}
		for _, c := range req.CIDRs {
			if err := m.backend.AddRoute(iface, c, req.Gateway); err != nil {
				writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
				return
			}
		}
		routes, _ := m.backend.ListRoutes(iface)
		writeJSON(w, http.StatusOK, map[string]any{
			"status":    "ok",
			"interface": iface,
			"routes":    routes,
			"timestamp": time.Now().UTC().Format(time.RFC3339),
		})

	case http.MethodDelete:
		var req RouteRequest
		if cidr := r.URL.Query().Get("cidr"); cidr != "" {
			req.CIDRs = []string{cidr}
		} else if err := decodeJSONBody(r, &req); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		for _, c := range req.CIDRs {
			if err := m.backend.RemoveRoute(iface, c); err != nil {
				writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
				return
			}
		}
		routes, _ := m.backend.ListRoutes(iface)
		writeJSON(w, http.StatusOK, map[string]any{
			"status":    "deleted",
			"interface": iface,
			"routes":    routes,
			"timestamp": time.Now().UTC().Format(time.RFC3339),
		})

	default:
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
	}
}

func main() {
	httpPort := envOrDefault("PORT", "8090")
	listenPort, _ := strconv.Atoi(envOrDefault("WG_LISTEN_PORT", "51820"))
	mtu, _ := strconv.Atoi(envOrDefault("WG_MTU", "1420"))
	masquerade := strings.EqualFold(envOrDefault("WG_MASQUERADE", "true"), "true")

	var localCIDRs []string
	for _, part := range strings.Split(os.Getenv("WG_LOCAL_CIDRS"), ",") {
		if norm, err := NormalizeCIDR(part); err == nil {
			localCIDRs = append(localCIDRs, norm)
		}
	}

	var backend Backend
	if strings.EqualFold(os.Getenv("WG_MOCK"), "true") {
		backend = NewMemoryBackend()
	} else {
		backend = NewSystemBackend()
	}

	initialCfg := InterfaceConfig{
		Interface:  envOrDefault("WG_INTERFACE", "wg0"),
		Address:    os.Getenv("WG_ADDRESS"),
		ListenPort: listenPort,
		MTU:        mtu,
		PrivateKey: os.Getenv("WG_PRIVATE_KEY"),
		LocalCIDRs: localCIDRs,
		Masquerade: masquerade,
	}

	mgr, err := NewTunnelManager(backend, initialCfg)
	if err != nil {
		log.Fatalf("Failed initializing WireGuard tunnel manager: %v", err)
	}

	// Optional config file bootstrap
	if cfgFile := os.Getenv("WG_CONFIG_FILE"); cfgFile != "" {
		if data, err := os.ReadFile(cfgFile); err == nil {
			var req ConfigureRequest
			if err := json.Unmarshal(data, &req); err != nil {
				log.Fatalf("Invalid WG_CONFIG_FILE %s: %v", cfgFile, err)
			}
			if err := mgr.Reconfigure(req); err != nil {
				log.Fatalf("Failed applying WG_CONFIG_FILE %s: %v", cfgFile, err)
			}
		}
	}

	// Optional static peers JSON bootstrap
	if peersJSON := os.Getenv("WG_PEERS_JSON"); peersJSON != "" {
		var peers []PeerConfig
		if err := json.Unmarshal([]byte(peersJSON), &peers); err != nil {
			log.Fatalf("Invalid WG_PEERS_JSON: %v", err)
		}
		for _, p := range peers {
			if _, _, err := mgr.UpsertPeer(p); err != nil {
				log.Fatalf("Failed configuring static peer %s: %v", p.PublicKey, err)
			}
		}
	}

	// Automatic Hub registration for spoke clusters
	hubAPIURL := strings.TrimSpace(os.Getenv("HUB_API_URL"))
	hubEndpoint := strings.TrimSpace(os.Getenv("HUB_ENDPOINT"))
	spokeEndpoint := strings.TrimSpace(os.Getenv("SPOKE_ENDPOINT"))
	if hubAPIURL != "" && hubEndpoint != "" {
		go func() {
			for {
				ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
				err := mgr.RegisterWithHub(ctx, hubAPIURL, hubEndpoint, spokeEndpoint)
				cancel()
				if err != nil {
					log.Printf("[WG] hub registration attempt with %s failed (will retry): %v", hubAPIURL, err)
					time.Sleep(5 * time.Second)
					continue
				}
				// Re-sync periodically to ensure routes & peer state remain active if hub restarts
				time.Sleep(30 * time.Second)
			}
		}()
	}

	addr := ":" + httpPort
	log.Printf("Starting wg-tunnel API on %s (interface=%s, address=%s, pubkey=%s, listen_port=%d, role=%s, mode=%s)",
		addr, mgr.cfg.Interface, mgr.cfg.Address, mgr.cfg.PublicKey, mgr.cfg.ListenPort, mgr.role, mgr.cfg.Mode)

	server := &http.Server{
		Addr:              addr,
		Handler:           mgr.NewServerMux(),
		ReadHeaderTimeout: 10 * time.Second,
	}

	if err := server.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		log.Fatalf("wg-tunnel server failed: %v", err)
	}
}

func decodeJSONBody(r *http.Request, dst any) error {
	if r.Body == nil {
		return fmt.Errorf("request body is empty")
	}
	data, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
	if err != nil {
		return fmt.Errorf("failed reading request body: %w", err)
	}
	if len(bytes.TrimSpace(data)) == 0 {
		return fmt.Errorf("request body is empty")
	}
	if err := json.Unmarshal(data, dst); err != nil {
		return fmt.Errorf("invalid JSON payload: %w", err)
	}
	return nil
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	_ = enc.Encode(payload)
}

func envOrDefault(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}
