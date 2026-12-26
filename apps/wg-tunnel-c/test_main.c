/* SPDX-License-Identifier: MIT */
#include "wg_tunnel.h"

#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void test_generate_and_derive_keypair(void)
{
	char priv[64] = { 0 }, pub[64] = { 0 }, derived[64] = { 0 };
	assert(wg_tunnel_generate_keypair(priv, pub) == 0);
	assert(wg_tunnel_validate_pubkey(pub) == 0);
	assert(wg_tunnel_derive_pubkey(priv, derived) == 0);
	assert(strcmp(pub, derived) == 0);

	/* Verify RFC 7748 X25519 basepoint scalar multiplication test vector */
	wg_key test_priv = {
		0x77, 0x07, 0x6d, 0x0a, 0x73, 0x18, 0xa5, 0x7d,
		0x3c, 0x16, 0xc1, 0x72, 0x51, 0xb2, 0x66, 0x45,
		0xdf, 0x4c, 0x2f, 0x87, 0xeb, 0xc0, 0x99, 0x2a,
		0xb1, 0x77, 0xfb, 0xa5, 0x1d, 0xb9, 0x2c, 0x2a
	};
	wg_key expected_pub = {
		0x85, 0x20, 0xf0, 0x09, 0x89, 0x30, 0xa7, 0x54,
		0x74, 0x8b, 0x7d, 0xdc, 0xb4, 0x3e, 0xf7, 0x5a,
		0x0d, 0xbf, 0x3a, 0x0d, 0x26, 0x38, 0x1a, 0xf4,
		0xeb, 0xa4, 0xa9, 0x8e, 0xaa, 0x9b, 0x4e, 0x6a
	};
	wg_key actual_pub;
	wg_generate_public_key(actual_pub, test_priv);
	assert(memcmp(actual_pub, expected_pub, sizeof(wg_key)) == 0);
	printf("[PASS] test_generate_and_derive_keypair\n");
}

static void test_health_and_status_endpoints(void)
{
	TunnelBackend *backend = wg_tunnel_new_memory_backend();
	InterfaceConfig cfg;
	memset(&cfg, 0, sizeof(cfg));
	strncpy(cfg.interface, "wg0", IFNAMSIZ - 1);
	strncpy(cfg.address, "10.100.0.1/24", sizeof(cfg.address) - 1);
	cfg.listen_port = 51820;
	strncpy(cfg.local_cidrs[0], "10.244.0.0/16", MAX_CIDR_LEN - 1);
	strncpy(cfg.local_cidrs[1], "10.96.0.0/12", MAX_CIDR_LEN - 1);
	cfg.local_cidrs_count = 2;
	cfg.masquerade = true;

	TunnelManager mgr;
	char err[256] = { 0 };
	assert(wg_tunnel_manager_init(&mgr, backend, &cfg, err, sizeof(err)) == 0);

	char *resp = NULL;
	int code = wg_tunnel_handle_http(&mgr, "GET", "/ping", "", "", &resp);
	assert(code == 200);
	assert(resp != NULL);
	assert(strstr(resp, "\"status\": \"ok\"") != NULL);
	assert(strstr(resp, "\"interface\": \"wg0\"") != NULL);
	assert(strstr(resp, "\"address\": \"10.100.0.1/24\"") != NULL);
	assert(strstr(resp, "\"mode\": \"mock\"") != NULL);
	free(resp);

	wg_tunnel_manager_destroy(&mgr);
	backend->destroy(backend);
	printf("[PASS] test_health_and_status_endpoints\n");
}

static void test_peers_and_routes_lifecycle(void)
{
	TunnelBackend *backend = wg_tunnel_new_memory_backend();
	InterfaceConfig cfg;
	memset(&cfg, 0, sizeof(cfg));
	strncpy(cfg.interface, "wg0", IFNAMSIZ - 1);
	strncpy(cfg.address, "10.100.0.1/24", sizeof(cfg.address) - 1);
	cfg.listen_port = 51820;
	strncpy(cfg.local_cidrs[0], "10.244.0.0/16", MAX_CIDR_LEN - 1);
	cfg.local_cidrs_count = 1;

	TunnelManager mgr;
	char err[256] = { 0 };
	assert(wg_tunnel_manager_init(&mgr, backend, &cfg, err, sizeof(err)) == 0);

	char peer_priv[64], peer_pub[64];
	assert(wg_tunnel_generate_keypair(peer_priv, peer_pub) == 0);

	char req_body[512];
	snprintf(req_body, sizeof(req_body),
		 "{\"name\":\"k8s-edge-1\",\"cluster\":\"k8s-edge-1\",\"public_key\":\"%s\","
		 "\"endpoint\":\"172.18.0.5:51820\",\"allowed_ips\":[\"10.245.0.0/16\",\"10.97.0.0/12\"]}",
		 peer_pub);

	char *resp = NULL;
	int code = wg_tunnel_handle_http(&mgr, "POST", "/peers", "", req_body, &resp);
	assert(code == 200);
	assert(strstr(resp, "\"assigned_tunnel_ip\": \"10.100.0.2/24\"") != NULL);
	assert(strstr(resp, "\"tunnel_ip\": \"10.100.0.2\"") != NULL);
	assert(strstr(resp, mgr.cfg.public_key) != NULL);
	free(resp);

	/* Verify /status returns 1 peer and 3 programmed L3 routes (10.97.0.0/12 canonicalizes to 10.96.0.0/12) */
	code = wg_tunnel_handle_http(&mgr, "GET", "/status", "", "", &resp);
	assert(code == 200);
	assert(strstr(resp, "10.100.0.2/32 dev wg0") != NULL);
	assert(strstr(resp, "10.245.0.0/16 dev wg0") != NULL);
	assert(strstr(resp, "10.96.0.0/12 dev wg0") != NULL);
	free(resp);

	/* Add static route via POST /routes */
	code = wg_tunnel_handle_http(&mgr, "POST", "/routes", "", "{\"cidrs\":[\"10.250.0.0/16\"]}", &resp);
	assert(code == 200);
	assert(strstr(resp, "10.250.0.0/16 dev wg0") != NULL);
	free(resp);

	/* Delete peer by name via DELETE /peers?name=k8s-edge-1 */
	code = wg_tunnel_handle_http(&mgr, "DELETE", "/peers", "name=k8s-edge-1", "", &resp);
	assert(code == 200);
	assert(strstr(resp, "\"status\": \"deleted\"") != NULL);
	free(resp);
	assert(mgr.peers_count == 0);

	wg_tunnel_manager_destroy(&mgr);
	backend->destroy(backend);
	printf("[PASS] test_peers_and_routes_lifecycle\n");
}

