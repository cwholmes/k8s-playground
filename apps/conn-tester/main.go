package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
)

// StaticResponse is returned by the connectivity validation endpoint (/ and /ping).
type StaticResponse struct {
	Status           string           `json:"status"`
	Message          string           `json:"message"`
	ServiceName      string           `json:"service_name"`
	InstanceHostname string           `json:"instance_hostname"`
	NodeName         string           `json:"node_name,omitempty"`
	WorkloadTier     string           `json:"workload_tier,omitempty"`
	Requester        RequesterDetails `json:"requester"`
	Timestamp        string           `json:"timestamp"`
}

// RequesterDetails captures metadata about the incoming client request.
type RequesterDetails struct {
	IP            string   `json:"ip"`
	Port          string   `json:"port,omitempty"`
	RemoteAddr    string   `json:"remote_addr"`
	ForwardedFor  string   `json:"forwarded_for,omitempty"`
	Hostname      string   `json:"hostname,omitempty"`
	ResolvedNames []string `json:"resolved_names,omitempty"`
	HostHeader    string   `json:"host_header"`
	UserAgent     string   `json:"user_agent,omitempty"`
	Method        string   `json:"method"`
	Path          string   `json:"path"`
}

// ProxyRequest defines the target service details for the /proxy endpoint.
type ProxyRequest struct {
	URL            string            `json:"url,omitempty"`
	Scheme         string            `json:"scheme,omitempty"`
	Service        string            `json:"service,omitempty"`
	Host           string            `json:"host,omitempty"`
	Namespace      string            `json:"namespace,omitempty"`
	Port           int               `json:"port,omitempty"`
	Path           string            `json:"path,omitempty"`
	Method         string            `json:"method,omitempty"`
	Headers        map[string]string `json:"headers,omitempty"`
	Body           string            `json:"body,omitempty"`
	TimeoutSeconds int               `json:"timeout_seconds,omitempty"`
}

// ProxyResponse contains the details of the outgoing proxy request and the upstream response.
type ProxyResponse struct {
	Success          bool              `json:"success"`
	SourceHostname   string            `json:"source_hostname"`
	SourceNode       string            `json:"source_node,omitempty"`
	SourceTier       string            `json:"source_tier,omitempty"`
	Target           ProxyTargetInfo   `json:"target"`
	Response         *UpstreamResponse `json:"response,omitempty"`
	LatencyMs        int64             `json:"latency_ms"`
	Error            string            `json:"error,omitempty"`
	Timestamp        string            `json:"timestamp"`
}

// ProxyTargetInfo describes the resolved target service that was contacted.
type ProxyTargetInfo struct {
	URL         string   `json:"url"`
	Method      string   `json:"method"`
	Host        string   `json:"host"`
	ResolvedIPs []string `json:"resolved_ips,omitempty"`
}

// UpstreamResponse captures the HTTP response returned by the target service.
type UpstreamResponse struct {
	StatusCode int               `json:"status_code"`
	Status     string            `json:"status"`
	Headers    map[string]string `json:"headers"`
	Body       string            `json:"body"`
	JSONBody   any               `json:"json_body,omitempty"`
}

func main() {
	port := envOrDefault("PORT", "8080")
	addr := ":" + port

	mux := NewServerMux()

	log.Printf("Starting conn-tester service on %s (hostname=%s, node=%s, tier=%s)",
		addr, getHostname(), os.Getenv("NODE_NAME"), os.Getenv("WORKLOAD_TIER"))

	server := &http.Server{
		Addr:              addr,
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
	}

	if err := server.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		log.Fatalf("server failed: %v", err)
	}
}

// NewServerMux constructs the HTTP router with the static connectivity and proxy endpoints.
func NewServerMux() *http.ServeMux {
	mux := http.NewServeMux()
	mux.HandleFunc("/", handleStaticConnectivity)
	mux.HandleFunc("/ping", handleStaticConnectivity)
	mux.HandleFunc("/proxy", handleProxyRequest)
	return mux
}

func handleStaticConnectivity(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" && r.URL.Path != "/ping" {
		http.NotFound(w, r)
		return
	}

	reqDetails := extractRequesterDetails(r)

	log.Printf("[CONNECTIVITY] requester_ip=%s requester_hostname=%q resolved_names=%v remote_addr=%s forwarded_for=%q method=%s path=%s host=%s user_agent=%q",
		reqDetails.IP,
		reqDetails.Hostname,
		reqDetails.ResolvedNames,
		reqDetails.RemoteAddr,
		reqDetails.ForwardedFor,
		reqDetails.Method,
		reqDetails.Path,
		reqDetails.HostHeader,
		reqDetails.UserAgent,
	)

	resp := StaticResponse{
		Status:           "ok",
		Message:          envOrDefault("STATIC_RESPONSE_MESSAGE", "pong - connectivity validated"),
		ServiceName:      envOrDefault("SERVICE_NAME", "conn-tester"),
		InstanceHostname: getHostname(),
		NodeName:         os.Getenv("NODE_NAME"),
		WorkloadTier:     os.Getenv("WORKLOAD_TIER"),
		Requester:        reqDetails,
		Timestamp:        time.Now().UTC().Format(time.RFC3339),
	}

	writeJSON(w, http.StatusOK, resp)
}

