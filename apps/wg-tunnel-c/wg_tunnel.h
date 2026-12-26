/* SPDX-License-Identifier: MIT */
#ifndef WG_TUNNEL_H
#define WG_TUNNEL_H

#include "wireguard.h"
#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define MAX_CIDRS 32
#define MAX_CIDR_LEN 64
#define MAX_PEERS 128
#define MAX_ROUTES 256
#define MAX_STR_LEN 128

typedef struct {
	char interface[IFNAMSIZ];
	char address[MAX_CIDR_LEN];
	int listen_port;
	int mtu;
	char private_key[64];
	char public_key[64];
	char local_cidrs[MAX_CIDRS][MAX_CIDR_LEN];
	size_t local_cidrs_count;
	bool masquerade;
	char mode[32]; /* "kernel", "userspace", or "mock" */
} InterfaceConfig;

typedef struct {
	char name[MAX_STR_LEN];
	char cluster[MAX_STR_LEN];
	char public_key[64];
	char preshared_key[64];
	char endpoint[MAX_STR_LEN];
	char tunnel_ip[MAX_CIDR_LEN];
	char allowed_ips[MAX_CIDRS][MAX_CIDR_LEN];
	size_t allowed_ips_count;
	char routes[MAX_CIDRS][MAX_CIDR_LEN];
	size_t routes_count;
	int persistent_keepalive;
	char updated_at[64];
} PeerConfig;

typedef struct {
	bool has_stats;
	char public_key[64];
	char endpoint[MAX_STR_LEN];
	char allowed_ips[512];
	int64_t latest_handshake_unix;
	char latest_handshake_ago[64];
	int64_t receive_bytes;
	int64_t transmit_bytes;
	int persistent_keepalive;
} PeerRuntimeStats;

typedef struct {
	char interface[IFNAMSIZ];
	char address[MAX_CIDR_LEN];
	int listen_port;
	int mtu;
	char private_key[64];
	char local_cidrs[MAX_CIDRS][MAX_CIDR_LEN];
	size_t local_cidrs_count;
	bool has_local_cidrs;
	bool has_masquerade;
	bool masquerade;
	PeerConfig peers[MAX_PEERS];
	size_t peers_count;
	char routes[MAX_CIDRS][MAX_CIDR_LEN];
	size_t routes_count;
} ConfigureRequest;

typedef struct {
	char cidrs[MAX_CIDRS][MAX_CIDR_LEN];
	size_t cidrs_count;
	char gateway[MAX_CIDR_LEN];
} RouteRequest;

typedef struct TunnelBackend TunnelBackend;

struct TunnelBackend {
	void *ctx;
	int (*configure_interface)(TunnelBackend *b, const InterfaceConfig *cfg, char *mode_out, size_t mode_sz, char *err_out, size_t err_sz);
	int (*apply_peer)(TunnelBackend *b, const char *iface, const PeerConfig *peer, char *err_out, size_t err_sz);
	int (*remove_peer)(TunnelBackend *b, const char *iface, const char *public_key, const char routes[][MAX_CIDR_LEN], size_t routes_count, char *err_out, size_t err_sz);
	int (*add_route)(TunnelBackend *b, const char *iface, const char *cidr, const char *gateway, char *err_out, size_t err_sz);
	int (*remove_route)(TunnelBackend *b, const char *iface, const char *cidr, char *err_out, size_t err_sz);
	int (*list_routes)(TunnelBackend *b, const char *iface, char ***routes_out, size_t *count_out, char *err_out, size_t err_sz);
	int (*peer_stats)(TunnelBackend *b, const char *iface, PeerRuntimeStats *stats_out, size_t max_stats, size_t *count_out, char *err_out, size_t err_sz);
	void (*destroy)(TunnelBackend *b);
};

typedef struct {
	pthread_rwlock_t mu;
	TunnelBackend *backend;
	char service_name[MAX_STR_LEN];
	char cluster_name[MAX_STR_LEN];
	char node_name[MAX_STR_LEN];
	char role[32];
	InterfaceConfig cfg;
	PeerConfig peers[MAX_PEERS];
	size_t peers_count;
} TunnelManager;

/* Key & CIDR helpers using the embeddable WireGuard C library */
int wg_tunnel_generate_keypair(char priv_b64[64], char pub_b64[64]);
int wg_tunnel_derive_pubkey(const char *priv_b64, char pub_b64[64]);
int wg_tunnel_validate_pubkey(const char *pub_b64);
int wg_tunnel_normalize_cidr(const char *input, char *out, size_t out_sz);
int wg_tunnel_validate_ifaddr(const char *addr, struct in_addr *ip_out, struct in_addr *net_out, int *prefix_out);

/* Backends */
TunnelBackend *wg_tunnel_new_system_backend(void);
TunnelBackend *wg_tunnel_new_memory_backend(void);

/* TunnelManager lifecycle & operations */
int wg_tunnel_manager_init(TunnelManager *mgr, TunnelBackend *backend, const InterfaceConfig *initial_cfg, char *err_out, size_t err_sz);
void wg_tunnel_manager_destroy(TunnelManager *mgr);

int wg_tunnel_upsert_peer(TunnelManager *mgr, const PeerConfig *in_peer, PeerConfig *applied_out, char *assigned_cidr_out, size_t cidr_sz, char *err_out, size_t err_sz);
int wg_tunnel_remove_peer(TunnelManager *mgr, const char *public_key, const char *name, PeerConfig *removed_out, char *err_out, size_t err_sz);
int wg_tunnel_reconfigure(TunnelManager *mgr, const ConfigureRequest *req, char *err_out, size_t err_sz);
int wg_tunnel_register_with_hub(TunnelManager *mgr, const char *hub_api_url, const char *hub_endpoint, const char *spoke_endpoint, char *err_out, size_t err_sz);

/* HTTP request dispatcher (returns HTTP status code and allocates *resp_body_out) */
int wg_tunnel_handle_http(TunnelManager *mgr, const char *method, const char *path, const char *query, const char *body, char **resp_body_out);

/* JSON Parsers for ConfigureRequest and PeerConfig */
int wg_tunnel_parse_configure_json(const char *json, ConfigureRequest *req, char *err_out, size_t err_sz);
int wg_tunnel_parse_peer_json(const char *json, PeerConfig *peer, char *err_out, size_t err_sz);
int wg_tunnel_parse_peers_array_json(const char *json, PeerConfig *peers, size_t max_peers, size_t *count_out, char *err_out, size_t err_sz);

/* HTTP Server helper */
int wg_tunnel_serve_http(TunnelManager *mgr, int port, int *bound_port_out, volatile bool *stop_flag);

#endif /* WG_TUNNEL_H */
