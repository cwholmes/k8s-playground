/* SPDX-License-Identifier: MIT */
#include "wg_tunnel.h"

#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>

typedef struct {
	TunnelManager *mgr;
	char hub_api_url[256];
	char hub_endpoint[128];
	char spoke_endpoint[128];
} HubRegArgs;

static void *hub_registration_loop(void *arg)
{
	HubRegArgs *ha = (HubRegArgs *)arg;
	for (;;) {
		char err[256] = { 0 };
		if (wg_tunnel_register_with_hub(ha->mgr, ha->hub_api_url, ha->hub_endpoint, ha->spoke_endpoint, err, sizeof(err)) < 0) {
			fprintf(stderr, "[WG-C] hub registration attempt with %s failed (will retry): %s\n", ha->hub_api_url, err);
			sleep(5);
			continue;
		}
		sleep(30);
	}
	return NULL;
}

static const char *get_env_default(const char *key, const char *def)
{
	const char *v = getenv(key);
	return (v && v[0]) ? v : def;
}

static char *read_file_all(const char *path)
{
	FILE *fp = fopen(path, "rb");
	if (!fp)
		return NULL;
	fseek(fp, 0, SEEK_END);
	long sz = ftell(fp);
	fseek(fp, 0, SEEK_SET);
	if (sz <= 0) {
		fclose(fp);
		return NULL;
	}
	char *buf = malloc((size_t)sz + 1);
	if (!buf) {
		fclose(fp);
		return NULL;
	}
	size_t n = fread(buf, 1, (size_t)sz, fp);
	buf[n] = '\0';
	fclose(fp);
	return buf;
}

int main(void)
{
	signal(SIGPIPE, SIG_IGN);

	int http_port = atoi(get_env_default("PORT", "8090"));
	int listen_port = atoi(get_env_default("WG_LISTEN_PORT", "51820"));
	int mtu = atoi(get_env_default("WG_MTU", "1420"));
	const char *masq_env = get_env_default("WG_MASQUERADE", "true");
	bool masquerade = (strcasecmp(masq_env, "true") == 0 || strcmp(masq_env, "1") == 0);

	InterfaceConfig init_cfg;
	memset(&init_cfg, 0, sizeof(init_cfg));
	strncpy(init_cfg.interface, get_env_default("WG_INTERFACE", "wg0"), IFNAMSIZ - 1);
	strncpy(init_cfg.address, get_env_default("WG_ADDRESS", ""), sizeof(init_cfg.address) - 1);
	init_cfg.listen_port = listen_port;
	init_cfg.mtu = mtu;
	strncpy(init_cfg.private_key, get_env_default("WG_PRIVATE_KEY", ""), sizeof(init_cfg.private_key) - 1);
	init_cfg.masquerade = masquerade;

	const char *cidrs_env = getenv("WG_LOCAL_CIDRS");
	if (cidrs_env && cidrs_env[0]) {
		char *copy = strdup(cidrs_env);
		char *saveptr = NULL;
		for (char *tok = strtok_r(copy, ",", &saveptr); tok && init_cfg.local_cidrs_count < MAX_CIDRS; tok = strtok_r(NULL, ",", &saveptr)) {
			char norm[MAX_CIDR_LEN];
			if (wg_tunnel_normalize_cidr(tok, norm, sizeof(norm)) == 0)
				strncpy(init_cfg.local_cidrs[init_cfg.local_cidrs_count++], norm, MAX_CIDR_LEN - 1);
		}
		free(copy);
	}

	const char *mock_env = get_env_default("WG_MOCK", "false");
	TunnelBackend *backend = (strcasecmp(mock_env, "true") == 0 || strcmp(mock_env, "1") == 0)
		? wg_tunnel_new_memory_backend()
		: wg_tunnel_new_system_backend();

	TunnelManager mgr;
	char err[256] = { 0 };
	if (wg_tunnel_manager_init(&mgr, backend, &init_cfg, err, sizeof(err)) < 0) {
		fprintf(stderr, "Failed initializing C WireGuard tunnel manager: %s\n", err);
		return 1;
	}

	const char *cfg_file = getenv("WG_CONFIG_FILE");
	if (cfg_file && cfg_file[0]) {
		char *content = read_file_all(cfg_file);
		if (content) {
			ConfigureRequest req;
			if (wg_tunnel_parse_configure_json(content, &req, err, sizeof(err)) < 0 ||
			    wg_tunnel_reconfigure(&mgr, &req, err, sizeof(err)) < 0) {
				fprintf(stderr, "Failed applying WG_CONFIG_FILE %s: %s\n", cfg_file, err);
				free(content);
				return 1;
			}
			free(content);
		}
	}

	const char *peers_json = getenv("WG_PEERS_JSON");
	if (peers_json && peers_json[0]) {
		PeerConfig peers[MAX_PEERS];
		size_t count = 0;
		if (wg_tunnel_parse_peers_array_json(peers_json, peers, MAX_PEERS, &count, err, sizeof(err)) < 0) {
			fprintf(stderr, "Invalid WG_PEERS_JSON: %s\n", err);
			return 1;
		}
		for (size_t i = 0; i < count; i++) {
			if (wg_tunnel_upsert_peer(&mgr, &peers[i], NULL, NULL, 0, err, sizeof(err)) < 0) {
				fprintf(stderr, "Failed configuring static peer %s: %s\n", peers[i].public_key, err);
				return 1;
			}
		}
	}

	const char *hub_api = getenv("HUB_API_URL");
	const char *hub_ep = getenv("HUB_ENDPOINT");
	const char *spoke_ep = getenv("SPOKE_ENDPOINT");
	if (hub_api && hub_api[0] && hub_ep && hub_ep[0]) {
		HubRegArgs *ha = calloc(1, sizeof(*ha));
		if (ha) {
			ha->mgr = &mgr;
			strncpy(ha->hub_api_url, hub_api, sizeof(ha->hub_api_url) - 1);
			strncpy(ha->hub_endpoint, hub_ep, sizeof(ha->hub_endpoint) - 1);
			if (spoke_ep)
				strncpy(ha->spoke_endpoint, spoke_ep, sizeof(ha->spoke_endpoint) - 1);
			pthread_t tid;
			if (pthread_create(&tid, NULL, hub_registration_loop, ha) == 0)
				pthread_detach(tid);
		}
	}

	fprintf(stderr, "Starting wg-tunnel (C library backend) API on :%d (interface=%s, address=%s, pubkey=%s, listen_port=%d, role=%s, mode=%s)\n",
		http_port, mgr.cfg.interface, mgr.cfg.address, mgr.cfg.public_key, mgr.cfg.listen_port, mgr.role, mgr.cfg.mode);

	if (wg_tunnel_serve_http(&mgr, http_port, NULL, NULL) < 0) {
		fprintf(stderr, "wg-tunnel HTTP server failed\n");
		return 1;
	}

	wg_tunnel_manager_destroy(&mgr);
	backend->destroy(backend);
	return 0;
}