func handleProxyRequest(w http.ResponseWriter, r *http.Request) {
	reqDetails := extractRequesterDetails(r)

	proxyReq, err := parseProxyRequest(r)
	if err != nil {
		log.Printf("[PROXY] bad request from ip=%s hostname=%q: %v", reqDetails.IP, reqDetails.Hostname, err)
		writeJSON(w, http.StatusBadRequest, map[string]string{
			"error": err.Error(),
		})
		return
	}

	targetURL, parsedURL, err := buildTargetURL(proxyReq)
	if err != nil {
		log.Printf("[PROXY] invalid target from ip=%s hostname=%q: %v", reqDetails.IP, reqDetails.Hostname, err)
		writeJSON(w, http.StatusBadRequest, map[string]string{
			"error": err.Error(),
		})
		return
	}

	method := strings.ToUpper(strings.TrimSpace(proxyReq.Method))
	if method == "" {
		method = http.MethodGet
	}

	timeout := 10 * time.Second
	if proxyReq.TimeoutSeconds > 0 {
		timeout = time.Duration(proxyReq.TimeoutSeconds) * time.Second
	}

	targetHost := parsedURL.Hostname()
	resolvedIPs, _ := net.LookupHost(targetHost)

	log.Printf("[PROXY] initiating proxy request from requester_ip=%s requester_hostname=%q -> method=%s target_url=%s target_host=%s resolved_ips=%v",
		reqDetails.IP, reqDetails.Hostname, method, targetURL, targetHost, resolvedIPs)

	ctx, cancel := context.WithTimeout(r.Context(), timeout)
	defer cancel()

	var bodyReader io.Reader
	if proxyReq.Body != "" {
		bodyReader = bytes.NewBufferString(proxyReq.Body)
	}

	outReq, err := http.NewRequestWithContext(ctx, method, targetURL, bodyReader)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{
			"error": fmt.Sprintf("failed to create proxy request: %v", err),
		})
		return
	}

	myHostname := getHostname()
	outReq.Header.Set("User-Agent", "conn-tester-proxy/1.0")
	outReq.Header.Set("X-Requester-Hostname", myHostname)
	if node := os.Getenv("NODE_NAME"); node != "" {
		outReq.Header.Set("X-Requester-Node", node)
	}
	for k, v := range proxyReq.Headers {
		outReq.Header.Set(k, v)
	}

	client := &http.Client{
		Timeout: timeout,
	}

	start := time.Now()
	resp, err := client.Do(outReq)
	latencyMs := time.Since(start).Milliseconds()

	proxyResp := ProxyResponse{
		SourceHostname: myHostname,
		SourceNode:     os.Getenv("NODE_NAME"),
		SourceTier:     os.Getenv("WORKLOAD_TIER"),
		Target: ProxyTargetInfo{
			URL:         targetURL,
			Method:      method,
			Host:         parsedURL.Host,
			ResolvedIPs: resolvedIPs,
		},
		LatencyMs: latencyMs,
		Timestamp: time.Now().UTC().Format(time.RFC3339),
	}

	if err != nil {
		proxyResp.Success = false
		proxyResp.Error = err.Error()
		log.Printf("[PROXY] request to %s failed after %dms: %v", targetURL, latencyMs, err)
		writeJSON(w, http.StatusBadGateway, proxyResp)
		return
	}
	defer resp.Body.Close()

	rawBody, readErr := io.ReadAll(io.LimitReader(resp.Body, 1<<20)) // 1 MiB limit
	if readErr != nil {
		proxyResp.Success = false
		proxyResp.Error = fmt.Sprintf("failed reading upstream response body: %v", readErr)
		log.Printf("[PROXY] error reading body from %s: %v", targetURL, readErr)
		writeJSON(w, http.StatusBadGateway, proxyResp)
		return
	}

	headers := make(map[string]string, len(resp.Header))
	for k, vals := range resp.Header {
		headers[k] = strings.Join(vals, ", ")
	}

	upstream := &UpstreamResponse{
		StatusCode: resp.StatusCode,
		Status:     resp.Status,
		Headers:    headers,
		Body:       string(rawBody),
	}

	var parsedJSON any
	if len(rawBody) > 0 && json.Unmarshal(rawBody, &parsedJSON) == nil {
		upstream.JSONBody = parsedJSON
	}

	proxyResp.Success = resp.StatusCode >= 200 && resp.StatusCode < 400
	proxyResp.Response = upstream

	log.Printf("[PROXY] completed request to %s status=%d latency=%dms", targetURL, resp.StatusCode, latencyMs)
	writeJSON(w, http.StatusOK, proxyResp)
}

