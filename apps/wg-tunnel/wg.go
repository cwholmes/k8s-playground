package main

import (
	"bytes"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"fmt"
	"log"
	"net"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"time"
)

// InterfaceConfig represents the local WireGuard interface configuration.
type InterfaceConfig struct {
	Interface  string   `json:"interface"`
	Address    string   `json:"address"`
	ListenPort int      `json:"listen_port"`
	MTU        int      `json:"mtu,omitempty"`
	PrivateKey string   `json:"private_key,omitempty"`
	PublicKey  string   `json:"public_key"`
	LocalCIDRs []string `json:"local_cidrs,omitempty"`
	Masquerade bool     `json:"masquerade"`
	Mode       string   `json:"mode,omitempty"` // "kernel", "userspace", or "mock"
}

// PeerConfig represents a remote WireGuard peer (another Kubernetes cluster) and its L3 routes.
type PeerConfig struct {
	Name                string   `json:"name,omitempty"`
	Cluster             string   `json:"cluster,omitempty"`
	PublicKey           string   `json:"public_key"`
	PresharedKey        string   `json:"preshared_key,omitempty"`
	Endpoint            string   `json:"endpoint,omitempty"`
	TunnelIP            string   `json:"tunnel_ip,omitempty"`
	AllowedIPs          []string `json:"allowed_ips"`
	Routes              []string `json:"routes,omitempty"`
	PersistentKeepalive int      `json:"persistent_keepalive,omitempty"`
	UpdatedAt           string   `json:"updated_at,omitempty"`
}

// PeerRuntimeStats holds live WireGuard statistics for a peer.
type PeerRuntimeStats struct {
	PublicKey           string `json:"public_key"`
	Endpoint            string `json:"endpoint,omitempty"`
	AllowedIPs          string `json:"allowed_ips,omitempty"`
	LatestHandshakeUnix int64  `json:"latest_handshake_unix,omitempty"`
	LatestHandshakeAgo  string `json:"latest_handshake_ago,omitempty"`
	ReceiveBytes        int64  `json:"receive_bytes"`
	TransmitBytes       int64  `json:"transmit_bytes"`
	PersistentKeepalive int    `json:"persistent_keepalive,omitempty"`
}

//PeerStatus combines configured peer metadata with live WireGuard runtime stats.
type PeerStatus struct {
	PeerConfig
	Stats *PeerRuntimeStats `json:"stats,omitempty"`
}

// RouteRequest defines a request to add or delete L3 routes over the WireGuard interface.
type RouteRequest struct {
	CIDRs   []string `json:"cidrs"`
	Gateway string   `json:"gateway,omitempty"`
}

// Backend abstracts the underlying WireGuard and Linux networking operations.
type Backend interface {
	ConfigureInterface(cfg InterfaceConfig) (string, error)
	ApplyPeer(iface string, peer PeerConfig) error
	RemovePeer(iface string, publicKey string, routes []string) error
	AddRoute(iface string, cidr string, gateway string) error
	RemoveRoute(iface string, cidr string) error
	ListRoutes(iface string) ([]string, error)
	PeerStats(iface string) (map[string]PeerRuntimeStats, error)
}

// GenerateKeyPair generates a WireGuard X25519 private and public key pair encoded in base64.
func GenerateKeyPair() (privateKey string, publicKey string, err error) {
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", "", fmt.Errorf("failed reading random bytes: %w", err)
	}
	// Standard Curve25519 clamping used by WireGuard
	raw[0] &= 248
	raw[31] = (raw[31] & 127) | 64

	curve := ecdh.X25519()
	priv, err := curve.NewPrivateKey(raw[:])
	if err != nil {
		return "", "", fmt.Errorf("failed creating X25519 private key: %w", err)
	}
	pub := priv.PublicKey()

	return base64.StdEncoding.EncodeToString(priv.Bytes()),
		base64.StdEncoding.EncodeToString(pub.Bytes()),
		nil
}