typedef struct {
	TunnelManager *mgr;
	int bound_port;
	volatile bool stop;
} TestServerCtx;

static void *server_thread_fn(void *arg)
{
	TestServerCtx *ctx = (TestServerCtx *)arg;
	wg_tunnel_serve_http(ctx->mgr, 0, &ctx->bound_port, &ctx->stop);
	return NULL;
}

static void test_spoke_register_with_hub(void)
{
	TunnelBackend *hub_backend = wg_tunnel_new_memory_backend();
	InterfaceConfig hub_cfg;
	memset(&hub_cfg, 0, sizeof(hub_cfg));
	strncpy(hub_cfg.interface, "wg0", IFNAMSIZ - 1);
	strncpy(hub_cfg.address, "10.100.0.1/24", sizeof(hub_cfg.address) - 1);
	hub_cfg.listen_port = 51820;
	strncpy(hub_cfg.local_cidrs[0], "10.244.0.0/16", MAX_CIDR_LEN - 1);
	strncpy(hub_cfg.local_cidrs[1], "10.96.0.0/12", MAX_CIDR_LEN - 1);
	hub_cfg.local_cidrs_count = 2;

	TunnelManager hub_mgr;
	char err[256] = { 0 };
	assert(wg_tunnel_manager_init(&hub_mgr, hub_backend, &hub_cfg, err, sizeof(err)) == 0);
	strncpy(hub_mgr.cluster_name, "k8s-main", sizeof(hub_mgr.cluster_name) - 1);
	strncpy(hub_mgr.role, "hub", sizeof(hub_mgr.role) - 1);

	TestServerCtx srv = { .mgr = &hub_mgr, .bound_port = 0, .stop = false };
	pthread_t tid;
	assert(pthread_create(&tid, NULL, server_thread_fn, &srv) == 0);
	while (srv.bound_port == 0)
		usleep(10000);

	TunnelBackend *spoke_backend = wg_tunnel_new_memory_backend();
	InterfaceConfig spoke_cfg;
	memset(&spoke_cfg, 0, sizeof(spoke_cfg));
	strncpy(spoke_cfg.interface, "wg0", IFNAMSIZ - 1);
	spoke_cfg.listen_port = 51820;
	strncpy(spoke_cfg.local_cidrs[0], "10.245.0.0/16", MAX_CIDR_LEN - 1);
	strncpy(spoke_cfg.local_cidrs[1], "10.97.0.0/12", MAX_CIDR_LEN - 1);
	spoke_cfg.local_cidrs_count = 2;

	TunnelManager spoke_mgr;
	assert(wg_tunnel_manager_init(&spoke_mgr, spoke_backend, &spoke_cfg, err, sizeof(err)) == 0);
	strncpy(spoke_mgr.cluster_name, "k8s-edge-1", sizeof(spoke_mgr.cluster_name) - 1);
	strncpy(spoke_mgr.role, "spoke", sizeof(spoke_mgr.role) - 1);

	char hub_url[128];
	snprintf(hub_url, sizeof(hub_url), "http://127.0.0.1:%d", srv.bound_port);
	assert(wg_tunnel_register_with_hub(&spoke_mgr, hub_url, "172.18.0.2:51820", "172.18.0.3:51820", err, sizeof(err)) == 0);

	assert(strcmp(spoke_mgr.cfg.address, "10.100.0.2/24") == 0);
	assert(spoke_mgr.peers_count == 1);
	assert(hub_mgr.peers_count == 1);

	srv.stop = true;
	pthread_join(tid, NULL);

	wg_tunnel_manager_destroy(&spoke_mgr);
	spoke_backend->destroy(spoke_backend);
	wg_tunnel_manager_destroy(&hub_mgr);
	hub_backend->destroy(hub_backend);
	printf("[PASS] test_spoke_register_with_hub\n");
}

int main(void)
{
	test_generate_and_derive_keypair();
	test_health_and_status_endpoints();
	test_peers_and_routes_lifecycle();
	test_spoke_register_with_hub();
	printf("All C wg-tunnel unit tests passed!\n");
	return 0;
}
