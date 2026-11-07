# WireGuard L3 Tunnel Controller (`wg-tunnel`)

A Go service that configures and manages a **Layer 3 (L3) WireGuard tunnel** (`wg0`) between Kubernetes clusters (such as `k8s-main` and standalone edge clusters `k8s-edge-N`).

`wg-tunnel` automatically attempts to create a Linux kernel WireGuard interface (`ip link add wg0 type wireguard`) and transparently falls back to a userspace TUN device (`wireguard-go`) when the host kernel does not expose the `wireguard` module. It manages X25519 key generation, peer configuration, kernel L3 routing (`ip route`), IPv4 forwarding, and optional iptables NAT/forwarding rules, while exposing a REST API for dynamic peer registration and status inspection.

---

## Features

1. **Kernel + Userspace WireGuard Compatibility**:
   - Uses kernel WireGuard (`iproute2` + `wg`) when available, with automatic fallback to `wireguard-go` userspace TUN devices for container/VM environments.
   - Includes an in-memory mock backend (`WG_MOCK=true`) for fast, unprivileged unit testing.
2. **Automatic & Dynamic Peer Registration**:
   - **Hub Mode (`WG_ROLE=hub`)**: Listens on UDP (`:51820`) and HTTP (`:8090`), auto-allocates tunnel IPs (e.g. `10.100.0.2/24`, `10.100.0.3/24`) to registering spoke clusters, programs kernel L3 routes to remote cluster Pod/Service CIDRs, and returns the hub's public key and cloud CIDRs in a single handshake response.
   - **Spoke Mode (`WG_ROLE=spoke`)**: Automatically registers with `HUB_API_URL` (`POST /peers`), configures its assigned tunnel IP on `wg0`, adds the hub peer (`HUB_ENDPOINT`), and installs L3 kernel routes to the main cluster CIDRs (`10.244.0.0/16`, `10.100.0.0/24`).
3. **REST API for Runtime Configuration**:
   - Inspect live tunnel status, public keys, peer handshakes/transfer bytes, and kernel routes, or dynamically add/remove peers and L3 routes via HTTP JSON requests.

---

## Environment Variables

| Variable | Default | Description |
| :--- | :--- | :--- |
| `PORT` | `8090` | HTTP control API listen port |
| `WG_INTERFACE` | `wg0` | WireGuard network interface name |
| `WG_ADDRESS` | *(empty / auto-assigned on spoke)* | Local tunnel IP CIDR (e.g., `10.100.0.1/24`) |
| `WG_LISTEN_PORT` | `51820` | WireGuard UDP listen port |
| `WG_MTU` | `1420` | WireGuard interface MTU |
| `WG_PRIVATE_KEY` | *(auto-generated)* | Base64 X25519 private key (generated at startup if omitted) |
| `WG_LOCAL_CIDRS` | *(empty)* | Comma-separated local cluster CIDRs advertised to peers (e.g., `10.244.0.0/16,10.96.0.0/12`) |
| `WG_MASQUERADE` | `true` | Enable `iptables` `FORWARD` and `POSTROUTING` `MASQUERADE` rules on the tunnel interface |
| `WG_ROLE` | `hub` | Node role (`hub` or `spoke`) |
| `CLUSTER_NAME` | `k8s-main` | Local Kubernetes cluster name |
| `NODE_NAME` | *(from Downward API)* | Local Kubernetes node name |
| `HUB_API_URL` | *(empty)* | Hub control API URL for automatic spoke registration (e.g., `http://172.18.0.2:30580`) |
| `HUB_ENDPOINT` | *(empty)* | Hub WireGuard UDP endpoint `host:port` (e.g., `172.18.0.2:51820`) |
| `SPOKE_ENDPOINT` | *(empty)* | Optional spoke WireGuard UDP endpoint `host:port` advertised to the hub |
| `WG_PEERS_JSON` | *(empty)* | Optional JSON array of `PeerConfig` objects to bootstrap at startup |
| `WG_CONFIG_FILE` | *(empty)* | Optional path to a JSON `ConfigureRequest` file loaded at startup |
| `WG_MOCK` | `false` | Use in-memory mock backend instead of executing Linux network commands |

---

## HTTP API Endpoints

### 1. Health & Summary (`GET /`, `GET /ping`, or `GET /healthz`)

Returns the local WireGuard interface summary, public key, tunnel IP, mode (`kernel`, `userspace`, or `mock`), and active peer count.

```bash
curl -s http://localhost:8090/ping | jq
```

### 2. Full Tunnel & L3 Route Status (`GET /status`)

Returns the complete WireGuard interface configuration, all registered peers with live handshake timestamps and RX/TX byte counters (`wg show wg0 dump`), and kernel L3 routes (`ip route show dev wg0`).

```bash
curl -s http://localhost:8090/status | jq
```

### 3. Reconfigure Interface & Peers (`POST /configure`)

Dynamically updates the local WireGuard interface parameters, local CIDRs, static routes, and peers.

```bash
curl -s -X POST http://localhost:8090/configure \
  -H "Content-Type: application/json" \
  -d '{
    "address": "10.100.0.1/24",
    "listen_port": 51820,
    "local_cidrs": ["10.244.0.0/16", "10.96.0.0/12"]
  }' | jq
```

### 4. List, Add/Register, or Remove Peers (`GET /peers`, `POST /peers`, `DELETE /peers`)

Add or update a remote cluster peer and automatically program kernel L3 routes for its `allowed_ips`:

```bash
curl -s -X POST http://localhost:8090/peers \
  -H "Content-Type: application/json" \
  -d '{
    "name": "k8s-edge-1",
    "cluster": "k8s-edge-1",
    "public_key": "<BASE64_PUBLIC_KEY>",
    "endpoint": "172.18.0.5:51820",
    "tunnel_ip": "10.100.0.2",
    "allowed_ips": ["10.100.0.2/32", "10.245.0.0/16"]
  }' | jq
```

Remove a peer and its L3 routes by `name` or `public_key`:

```bash
curl -s -X DELETE "http://localhost:8090/peers?name=k8s-edge-1" | jq
```

### 5. Manage L3 Routes (`GET /routes`, `POST /routes`, `DELETE /routes`)

Inspect, add, or remove static L3 routes over `wg0`:

```bash
curl -s -X POST http://localhost:8090/routes \
  -H "Content-Type: application/json" \
  -d '{"cidrs": ["10.245.0.0/16"]}' | jq
```