func extractRequesterDetails(r *http.Request) RequesterDetails {
	host, port, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		host = r.RemoteAddr
	}

	forwardedFor := r.Header.Get("X-Forwarded-For")
	clientIP := host
	if forwardedFor != "" {
		parts := strings.Split(forwardedFor, ",")
		if first := strings.TrimSpace(parts[0]); first != "" {
			clientIP = first
		}
	} else if realIP := strings.TrimSpace(r.Header.Get("X-Real-Ip")); realIP != "" {
		clientIP = realIP
	}

	var resolvedNames []string
	lookupCtx, cancel := context.WithTimeout(r.Context(), 500*time.Millisecond)
	defer cancel()
	names, err := net.DefaultResolver.LookupAddr(lookupCtx, clientIP)
	if err == nil {
		for _, n := range names {
			resolvedNames = append(resolvedNames, strings.TrimSuffix(n, "."))
		}
	}

	hostname := strings.TrimSpace(r.Header.Get("X-Requester-Hostname"))
	if hostname == "" && len(resolvedNames) > 0 {
		hostname = resolvedNames[0]
	}
	if hostname == "" {
		hostname = clientIP
	}

	return RequesterDetails{
		IP:            clientIP,
		Port:          port,
		RemoteAddr:    r.RemoteAddr,
		ForwardedFor:  forwardedFor,
		Hostname:      hostname,
		ResolvedNames: resolvedNames,
		HostHeader:    r.Host,
		UserAgent:     r.UserAgent(),
		Method:        r.Method,
		Path:          r.URL.Path,
	}
}

func parseProxyRequest(r *http.Request) (ProxyRequest, error) {
	var req ProxyRequest

	if r.Body != nil && r.ContentLength != 0 {
		data, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
		if err != nil {
			return req, fmt.Errorf("failed to read request body: %w", err)
		}
		if len(bytes.TrimSpace(data)) > 0 {
			if err := json.Unmarshal(data, &req); err != nil {
				return req, fmt.Errorf("invalid JSON payload: %w", err)
			}
		}
	}

	q := r.URL.Query()
	if v := q.Get("url"); v != "" && req.URL == "" {
		req.URL = v
	}
	if v := q.Get("scheme"); v != "" && req.Scheme == "" {
		req.Scheme = v
	}
	if v := q.Get("service"); v != "" && req.Service == "" {
		req.Service = v
	}
	if v := q.Get("host"); v != "" && req.Host == "" {
		req.Host = v
	}
	if v := q.Get("namespace"); v != "" && req.Namespace == "" {
		req.Namespace = v
	}
	if v := q.Get("port"); v != "" && req.Port == 0 {
		p, err := strconv.Atoi(v)
		if err != nil {
			return req, fmt.Errorf("invalid port %q: %w", v, err)
		}
		req.Port = p
	}
	if v := q.Get("path"); v != "" && req.Path == "" {
		req.Path = v
	}
	if v := q.Get("method"); v != "" && req.Method == "" {
		req.Method = v
	}
	if v := q.Get("timeout_seconds"); v != "" && req.TimeoutSeconds == 0 {
		t, err := strconv.Atoi(v)
		if err != nil {
			return req, fmt.Errorf("invalid timeout_seconds %q: %w", v, err)
		}
		req.TimeoutSeconds = t
	}

	return req, nil
}

func buildTargetURL(req ProxyRequest) (string, *url.URL, error) {
	if strings.TrimSpace(req.URL) != "" {
		rawURL := strings.TrimSpace(req.URL)
		if !strings.Contains(rawURL, "://") {
			rawURL = "http://" + rawURL
		}
		u, err := url.Parse(rawURL)
		if err != nil || u.Host == "" {
			return "", nil, fmt.Errorf("invalid target url %q", req.URL)
		}
		return u.String(), u, nil
	}

	host := strings.TrimSpace(req.Host)
	if host == "" {
		host = strings.TrimSpace(req.Service)
	}
	if host == "" {
		return "", nil, fmt.Errorf("either 'url' or 'host'/'service' must be provided")
	}

	if req.Namespace != "" && !strings.Contains(host, ".") {
		host = fmt.Sprintf("%s.%s.svc.cluster.local", host, strings.TrimSpace(req.Namespace))
	}

	scheme := strings.TrimSpace(req.Scheme)
	if scheme == "" {
		scheme = "http"
	}

	hostPort := host
	if req.Port > 0 && !strings.Contains(host, ":") {
		hostPort = fmt.Sprintf("%s:%d", host, req.Port)
	}

	path := strings.TrimSpace(req.Path)
	if path == "" {
		path = "/ping"
	} else if !strings.HasPrefix(path, "/") {
		path = "/" + path
	}

	u := &url.URL{
		Scheme: scheme,
		Host:   hostPort,
		Path:   path,
	}
	return u.String(), u, nil
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	_ = enc.Encode(payload)
}

func getHostname() string {
	if h, err := os.Hostname(); err == nil && h != "" {
		return h
	}
	return "unknown"
}

func envOrDefault(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}