// DerivePublicKey computes the base64 WireGuard public key for a base64 private key.
func DerivePublicKey(privateKeyB64 string) (string, error) {
	raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(privateKeyB64))
	if err != nil {
		return "", fmt.Errorf("invalid base64 private key: %w", err)
	}
	if len(raw) != 32 {
		return "", fmt.Errorf("invalid WireGuard private key length: got %d bytes, want 32", len(raw))
	}
	priv, err := ecdh.X25519().NewPrivateKey(raw)
	if err != nil {
		return "", fmt.Errorf("failed deriving X25519 public key: %w", err)
	}
	return base64.StdEncoding.EncodeToString(priv.PublicKey().Bytes()), nil
}

// ValidatePublicKey verifies that a string is a valid 32-byte base64 WireGuard key.
func ValidatePublicKey(publicKeyB64 string) error {
	raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(publicKeyB64))
	if err != nil {
		return fmt.Errorf("invalid base64 public key: %w", err)
	}
	if len(raw) != 32 {
		return fmt.Errorf("invalid WireGuard key length: got %d bytes, want 32", len(raw))
	}
	return nil
}

// NormalizeCIDR ensures an IP or CIDR string is in valid CIDR notation (appending /32 or /128 if needed).
func NormalizeCIDR(input string) (string, error) {
	s := strings.TrimSpace(input)
	if s == "" {
		return "", fmt.Errorf("empty CIDR or IP")
	}
	if !strings.Contains(s, "/") {
		ip := net.ParseIP(s)
		if ip == nil {
			return "", fmt.Errorf("invalid IP address %q", s)
		}
		if ip.To4() != nil {
			return ip.String() + "/32", nil
		}
		return ip.String() + "/128", nil
	}
	ip, ipNet, err := net.ParseCIDR(s)
	if err != nil {
		return "", fmt.Errorf("invalid CIDR %q: %w", s, err)
	}
	// If this is a host address on an interface (like 10.100.0.1/24), preserve ipNet mask;
	// for routing/allowed_ips we canonicalize to network address unless /32.
	_ = ip
	return ipNet.String(), nil
}

// ValidateInterfaceAddress verifies an interface address in CIDR form (e.g. "10.100.0.1/24").
func ValidateInterfaceAddress(addr string) (net.IP, *net.IPNet, error) {
	ip, ipNet, err := net.ParseCIDR(strings.TrimSpace(addr))
	if err != nil {
		return nil, nil, fmt.Errorf("invalid interface address %q (expected CIDR like 10.100.0.1/24): %w", addr, err)
	}
	return ip, ipNet, nil
}

// SystemBackend implements Backend using Linux iproute2, wireguard-tools (wg), iptables, and wireguard-go fallback.
type SystemBackend struct {
	mu   sync.Mutex
	mode string
}

func NewSystemBackend() *SystemBackend {
	return &SystemBackend{}
}

