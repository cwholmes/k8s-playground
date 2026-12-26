# WireGuard L3 Tunnel Controller in C (`wg-tunnel-c`)

A standalone **C11** implementation of the `wg-tunnel` Layer 3 (L3) WireGuard tunnel controller that uses the **embeddable WireGuard C library (`wireguard.h` / `wireguard.c`)** and **Linux Netlink (`NETLINK_GENERIC` / `NETLINK_ROUTE`)** directly instead of shelling out to `wg` or `ip` command-line tools.

`wg-tunnel-c` is a drop-in replacement for [`apps/wg-tunnel`](../wg-tunnel/README.md), exposing the identical HTTP REST API, environment variables, and automatic Hub/Spoke cluster registration workflow.

---

## Key Differences from the Go Implementation (`apps/wg-tunnel`)

1. **Direct WireGuard C Library (`wireguard.h` / `wireguard.c`)**:
   - Uses `wg_add_device()`, `wg_set_device()`, `wg_get_device()`, `wg_del_device()`, and `wg_free_device()` from the WireGuard embeddable C library to communicate directly with the Linux kernel WireGuard Generic Netlink family (`"wireguard"`, `WG_CMD_SET_DEVICE` / `WG_CMD_GET_DEVICE`).
   - Performs X25519 key clamping, private key generation (`wg_generate_private_key`), public key derivation (`wg_generate_public_key`), and constant-time Base64 encoding/decoding (`wg_key_to_base64` / `wg_key_from_base64`) natively in C without temporary key files on disk.
   - Includes a direct Userspace UAPI Unix domain socket fallback (`wg_uapi_set_device()` / `wg_uapi_get_device()` on `/var/run/wireguard/<iface>.sock`) when running with a userspace TUN device in container environments lacking the kernel `wireguard` module.
2. **Direct Linux RTNetlink Interface & Route Programming**:
   - Assigns interface IPv4 CIDR addresses (`RTM_NEWADDR`), sets interface MTU and `IFF_UP` state (`RTM_NEWLINK`), and adds/replaces, deletes, and lists L3 routes (`RTM_NEWROUTE`, `RTM_DELROUTE`, `RTM_GETROUTE`) directly over `AF_NETLINK` (`NETLINK_ROUTE`) sockets without invoking `ip` CLI subprocesses.
3. **Zero External C Library Dependencies**:
   - Self-contained C11 codebase (`wireguard.h`, `wireguard.c`, `wg_tunnel.h`, `wg_tunnel.c`, `main.c`, `test_main.c`) requiring only standard POSIX `libc` and `libpthread`.

---

## Building & Running Unit Tests

```bash
cd apps/wg-tunnel-c

# Run unit tests (Curve25519 RFC 7748 vectors, REST API, peer/route lifecycle, spoke-to-hub registration)
make test

# Build the wg-tunnel binary
make all
```

### Building the Container Image

```bash
docker build -t wg-tunnel-c:latest apps/wg-tunnel-c
```

Or use the C implementation in the `wireguard` edge profile by setting `WG_TUNNEL_IMPL=c`:

```bash
WG_TUNNEL_IMPL=c mise run setup-main -- --profile wireguard
WG_TUNNEL_IMPL=c mise run add-edge -- --profile wireguard
```

---

## Environment Variables

| Variable | Default | Description |
| :--- | :--- | :--- |
| `PORT` | `8090` | HTTP control API listen port |
| `WG_INTERFACE` | `wg0` | WireGuard network interface name |
| `WG_ADDRESS` | *(empty / auto-assigned on spoke)* | Local tunnel IP CIDR (e.g., `10.100.0.1/24`) |
| `WG_LISTEN_PORT` | `51820` | WireGuard UDP listen port |
| `WG_MTU` | `1420` | WireGuard interface MTU |
| `WG_PRIVATE_KEY` | *(auto-generated)* | Base64 X25519 private key (generated via `wg_generate_private_key()` if omitted) |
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
| `WG_MOCK` | `false` | Use in-memory mock backend instead of executing Linux Netlink operations |

---

## HTTP API Endpoints

- `GET /`, `GET /ping`, `GET /healthz`: Returns `HealthResponse` with interface summary, public key, listen port, mode, and peer count.
- `GET /status`: Queries live peer statistics via `wg_get_device()` and L3 routes via `wg_netlink_list_routes4()`, returning `TunnelStatusResponse`.
- `POST /configure`: Dynamically reconfigures the WireGuard device via `wg_set_device()` and updates interface addresses/routes.
- `GET /peers`, `POST /peers`, `DELETE /peers`: Lists peers, adds/updates peers via `wg_set_device()` (auto-allocating a tunnel IP when needed), or removes peers via `WGPEER_REMOVE_ME`.
- `GET /routes`, `POST /routes`, `DELETE /routes`: Lists, adds, or removes L3 routes over `wg0` via `NETLINK_ROUTE`.