func (b *SystemBackend) ConfigureInterface(cfg InterfaceConfig) (string, error) {
	b.mu.Lock()
	defer b.mu.Unlock()

	iface := cfg.Interface
	if iface == "" {
		iface = "wg0"
	}

	// Enable IPv4 forwarding so the node/pod can forward L3 packets between cluster network and wg0
	_ = os.WriteFile("/proc/sys/net/ipv4/ip_forward", []byte("1\n"), 0644)
	_ = os.WriteFile("/proc/sys/net/ipv4/conf/all/src_valid_mark", []byte("1\n"), 0644)

	mode := b.mode
	if _, err := runCmd("ip", "link", "show", "dev", iface); err != nil {
		// Interface does not exist yet; try kernel WireGuard first, then fallback to wireguard-go userspace
		if _, kErr := runCmd("ip", "link", "add", "dev", iface, "type", "wireguard"); kErr == nil {
			mode = "kernel"
			log.Printf("[WG] created kernel WireGuard interface %s", iface)
		} else {
			log.Printf("[WG] kernel wireguard unavailable (%v); falling back to wireguard-go userspace device for %s", kErr, iface)
			if uErr := startUserspaceWireGuard(iface); uErr != nil {
				return "", fmt.Errorf("failed creating WireGuard interface %s (kernel err: %v, userspace err: %v)", iface, kErr, uErr)
			}
			mode = "userspace"
		}
		b.mode = mode
	} else if mode == "" {
		mode = "kernel"
		b.mode = mode
	}

	// Configure private key and listen port via `wg set`
	keyFile, err := os.CreateTemp("", "wg-key-*")
	if err != nil {
		return mode, fmt.Errorf("failed creating temp key file: %w", err)
	}
	defer os.Remove(keyFile.Name())

	if _, err := keyFile.WriteString(cfg.PrivateKey + "\n"); err != nil {
		keyFile.Close()
		return mode, fmt.Errorf("failed writing private key: %w", err)
	}
	keyFile.Close()

	wgArgs := []string{"set", iface, "private-key", keyFile.Name()}
	if cfg.ListenPort > 0 {
		wgArgs = append(wgArgs, "listen-port", strconv.Itoa(cfg.ListenPort))
	}
	if _, err := runCmd("wg", wgArgs...); err != nil {
		return mode, fmt.Errorf("wg set failed on %s: %w", iface, err)
	}

	// Flush and assign interface IP address
	if cfg.Address != "" {
		_, _ = runCmd("ip", "-4", "addr", "flush", "dev", iface)
		if _, err := runCmd("ip", "addr", "add", cfg.Address, "dev", iface); err != nil {
			return mode, fmt.Errorf("ip addr add %s dev %s failed: %w", cfg.Address, iface, err)
		}
	}

	if cfg.MTU > 0 {
		_, _ = runCmd("ip", "link", "set", "mtu", strconv.Itoa(cfg.MTU), "up", "dev", iface)
	} else {
		_, _ = runCmd("ip", "link", "set", "up", "dev", iface)
	}

	// Ensure iptables FORWARD rules allow traffic across the WireGuard tunnel interface
	ensureIptablesRule("filter", "FORWARD", "-i", iface, "-j", "ACCEPT")
	ensureIptablesRule("filter", "FORWARD", "-o", iface, "-j", "ACCEPT")
	if cfg.Masquerade {
		ensureIptablesRule("nat", "POSTROUTING", "-o", iface, "-j", "MASQUERADE")
		// Also masquerade traffic coming from wg0 going out to cluster pod/service interfaces if needed
		ensureIptablesRule("nat", "POSTROUTING", "-i", iface, "!", "-o", iface, "-j", "MASQUERADE")
	}

	return mode, nil
}

func startUserspaceWireGuard(iface string) error {
	_ = os.MkdirAll("/var/run/wireguard", 0755)
	cmd := exec.Command("wireguard-go", iface)
	cmd.Env = append(os.Environ(), "WG_I_PREFER_BUGGY_USERSPACE_TO_POLISHED_KERNEL_IMPLEMENTATION=1")
	out, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("wireguard-go %s failed: %w (%s)", iface, err, strings.TrimSpace(string(out)))
	}
	// Wait briefly for the tun interface to appear
	for i := 0; i < 20; i++ {
		if _, err := runCmd("ip", "link", "show", "dev", iface); err == nil {
			return nil
		}
		time.Sleep(100 * time.Millisecond)
	}
	return fmt.Errorf("timed out waiting for userspace interface %s", iface)
}

func ensureIptablesRule(table string, chain string, ruleArgs ...string) {
	checkArgs := append([]string{"-t", table, "-C", chain}, ruleArgs...)
	if _, err := runCmd("iptables", checkArgs...); err == nil {
		return
	}
	insertArgs := append([]string{"-t", table, "-I", chain, "1"}, ruleArgs...)
	if _, err := runCmd("iptables", insertArgs...); err != nil {
		log.Printf("[WG] warning: iptables %v: %v", insertArgs, err)
	}
}

func (b *SystemBackend) ApplyPeer(iface string, peer PeerConfig) error {
	b.mu.Lock()
	defer b.mu.Unlock()

	args := []string{"set", iface, "peer", peer.PublicKey}
	if peer.Endpoint != "" {
		args = append(args, "endpoint", peer.Endpoint)
	}
	keepalive := peer.PersistentKeepalive
	if keepalive <= 0 {
		keepalive = 25
	}
	args = append(args, "persistent-keepalive", strconv.Itoa(keepalive))

	if len(peer.AllowedIPs) > 0 {
		args = append(args, "allowed-ips", strings.Join(peer.AllowedIPs, ","))
	}

	if peer.PresharedKey != "" {
		pskFile, err := os.CreateTemp("", "wg-psk-*")
		if err != nil {
			return fmt.Errorf("failed creating temp psk file: %w", err)
		}
		defer os.Remove(pskFile.Name())
		_, _ = pskFile.WriteString(peer.PresharedKey + "\n")
		pskFile.Close()
		args = append(args, "preshared-key", pskFile.Name())
	}

	if _, err := runCmd("wg", args...); err != nil {
		return fmt.Errorf("wg set peer %s failed: %w", peer.PublicKey, err)
	}

	// Program kernel L3 routes for all CIDRs in Routes (or AllowedIPs)
	routeSet := make(map[string]struct{})
	for _, cidr := range peer.AllowedIPs {
		if norm, err := NormalizeCIDR(cidr); err == nil {
			routeSet[norm] = struct{}{}
		}
	}
	for _, cidr := range peer.Routes {
		if norm, err := NormalizeCIDR(cidr); err == nil {
			routeSet[norm] = struct{}{}
		}
	}

	for cidr := range routeSet {
		if _, err := runCmd("ip", "route", "replace", cidr, "dev", iface); err != nil {
			log.Printf("[WG] notice: ip route replace %s dev %s: %v", cidr, iface, err)
		}
	}

	return nil
}

func (b *SystemBackend) RemovePeer(iface string, publicKey string, routes []string) error {
	b.mu.Lock()
	defer b.mu.Unlock()

	if _, err := runCmd("wg", "set", iface, "peer", publicKey, "remove"); err != nil {
		return fmt.Errorf("wg remove peer %s failed: %w", publicKey, err)
	}

	for _, cidr := range routes {
		if norm, err := NormalizeCIDR(cidr); err == nil {
			_, _ = runCmd("ip", "route", "del", norm, "dev", iface)
		}
	}
	return nil
}

func (b *SystemBackend) AddRoute(iface string, cidr string, gateway string) error {
	b.mu.Lock()
	defer b.mu.Unlock()

	norm, err := NormalizeCIDR(cidr)
	if err != nil {
		return err
	}
	args := []string{"route", "replace", norm}
	if gateway != "" {
		args = append(args, "via", gateway)
	}
	args = append(args, "dev", iface)
	if _, err := runCmd("ip", args...); err != nil {
		return fmt.Errorf("ip %s failed: %w", strings.Join(args, " "), err)
	}
	return nil
}

func (b *SystemBackend) RemoveRoute(iface string, cidr string) error {
	b.mu.Lock()
	defer b.mu.Unlock()

	norm, err := NormalizeCIDR(cidr)
	if err != nil {
		return err
	}
	if _, err := runCmd("ip", "route", "del", norm, "dev", iface); err != nil {
		return fmt.Errorf("ip route del %s dev %s failed: %w", norm, iface, err)
	}
	return nil
}

func (b *SystemBackend) ListRoutes(iface string) ([]string, error) {
	out, err := runCmd("ip", "route", "show", "dev", iface)
	if err != nil {
		return nil, err
	}
	var routes []string
	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		line = strings.TrimSpace(line)
		if line != "" {
			routes = append(routes, line)
		}
	}
	return routes, nil
}

func (b *SystemBackend) PeerStats(iface string) (map[string]PeerRuntimeStats, error) {
	out, err := runCmd("wg", "show", iface, "dump")
	if err != nil {
		return nil, err
	}
	stats := make(map[string]PeerRuntimeStats)
	lines := strings.Split(strings.TrimSpace(out), "\n")
	// First line is interface; subsequent lines are peers:
	// public-key \t preshared-key \t endpoint \t allowed-ips \t latest-handshake \t transfer-rx \t transfer-tx \t persistent-keepalive
	for i := 1; i < len(lines); i++ {
		fields := strings.Split(lines[i], "\t")
		if len(fields) < 8 {
			continue
		}
		pubKey := fields[0]
		endpoint := fields[2]
		if endpoint == "(none)" {
			endpoint = ""
		}
		allowedIPs := fields[3]
		handshakeUnix, _ := strconv.ParseInt(fields[4], 10, 64)
		rxBytes, _ := strconv.ParseInt(fields[5], 10, 64)
		txBytes, _ := strconv.ParseInt(fields[6], 10, 64)
		keepalive, _ := strconv.Atoi(fields[7])

		var handshakeAgo string
		if handshakeUnix > 0 {
			handshakeAgo = time.Since(time.Unix(handshakeUnix, 0)).Round(time.Second).String()
		}

		stats[pubKey] = PeerRuntimeStats{
			PublicKey:           pubKey,
			Endpoint:            endpoint,
			AllowedIPs:          allowedIPs,
			LatestHandshakeUnix: handshakeUnix,
			LatestHandshakeAgo:  handshakeAgo,
			ReceiveBytes:        rxBytes,
			TransmitBytes:       txBytes,
			PersistentKeepalive: keepalive,
		}
	}
	return stats, nil
}

func runCmd(name string, args ...string) (string, error) {
	cmd := exec.Command(name, args...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(stderr.String())
		if msg == "" {
			msg = strings.TrimSpace(stdout.String())
		}
		return "", fmt.Errorf("%s %s: %w (%s)", name, strings.Join(args, " "), err, msg)
	}
	return stdout.String(), nil
}

// MemoryBackend implements Backend in-memory for unit tests and dry-run/mock environments.
type MemoryBackend struct {
	mu     sync.Mutex
	iface  InterfaceConfig
	peers  map[string]PeerConfig
	routes map[string]string
}

func NewMemoryBackend() *MemoryBackend {
	return &MemoryBackend{
		peers:  make(map[string]PeerConfig),
		routes: make(map[string]string),
	}
}

func (m *MemoryBackend) ConfigureInterface(cfg InterfaceConfig) (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.iface = cfg
	return "mock", nil
}

func (m *MemoryBackend) ApplyPeer(iface string, peer PeerConfig) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.peers[peer.PublicKey] = peer
	for _, cidr := range peer.AllowedIPs {
		if norm, err := NormalizeCIDR(cidr); err == nil {
			m.routes[norm] = fmt.Sprintf("%s dev %s", norm, iface)
		}
	}
	for _, cidr := range peer.Routes {
		if norm, err := NormalizeCIDR(cidr); err == nil {
			m.routes[norm] = fmt.Sprintf("%s dev %s", norm, iface)
		}
	}
	return nil
}

func (m *MemoryBackend) RemovePeer(iface string, publicKey string, routes []string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	delete(m.peers, publicKey)
	for _, cidr := range routes {
		if norm, err := NormalizeCIDR(cidr); err == nil {
			delete(m.routes, norm)
		}
	}
	return nil
}

func (m *MemoryBackend) AddRoute(iface string, cidr string, gateway string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	norm, err := NormalizeCIDR(cidr)
	if err != nil {
		return err
	}
	if gateway != "" {
		m.routes[norm] = fmt.Sprintf("%s via %s dev %s", norm, gateway, iface)
	} else {
		m.routes[norm] = fmt.Sprintf("%s dev %s", norm, iface)
	}
	return nil
}

func (m *MemoryBackend) RemoveRoute(iface string, cidr string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	norm, err := NormalizeCIDR(cidr)
	if err != nil {
		return err
	}
	delete(m.routes, norm)
	return nil
}

func (m *MemoryBackend) ListRoutes(iface string) ([]string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	routes := make([]string, 0, len(m.routes))
	for _, r := range m.routes {
		routes = append(routes, r)
	}
	return routes, nil
}

func (m *MemoryBackend) PeerStats(iface string) (map[string]PeerRuntimeStats, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make(map[string]PeerRuntimeStats, len(m.peers))
	for pubKey, p := range m.peers {
		out[pubKey] = PeerRuntimeStats{
			PublicKey:           pubKey,
			Endpoint:            p.Endpoint,
			AllowedIPs:          strings.Join(p.AllowedIPs, ","),
			LatestHandshakeUnix: time.Now().Unix(),
			LatestHandshakeAgo:  "0s",
			PersistentKeepalive: p.PersistentKeepalive,
		}
	}
	return out, nil
}
