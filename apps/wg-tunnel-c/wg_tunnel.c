/* SPDX-License-Identifier: MIT */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include "wg_tunnel.h"

#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* ============================================================================
 * String, Time & Dynamic Buffer Helpers
 * ============================================================================ */

static void trim_whitespace(char *s)
{
	if (!s)
		return;
	char *p = s;
	while (*p && isspace((unsigned char)*p))
		p++;
	if (p != s)
		memmove(s, p, strlen(p) + 1);
	size_t len = strlen(s);
	while (len > 0 && isspace((unsigned char)s[len - 1]))
		s[--len] = '\0';
}

static void iso8601_now(char out[64])
{
	time_t now = time(NULL);
	struct tm tm_utc;
	gmtime_r(&now, &tm_utc);
	strftime(out, 64, "%Y-%m-%dT%H:%M:%SZ", &tm_utc);
}

typedef struct {
	char *data;
	size_t len;
	size_t cap;
} StrBuf;

static void sb_init(StrBuf *sb)
{
	sb->cap = 1024;
	sb->len = 0;
	sb->data = malloc(sb->cap);
	if (sb->data)
		sb->data[0] = '\0';
}

static void sb_appendf(StrBuf *sb, const char *fmt, ...)
{
	if (!sb->data)
		return;
	va_list ap;
	va_start(ap, fmt);
	int needed = vsnprintf(NULL, 0, fmt, ap);
	va_end(ap);
	if (needed < 0)
		return;

	if (sb->len + (size_t)needed + 1 > sb->cap) {
		size_t ncap = sb->cap * 2;
		while (ncap < sb->len + (size_t)needed + 1)
			ncap *= 2;
		char *ndata = realloc(sb->data, ncap);
		if (!ndata)
			return;
		sb->data = ndata;
		sb->cap = ncap;
	}

	va_start(ap, fmt);
	vsnprintf(sb->data + sb->len, sb->cap - sb->len, fmt, ap);
	va_end(ap);
	sb->len += (size_t)needed;
}

static void sb_append_json_str(StrBuf *sb, const char *s)
{
	sb_appendf(sb, "\"");
	if (s) {
		for (const char *p = s; *p; p++) {
			if (*p == '\"')
				sb_appendf(sb, "\\\"");
			else if (*p == '\\')
				sb_appendf(sb, "\\\\");
			else if (*p == '\n')
				sb_appendf(sb, "\\n");
			else if (*p == '\r')
				sb_appendf(sb, "\\r");
			else if (*p == '\t')
				sb_appendf(sb, "\\t");
			else
				sb_appendf(sb, "%c", *p);
		}
	}
	sb_appendf(sb, "\"");
}

/* ============================================================================
 * Key & CIDR Validation Helpers (Using Embeddable WireGuard C Library)
 * ============================================================================ */

int wg_tunnel_generate_keypair(char priv_b64[64], char pub_b64[64])
{
	wg_key priv, pub;
	wg_key_b64_string priv_str, pub_str;

	wg_generate_private_key(priv);
	if (wg_key_is_zero(priv))
		return -1;
	wg_generate_public_key(pub, priv);
	wg_key_to_base64(priv_str, priv);
	wg_key_to_base64(pub_str, pub);

	strncpy(priv_b64, priv_str, 63);
	priv_b64[63] = '\0';
	strncpy(pub_b64, pub_str, 63);
	pub_b64[63] = '\0';
	return 0;
}

int wg_tunnel_derive_pubkey(const char *priv_b64, char pub_b64[64])
{
	if (!priv_b64)
		return -EINVAL;
	char clean[64];
	strncpy(clean, priv_b64, sizeof(clean) - 1);
	clean[sizeof(clean) - 1] = '\0';
	trim_whitespace(clean);

	wg_key priv, pub;
	wg_key_b64_string pub_str;
	if (wg_key_from_base64(priv, clean) < 0)
		return -EINVAL;
	wg_generate_public_key(pub, priv);
	wg_key_to_base64(pub_str, pub);
	strncpy(pub_b64, pub_str, 63);
	pub_b64[63] = '\0';
	return 0;
}

int wg_tunnel_validate_pubkey(const char *pub_b64)
{
	if (!pub_b64)
		return -EINVAL;
	char clean[64];
	strncpy(clean, pub_b64, sizeof(clean) - 1);
	clean[sizeof(clean) - 1] = '\0';
	trim_whitespace(clean);

	wg_key pub;
	return wg_key_from_base64(pub, clean);
}

int wg_tunnel_normalize_cidr(const char *input, char *out, size_t out_sz)
{
	if (!input || !out || out_sz == 0)
		return -EINVAL;
	char s[128];
	strncpy(s, input, sizeof(s) - 1);
	s[sizeof(s) - 1] = '\0';
	trim_whitespace(s);
	if (!s[0])
		return -EINVAL;

	char *slash = strchr(s, '/');
	if (!slash) {
		struct in_addr ip4;
		struct in6_addr ip6;
		if (inet_pton(AF_INET, s, &ip4) == 1) {
			char norm[INET_ADDRSTRLEN];
			inet_ntop(AF_INET, &ip4, norm, sizeof(norm));
			snprintf(out, out_sz, "%s/32", norm);
			return 0;
		}
		if (inet_pton(AF_INET6, s, &ip6) == 1) {
			char norm[INET6_ADDRSTRLEN];
			inet_ntop(AF_INET6, &ip6, norm, sizeof(norm));
			snprintf(out, out_sz, "%s/128", norm);
			return 0;
		}
		return -EINVAL;
	}

	*slash = '\0';
	const char *prefix_str = slash + 1;
	if (!prefix_str[0])
		return -EINVAL;
	char *endptr = NULL;
	long prefix = strtol(prefix_str, &endptr, 10);
	if (*endptr != '\0')
		return -EINVAL;

	struct in_addr ip4;
	if (inet_pton(AF_INET, s, &ip4) == 1) {
		if (prefix < 0 || prefix > 32)
			return -EINVAL;
		uint32_t mask = (prefix == 0) ? 0 : htonl(0xFFFFFFFFu << (32 - prefix));
		ip4.s_addr &= mask;
		char norm[INET_ADDRSTRLEN];
		inet_ntop(AF_INET, &ip4, norm, sizeof(norm));
		snprintf(out, out_sz, "%s/%ld", norm, prefix);
		return 0;
	}

	struct in6_addr ip6;
	if (inet_pton(AF_INET6, s, &ip6) == 1) {
		if (prefix < 0 || prefix > 128)
			return -EINVAL;
		int full_bytes = (int)(prefix / 8);
		int rem_bits = (int)(prefix % 8);
		if (full_bytes < 16) {
			if (rem_bits > 0) {
				ip6.s6_addr[full_bytes] &= (uint8_t)(0xFF << (8 - rem_bits));
				full_bytes++;
			}
			if (full_bytes < 16)
				memset(&ip6.s6_addr[full_bytes], 0, 16 - (size_t)full_bytes);
		}
		char norm[INET6_ADDRSTRLEN];
		inet_ntop(AF_INET6, &ip6, norm, sizeof(norm));
		snprintf(out, out_sz, "%s/%ld", norm, prefix);
		return 0;
	}

	return -EINVAL;
}

int wg_tunnel_validate_ifaddr(const char *addr, struct in_addr *ip_out, struct in_addr *net_out, int *prefix_out)
{
	if (!addr)
		return -EINVAL;
	char s[128];
	strncpy(s, addr, sizeof(s) - 1);
	s[sizeof(s) - 1] = '\0';
	trim_whitespace(s);

	char *slash = strchr(s, '/');
	if (!slash)
		return -EINVAL;
	*slash = '\0';
	char *endptr = NULL;
	long prefix = strtol(slash + 1, &endptr, 10);
	if (*endptr != '\0' || prefix < 0 || prefix > 32)
		return -EINVAL;

	struct in_addr ip4;
	if (inet_pton(AF_INET, s, &ip4) != 1)
		return -EINVAL;

	uint32_t mask = (prefix == 0) ? 0 : htonl(0xFFFFFFFFu << (32 - prefix));
	if (ip_out)
		*ip_out = ip4;
	if (net_out) {
		net_out->s_addr = ip4.s_addr & mask;
	}
	if (prefix_out)
		*prefix_out = (int)prefix;
	return 0;
}

/* ============================================================================
 * SystemBackend: Direct C WireGuard Library + Linux RTNetlink
 * ============================================================================ */

typedef struct {
	pthread_mutex_t mu;
	char mode[32];
} SystemBackendCtx;

static void write_sysctl_file(const char *path, const char *val)
{
	int fd = open(path, O_WRONLY | O_TRUNC | O_CLOEXEC);
	if (fd >= 0) {
		ssize_t unused = write(fd, val, strlen(val));
		(void)unused;
		close(fd);
	}
}

static int run_silent_prog(char *const argv[])
{
	pid_t pid = fork();
	if (pid < 0)
		return -errno;
	if (pid == 0) {
		int devnull = open("/dev/null", O_RDWR);
		if (devnull >= 0) {
			dup2(devnull, STDOUT_FILENO);
			dup2(devnull, STDERR_FILENO);
			close(devnull);
		}
		execvp(argv[0], argv);
		_exit(127);
	}
	int status = 0;
	if (waitpid(pid, &status, 0) < 0)
		return -errno;
	return (WIFEXITED(status) && WEXITSTATUS(status) == 0) ? 0 : -1;
}

static void ensure_iptables_rule(const char *table, const char *chain, const char *arg1, const char *arg2, const char *arg3, const char *arg4)
{
	char *check_argv[14] = { "iptables", "-t", (char *)table, "-C", (char *)chain, (char *)arg1, (char *)arg2, NULL };
	int idx = 7;
	if (arg3)
		check_argv[idx++] = (char *)arg3;
	if (arg4)
		check_argv[idx++] = (char *)arg4;
	check_argv[idx++] = "-j";
	check_argv[idx++] = strcmp(table, "nat") == 0 ? "MASQUERADE" : "ACCEPT";
	check_argv[idx] = NULL;

	if (run_silent_prog(check_argv) == 0)
		return;

	char *ins_argv[15] = { "iptables", "-t", (char *)table, "-I", (char *)chain, "1", (char *)arg1, (char *)arg2, NULL };
	idx = 8;
	if (arg3)
		ins_argv[idx++] = (char *)arg3;
	if (arg4)
		ins_argv[idx++] = (char *)arg4;
	ins_argv[idx++] = "-j";
	ins_argv[idx++] = strcmp(table, "nat") == 0 ? "MASQUERADE" : "ACCEPT";
	ins_argv[idx] = NULL;

	run_silent_prog(ins_argv);
}

static int start_userspace_wireguard(const char *iface)
{
	mkdir("/var/run/wireguard", 0755);
	setenv("WG_I_PREFER_BUGGY_USERSPACE_TO_POLISHED_KERNEL_IMPLEMENTATION", "1", 1);
	char *argv[] = { "wireguard-go", (char *)iface, NULL };
	if (run_silent_prog(argv) != 0)
		return -1;
	for (int i = 0; i < 20; i++) {
		if (wg_iface_exists(iface))
			return 0;
		usleep(100000);
	}
	return -ETIMEDOUT;
}

static int parse_endpoint_sockaddr(const char *endpoint, wg_peer *peer_wg)
{
	if (!endpoint || !endpoint[0])
		return 0;
	const char *colon = strrchr(endpoint, ':');
	if (!colon)
		return -EINVAL;

	char host[128] = { 0 };
	size_t hlen = (size_t)(colon - endpoint);
	if (hlen == 0 || hlen >= sizeof(host))
		return -EINVAL;
	if (endpoint[0] == '[' && colon > endpoint && *(colon - 1) == ']') {
		memcpy(host, endpoint + 1, hlen - 2);
	} else {
		memcpy(host, endpoint, hlen);
	}

	int port = atoi(colon + 1);
	if (port <= 0 || port > 65535)
		return -EINVAL;

	if (inet_pton(AF_INET, host, &peer_wg->endpoint.addr4.sin_addr) == 1) {
		peer_wg->endpoint.addr4.sin_family = AF_INET;
		peer_wg->endpoint.addr4.sin_port = htons((uint16_t)port);
		return 0;
	}
	if (inet_pton(AF_INET6, host, &peer_wg->endpoint.addr6.sin6_addr) == 1) {
		peer_wg->endpoint.addr6.sin6_family = AF_INET6;
		peer_wg->endpoint.addr6.sin6_port = htons((uint16_t)port);
		return 0;
	}

	struct addrinfo hints = { .ai_socktype = SOCK_DGRAM };
	struct addrinfo *res = NULL;
	if (getaddrinfo(host, colon + 1, &hints, &res) == 0 && res) {
		if (res->ai_family == AF_INET)
			memcpy(&peer_wg->endpoint.addr4, res->ai_addr, sizeof(struct sockaddr_in));
		else if (res->ai_family == AF_INET6)
			memcpy(&peer_wg->endpoint.addr6, res->ai_addr, sizeof(struct sockaddr_in6));
		freeaddrinfo(res);
		return 0;
	}
	return -EINVAL;
}

static int sys_configure_interface(TunnelBackend *b, const InterfaceConfig *cfg, char *mode_out, size_t mode_sz, char *err_out, size_t err_sz)
{
	SystemBackendCtx *ctx = (SystemBackendCtx *)b->ctx;
	pthread_mutex_lock(&ctx->mu);

	const char *iface = cfg->interface[0] ? cfg->interface : "wg0";

	write_sysctl_file("/proc/sys/net/ipv4/ip_forward", "1\n");
	write_sysctl_file("/proc/sys/net/ipv4/conf/all/src_valid_mark", "1\n");

	if (!wg_iface_exists(iface)) {
		/* Create WireGuard device directly via C library wg_add_device() */
		int kret = wg_add_device(iface);
		if (kret == 0 || kret == -EEXIST) {
			strncpy(ctx->mode, "kernel", sizeof(ctx->mode) - 1);
			fprintf(stderr, "[WG-C] created kernel WireGuard interface %s via wg_add_device()\n", iface);
		} else {
			fprintf(stderr, "[WG-C] kernel wireguard unavailable (%d); starting userspace device for %s\n", kret, iface);
			if (start_userspace_wireguard(iface) < 0) {
				snprintf(err_out, err_sz, "failed creating WireGuard interface %s (wg_add_device err=%d)", iface, kret);
				pthread_mutex_unlock(&ctx->mu);
				return -1;
			}
			strncpy(ctx->mode, "userspace", sizeof(ctx->mode) - 1);
		}
	} else if (!ctx->mode[0]) {
		strncpy(ctx->mode, "kernel", sizeof(ctx->mode) - 1);
	}

	if (mode_out && mode_sz > 0) {
		strncpy(mode_out, ctx->mode, mode_sz - 1);
		mode_out[mode_sz - 1] = '\0';
	}

	/* Configure private key and listen_port directly via wg_set_device() */
	wg_device dev;
	memset(&dev, 0, sizeof(dev));
	strncpy(dev.name, iface, IFNAMSIZ - 1);

	if (wg_key_from_base64(dev.private_key, cfg->private_key) < 0) {
		snprintf(err_out, err_sz, "invalid base64 private key for %s", iface);
		pthread_mutex_unlock(&ctx->mu);
		return -1;
	}
	dev.flags = WGDEVICE_HAS_PRIVATE_KEY;
	if (cfg->listen_port > 0) {
		dev.listen_port = (uint16_t)cfg->listen_port;
		dev.flags |= WGDEVICE_HAS_LISTEN_PORT;
	}

	int sret = wg_set_device(&dev);
	if (sret < 0) {
		snprintf(err_out, err_sz, "wg_set_device failed on %s: %s (%d)", iface, strerror(-sret), sret);
		pthread_mutex_unlock(&ctx->mu);
		return -1;
	}

	/* Configure IPv4 address and link state directly via RTNetlink */
	if (cfg->address[0]) {
		int aret = wg_netlink_set_ifaddr4(iface, cfg->address);
		if (aret < 0) {
			snprintf(err_out, err_sz, "wg_netlink_set_ifaddr4 %s on %s failed: %s (%d)",
				 cfg->address, iface, strerror(-aret), aret);
			pthread_mutex_unlock(&ctx->mu);
			return -1;
		}
	}

	int uret = wg_netlink_set_link_up(iface, cfg->mtu > 0 ? cfg->mtu : 1420);
	if (uret < 0) {
		snprintf(err_out, err_sz, "wg_netlink_set_link_up on %s failed: %s (%d)",
			 iface, strerror(-uret), uret);
		pthread_mutex_unlock(&ctx->mu);
		return -1;
	}

	ensure_iptables_rule("filter", "FORWARD", "-i", iface, NULL, NULL);
	ensure_iptables_rule("filter", "FORWARD", "-o", iface, NULL, NULL);
	if (cfg->masquerade) {
		ensure_iptables_rule("nat", "POSTROUTING", "-o", iface, NULL, NULL);
	}

	pthread_mutex_unlock(&ctx->mu);
	return 0;
}

static int sys_apply_peer(TunnelBackend *b, const char *iface, const PeerConfig *peer, char *err_out, size_t err_sz)
{
	SystemBackendCtx *ctx = (SystemBackendCtx *)b->ctx;
	pthread_mutex_lock(&ctx->mu);

	wg_device dev;
	wg_peer peer_wg;
	memset(&dev, 0, sizeof(dev));
	memset(&peer_wg, 0, sizeof(peer_wg));

	strncpy(dev.name, iface, IFNAMSIZ - 1);
	if (wg_key_from_base64(peer_wg.public_key, peer->public_key) < 0) {
		snprintf(err_out, err_sz, "invalid peer public_key %s", peer->public_key);
		pthread_mutex_unlock(&ctx->mu);
		return -1;
	}
	peer_wg.flags = WGPEER_HAS_PUBLIC_KEY | WGPEER_REPLACE_ALLOWEDIPS;

	if (peer->preshared_key[0]) {
		if (wg_key_from_base64(peer_wg.preshared_key, peer->preshared_key) < 0) {
			snprintf(err_out, err_sz, "invalid preshared_key");
			pthread_mutex_unlock(&ctx->mu);
			return -1;
		}
		peer_wg.flags |= WGPEER_HAS_PRESHARED_KEY;
	}

	if (peer->endpoint[0]) {
		if (parse_endpoint_sockaddr(peer->endpoint, &peer_wg) < 0) {
			snprintf(err_out, err_sz, "invalid endpoint %s", peer->endpoint);
			pthread_mutex_unlock(&ctx->mu);
			return -1;
		}
	}

	peer_wg.persistent_keepalive_interval = (uint16_t)(peer->persistent_keepalive > 0 ? peer->persistent_keepalive : 25);
	peer_wg.flags |= WGPEER_HAS_PERSISTENT_KEEPALIVE_INTERVAL;

	for (size_t i = 0; i < peer->allowed_ips_count; i++) {
		char tmp[64];
		strncpy(tmp, peer->allowed_ips[i], sizeof(tmp) - 1);
		tmp[sizeof(tmp) - 1] = '\0';
		char *slash = strchr(tmp, '/');
		int prefix = 32;
		if (slash) {
			*slash = '\0';
			prefix = atoi(slash + 1);
		}
		wg_allowedip *aip = calloc(1, sizeof(*aip));
		if (!aip)
			continue;
		aip->cidr = (uint8_t)prefix;
		if (inet_pton(AF_INET, tmp, &aip->ip4) == 1) {
			aip->family = AF_INET;
		} else if (inet_pton(AF_INET6, tmp, &aip->ip6) == 1) {
			aip->family = AF_INET6;
		} else {
			free(aip);
			continue;
		}
		if (!peer_wg.first_allowedip)
			peer_wg.first_allowedip = aip;
		else
			peer_wg.last_allowedip->next_allowedip = aip;
		peer_wg.last_allowedip = aip;
	}

	dev.first_peer = &peer_wg;
	dev.last_peer = &peer_wg;

	/* Apply peer directly using the WireGuard C library wg_set_device() */
	int ret = wg_set_device(&dev);

	for (wg_allowedip *aip = peer_wg.first_allowedip, *next = aip ? aip->next_allowedip : NULL;
	     aip; aip = next, next = aip ? aip->next_allowedip : NULL) {
		free(aip);
	}

	if (ret < 0) {
		snprintf(err_out, err_sz, "wg_set_device peer %s failed: %s (%d)", peer->public_key, strerror(-ret), ret);
		pthread_mutex_unlock(&ctx->mu);
		return -1;
	}

	/* Program kernel L3 routes via RTNetlink for all allowed_ips and routes */
	for (size_t i = 0; i < peer->allowed_ips_count; i++) {
		char norm[MAX_CIDR_LEN];
		if (wg_tunnel_normalize_cidr(peer->allowed_ips[i], norm, sizeof(norm)) == 0)
			wg_netlink_add_route4(iface, norm, NULL);
	}
	for (size_t i = 0; i < peer->routes_count; i++) {
		char norm[MAX_CIDR_LEN];
		if (wg_tunnel_normalize_cidr(peer->routes[i], norm, sizeof(norm)) == 0)
			wg_netlink_add_route4(iface, norm, NULL);
	}

	pthread_mutex_unlock(&ctx->mu);
	return 0;
}

static int sys_remove_peer(TunnelBackend *b, const char *iface, const char *public_key, const char routes[][MAX_CIDR_LEN], size_t routes_count, char *err_out, size_t err_sz)
{
	SystemBackendCtx *ctx = (SystemBackendCtx *)b->ctx;
	pthread_mutex_lock(&ctx->mu);

	wg_device dev;
	wg_peer peer_wg;
	memset(&dev, 0, sizeof(dev));
	memset(&peer_wg, 0, sizeof(peer_wg));

	strncpy(dev.name, iface, IFNAMSIZ - 1);
	if (wg_key_from_base64(peer_wg.public_key, public_key) < 0) {
		snprintf(err_out, err_sz, "invalid public_key %s", public_key);
		pthread_mutex_unlock(&ctx->mu);
		return -1;
	}
	peer_wg.flags = WGPEER_HAS_PUBLIC_KEY | WGPEER_REMOVE_ME;
	dev.first_peer = &peer_wg;
	dev.last_peer = &peer_wg;

	/* Remove peer directly via WireGuard C library wg_set_device() */
	int ret = wg_set_device(&dev);
	if (ret < 0) {
		snprintf(err_out, err_sz, "wg_set_device remove peer %s failed: %s (%d)", public_key, strerror(-ret), ret);
		pthread_mutex_unlock(&ctx->mu);
		return -1;
	}

	for (size_t i = 0; i < routes_count; i++) {
		char norm[MAX_CIDR_LEN];
		if (wg_tunnel_normalize_cidr(routes[i], norm, sizeof(norm)) == 0)
			wg_netlink_del_route4(iface, norm);
	}

	pthread_mutex_unlock(&ctx->mu);
	return 0;
}

static int sys_add_route(TunnelBackend *b, const char *iface, const char *cidr, const char *gateway, char *err_out, size_t err_sz)
{
	SystemBackendCtx *ctx = (SystemBackendCtx *)b->ctx;
	pthread_mutex_lock(&ctx->mu);

	char norm[MAX_CIDR_LEN];
	if (wg_tunnel_normalize_cidr(cidr, norm, sizeof(norm)) < 0) {
		snprintf(err_out, err_sz, "invalid CIDR %s", cidr);
		pthread_mutex_unlock(&ctx->mu);
		return -1;
	}

	int ret = wg_netlink_add_route4(iface, norm, gateway);
	if (ret < 0) {
		snprintf(err_out, err_sz, "wg_netlink_add_route4 %s dev %s failed: %s (%d)", norm, iface, strerror(-ret), ret);
		pthread_mutex_unlock(&ctx->mu);
		return -1;
	}

	pthread_mutex_unlock(&ctx->mu);
	return 0;
}

static int sys_remove_route(TunnelBackend *b, const char *iface, const char *cidr, char *err_out, size_t err_sz)
{
	SystemBackendCtx *ctx = (SystemBackendCtx *)b->ctx;
	pthread_mutex_lock(&ctx->mu);

	char norm[MAX_CIDR_LEN];
	if (wg_tunnel_normalize_cidr(cidr, norm, sizeof(norm)) < 0) {
		snprintf(err_out, err_sz, "invalid CIDR %s", cidr);
		pthread_mutex_unlock(&ctx->mu);
		return -1;
	}

	int ret = wg_netlink_del_route4(iface, norm);
	if (ret < 0) {
		snprintf(err_out, err_sz, "wg_netlink_del_route4 %s dev %s failed: %s (%d)", norm, iface, strerror(-ret), ret);
		pthread_mutex_unlock(&ctx->mu);
		return -1;
	}

	pthread_mutex_unlock(&ctx->mu);
	return 0;
}

static int sys_list_routes(TunnelBackend *b, const char *iface, char ***routes_out, size_t *count_out, char *err_out, size_t err_sz)
{
	(void)b;
	int ret = wg_netlink_list_routes4(iface, routes_out, count_out);
	if (ret < 0) {
		snprintf(err_out, err_sz, "wg_netlink_list_routes4(%s) failed: %s (%d)", iface, strerror(-ret), ret);
		return -1;
	}
	return 0;
}

static int sys_peer_stats(TunnelBackend *b, const char *iface, PeerRuntimeStats *stats_out, size_t max_stats, size_t *count_out, char *err_out, size_t err_sz)
{
	(void)b;
	*count_out = 0;

	wg_device *dev = NULL;
	int ret = wg_get_device(&dev, iface);
	if (ret < 0 || !dev) {
		snprintf(err_out, err_sz, "wg_get_device(%s) failed: %s (%d)", iface, strerror(-ret), ret);
		return -1;
	}

	size_t idx = 0;
	wg_peer *p;
	wg_for_each_peer(dev, p) {
		if (idx >= max_stats)
			break;
		if (!(p->flags & WGPEER_HAS_PUBLIC_KEY))
			continue;

		PeerRuntimeStats *st = &stats_out[idx++];
		memset(st, 0, sizeof(*st));
		st->has_stats = true;

		wg_key_b64_string pub_b64;
		wg_key_to_base64(pub_b64, p->public_key);
		strncpy(st->public_key, pub_b64, sizeof(st->public_key) - 1);

		if (p->endpoint.addr.sa_family == AF_INET) {
			char ipbuf[INET_ADDRSTRLEN];
			if (inet_ntop(AF_INET, &p->endpoint.addr4.sin_addr, ipbuf, sizeof(ipbuf)))
				snprintf(st->endpoint, sizeof(st->endpoint), "%s:%u", ipbuf, ntohs(p->endpoint.addr4.sin_port));
		} else if (p->endpoint.addr.sa_family == AF_INET6) {
			char ipbuf[INET6_ADDRSTRLEN];
			if (inet_ntop(AF_INET6, &p->endpoint.addr6.sin6_addr, ipbuf, sizeof(ipbuf)))
				snprintf(st->endpoint, sizeof(st->endpoint), "[%s]:%u", ipbuf, ntohs(p->endpoint.addr6.sin6_port));
		}

		st->allowed_ips[0] = '\0';
		wg_allowedip *aip;
		wg_for_each_allowedip(p, aip) {
			char ipbuf[INET6_ADDRSTRLEN] = { 0 };
			if (aip->family == AF_INET)
				inet_ntop(AF_INET, &aip->ip4, ipbuf, sizeof(ipbuf));
			else if (aip->family == AF_INET6)
				inet_ntop(AF_INET6, &aip->ip6, ipbuf, sizeof(ipbuf));
			if (ipbuf[0]) {
				char entry[80];
				snprintf(entry, sizeof(entry), "%s%s/%u", st->allowed_ips[0] ? "," : "", ipbuf, aip->cidr);
				strncat(st->allowed_ips, entry, sizeof(st->allowed_ips) - strlen(st->allowed_ips) - 1);
			}
		}

		st->latest_handshake_unix = p->last_handshake_time.tv_sec;
		if (st->latest_handshake_unix > 0) {
			int64_t ago = (int64_t)time(NULL) - st->latest_handshake_unix;
			if (ago < 0)
				ago = 0;
			snprintf(st->latest_handshake_ago, sizeof(st->latest_handshake_ago), "%llds", (long long)ago);
		}
		st->receive_bytes = (int64_t)p->rx_bytes;
		st->transmit_bytes = (int64_t)p->tx_bytes;
		st->persistent_keepalive = p->persistent_keepalive_interval;
	}

	wg_free_device(dev);
	*count_out = idx;
	return 0;
}

static void sys_destroy(TunnelBackend *b)
{
	if (!b)
		return;
	SystemBackendCtx *ctx = (SystemBackendCtx *)b->ctx;
	if (ctx) {
		pthread_mutex_destroy(&ctx->mu);
		free(ctx);
	}
	free(b);
}

TunnelBackend *wg_tunnel_new_system_backend(void)
{
	TunnelBackend *b = calloc(1, sizeof(*b));
	SystemBackendCtx *ctx = calloc(1, sizeof(*ctx));
	if (!b || !ctx) {
		free(b);
		free(ctx);
		return NULL;
	}
	pthread_mutex_init(&ctx->mu, NULL);
	b->ctx = ctx;
	b->configure_interface = sys_configure_interface;
	b->apply_peer = sys_apply_peer;
	b->remove_peer = sys_remove_peer;
	b->add_route = sys_add_route;
	b->remove_route = sys_remove_route;
	b->list_routes = sys_list_routes;
	b->peer_stats = sys_peer_stats;
	b->destroy = sys_destroy;
	return b;
}

/* ============================================================================
 * MemoryBackend: In-Memory Mock Backend for Unit Testing & WG_MOCK=true
 * ============================================================================ */

typedef struct {
	pthread_mutex_t mu;
	InterfaceConfig iface;
	PeerConfig peers[MAX_PEERS];
	size_t peers_count;
	char route_keys[MAX_ROUTES][MAX_CIDR_LEN];
	char route_vals[MAX_ROUTES][160];
	size_t routes_count;
} MemoryBackendCtx;

static void mem_put_route(MemoryBackendCtx *ctx, const char *norm_cidr, const char *val)
{
	for (size_t i = 0; i < ctx->routes_count; i++) {
		if (strcmp(ctx->route_keys[i], norm_cidr) == 0) {
			strncpy(ctx->route_vals[i], val, sizeof(ctx->route_vals[i]) - 1);
			return;
		}
	}
	if (ctx->routes_count < MAX_ROUTES) {
		strncpy(ctx->route_keys[ctx->routes_count], norm_cidr, MAX_CIDR_LEN - 1);
		strncpy(ctx->route_vals[ctx->routes_count], val, sizeof(ctx->route_vals[0]) - 1);
		ctx->routes_count++;
	}
}

static void mem_del_route(MemoryBackendCtx *ctx, const char *norm_cidr)
{
	for (size_t i = 0; i < ctx->routes_count; i++) {
		if (strcmp(ctx->route_keys[i], norm_cidr) == 0) {
			for (size_t j = i; j + 1 < ctx->routes_count; j++) {
				memcpy(ctx->route_keys[j], ctx->route_keys[j + 1], MAX_CIDR_LEN);
				memcpy(ctx->route_vals[j], ctx->route_vals[j + 1], sizeof(ctx->route_vals[0]));
			}
			ctx->routes_count--;
			return;
		}
	}
}

static int mem_configure_interface(TunnelBackend *b, const InterfaceConfig *cfg, char *mode_out, size_t mode_sz, char *err_out, size_t err_sz)
{
	(void)err_out;
	(void)err_sz;
	MemoryBackendCtx *ctx = (MemoryBackendCtx *)b->ctx;
	pthread_mutex_lock(&ctx->mu);
	ctx->iface = *cfg;
	if (mode_out && mode_sz > 0) {
		strncpy(mode_out, "mock", mode_sz - 1);
		mode_out[mode_sz - 1] = '\0';
	}
	pthread_mutex_unlock(&ctx->mu);
	return 0;
}

static int mem_apply_peer(TunnelBackend *b, const char *iface, const PeerConfig *peer, char *err_out, size_t err_sz)
{
	(void)err_out;
	(void)err_sz;
	MemoryBackendCtx *ctx = (MemoryBackendCtx *)b->ctx;
	pthread_mutex_lock(&ctx->mu);

	bool found = false;
	for (size_t i = 0; i < ctx->peers_count; i++) {
		if (strcmp(ctx->peers[i].public_key, peer->public_key) == 0) {
			ctx->peers[i] = *peer;
			found = true;
			break;
		}
	}
	if (!found && ctx->peers_count < MAX_PEERS)
		ctx->peers[ctx->peers_count++] = *peer;

	for (size_t i = 0; i < peer->allowed_ips_count; i++) {
		char norm[MAX_CIDR_LEN];
		if (wg_tunnel_normalize_cidr(peer->allowed_ips[i], norm, sizeof(norm)) == 0) {
			char val[160];
			snprintf(val, sizeof(val), "%s dev %s", norm, iface);
			mem_put_route(ctx, norm, val);
		}
	}
	for (size_t i = 0; i < peer->routes_count; i++) {
		char norm[MAX_CIDR_LEN];
		if (wg_tunnel_normalize_cidr(peer->routes[i], norm, sizeof(norm)) == 0) {
			char val[160];
			snprintf(val, sizeof(val), "%s dev %s", norm, iface);
			mem_put_route(ctx, norm, val);
		}
	}

	pthread_mutex_unlock(&ctx->mu);
	return 0;
}

static int mem_remove_peer(TunnelBackend *b, const char *iface, const char *public_key, const char routes[][MAX_CIDR_LEN], size_t routes_count, char *err_out, size_t err_sz)
{
	(void)iface;
	(void)err_out;
	(void)err_sz;
	MemoryBackendCtx *ctx = (MemoryBackendCtx *)b->ctx;
	pthread_mutex_lock(&ctx->mu);

	for (size_t i = 0; i < ctx->peers_count; i++) {
		if (strcmp(ctx->peers[i].public_key, public_key) == 0) {
			for (size_t j = i; j + 1 < ctx->peers_count; j++)
				ctx->peers[j] = ctx->peers[j + 1];
			ctx->peers_count--;
			break;
		}
	}
	for (size_t i = 0; i < routes_count; i++) {
		char norm[MAX_CIDR_LEN];
		if (wg_tunnel_normalize_cidr(routes[i], norm, sizeof(norm)) == 0)
			mem_del_route(ctx, norm);
	}

	pthread_mutex_unlock(&ctx->mu);
	return 0;
}

static int mem_add_route(TunnelBackend *b, const char *iface, const char *cidr, const char *gateway, char *err_out, size_t err_sz)
{
	MemoryBackendCtx *ctx = (MemoryBackendCtx *)b->ctx;
	pthread_mutex_lock(&ctx->mu);

	char norm[MAX_CIDR_LEN];
	if (wg_tunnel_normalize_cidr(cidr, norm, sizeof(norm)) < 0) {
		snprintf(err_out, err_sz, "invalid CIDR %s", cidr);
		pthread_mutex_unlock(&ctx->mu);
		return -1;
	}
	char val[160];
	if (gateway && gateway[0])
		snprintf(val, sizeof(val), "%s via %s dev %s", norm, gateway, iface);
	else
		snprintf(val, sizeof(val), "%s dev %s", norm, iface);
	mem_put_route(ctx, norm, val);

	pthread_mutex_unlock(&ctx->mu);
	return 0;
}

static int mem_remove_route(TunnelBackend *b, const char *iface, const char *cidr, char *err_out, size_t err_sz)
{
	(void)iface;
	MemoryBackendCtx *ctx = (MemoryBackendCtx *)b->ctx;
	pthread_mutex_lock(&ctx->mu);

	char norm[MAX_CIDR_LEN];
	if (wg_tunnel_normalize_cidr(cidr, norm, sizeof(norm)) < 0) {
		snprintf(err_out, err_sz, "invalid CIDR %s", cidr);
		pthread_mutex_unlock(&ctx->mu);
		return -1;
	}
	mem_del_route(ctx, norm);

	pthread_mutex_unlock(&ctx->mu);
	return 0;
}

static int mem_list_routes(TunnelBackend *b, const char *iface, char ***routes_out, size_t *count_out, char *err_out, size_t err_sz)
{
	(void)iface;
	(void)err_out;
	(void)err_sz;
	MemoryBackendCtx *ctx = (MemoryBackendCtx *)b->ctx;
	pthread_mutex_lock(&ctx->mu);

	char **list = NULL;
	if (ctx->routes_count > 0) {
		list = calloc(ctx->routes_count, sizeof(char *));
		for (size_t i = 0; i < ctx->routes_count; i++)
			list[i] = strdup(ctx->route_vals[i]);
	}
	*routes_out = list;
	*count_out = ctx->routes_count;

	pthread_mutex_unlock(&ctx->mu);
	return 0;
}

static int mem_peer_stats(TunnelBackend *b, const char *iface, PeerRuntimeStats *stats_out, size_t max_stats, size_t *count_out, char *err_out, size_t err_sz)
{
	(void)iface;
	(void)err_out;
	(void)err_sz;
	MemoryBackendCtx *ctx = (MemoryBackendCtx *)b->ctx;
	pthread_mutex_lock(&ctx->mu);

	size_t n = ctx->peers_count < max_stats ? ctx->peers_count : max_stats;
	for (size_t i = 0; i < n; i++) {
		PeerRuntimeStats *st = &stats_out[i];
		memset(st, 0, sizeof(*st));
		st->has_stats = true;
		strncpy(st->public_key, ctx->peers[i].public_key, sizeof(st->public_key) - 1);
		strncpy(st->endpoint, ctx->peers[i].endpoint, sizeof(st->endpoint) - 1);
		st->allowed_ips[0] = '\0';
		for (size_t j = 0; j < ctx->peers[i].allowed_ips_count; j++) {
			if (j > 0)
				strncat(st->allowed_ips, ",", sizeof(st->allowed_ips) - strlen(st->allowed_ips) - 1);
			strncat(st->allowed_ips, ctx->peers[i].allowed_ips[j], sizeof(st->allowed_ips) - strlen(st->allowed_ips) - 1);
		}
		st->latest_handshake_unix = (int64_t)time(NULL);
		strncpy(st->latest_handshake_ago, "0s", sizeof(st->latest_handshake_ago) - 1);
		st->persistent_keepalive = ctx->peers[i].persistent_keepalive;
	}
	*count_out = n;

	pthread_mutex_unlock(&ctx->mu);
	return 0;
}

static void mem_destroy(TunnelBackend *b)
{
	if (!b)
		return;
	MemoryBackendCtx *ctx = (MemoryBackendCtx *)b->ctx;
	if (ctx) {
		pthread_mutex_destroy(&ctx->mu);
		free(ctx);
	}
	free(b);
}

TunnelBackend *wg_tunnel_new_memory_backend(void)
{
	TunnelBackend *b = calloc(1, sizeof(*b));
	MemoryBackendCtx *ctx = calloc(1, sizeof(*ctx));
	if (!b || !ctx) {
		free(b);
		free(ctx);
		return NULL;
	}
	pthread_mutex_init(&ctx->mu, NULL);
	b->ctx = ctx;
	b->configure_interface = mem_configure_interface;
	b->apply_peer = mem_apply_peer;
	b->remove_peer = mem_remove_peer;
	b->add_route = mem_add_route;
	b->remove_route = mem_remove_route;
	b->list_routes = mem_list_routes;
	b->peer_stats = mem_peer_stats;
	b->destroy = mem_destroy;
	return b;
}

/* ============================================================================
 * TunnelManager Implementation
 * ============================================================================ */

static const char *env_or_default(const char *key, const char *fallback)
{
	const char *v = getenv(key);
	return (v && v[0]) ? v : fallback;
}

int wg_tunnel_manager_init(TunnelManager *mgr, TunnelBackend *backend, const InterfaceConfig *initial_cfg, char *err_out, size_t err_sz)
{
	memset(mgr, 0, sizeof(*mgr));
	pthread_rwlock_init(&mgr->mu, NULL);
	mgr->backend = backend;
	mgr->cfg = *initial_cfg;

	if (!mgr->cfg.interface[0])
		strncpy(mgr->cfg.interface, "wg0", IFNAMSIZ - 1);
	if (mgr->cfg.listen_port <= 0)
		mgr->cfg.listen_port = 51820;
	if (mgr->cfg.mtu <= 0)
		mgr->cfg.mtu = 1420;

	if (!mgr->cfg.private_key[0]) {
		if (wg_tunnel_generate_keypair(mgr->cfg.private_key, mgr->cfg.public_key) < 0) {
			snprintf(err_out, err_sz, "failed generating WireGuard keypair");
			return -1;
		}
	} else {
		if (wg_tunnel_derive_pubkey(mgr->cfg.private_key, mgr->cfg.public_key) < 0) {
			snprintf(err_out, err_sz, "invalid WireGuard private key");
			return -1;
		}
	}

	if (mgr->cfg.address[0]) {
		if (wg_tunnel_validate_ifaddr(mgr->cfg.address, NULL, NULL, NULL) < 0) {
			snprintf(err_out, err_sz, "invalid interface address %s", mgr->cfg.address);
			return -1;
		}
	}

	if (backend->configure_interface(backend, &mgr->cfg, mgr->cfg.mode, sizeof(mgr->cfg.mode), err_out, err_sz) < 0)
		return -1;

	strncpy(mgr->service_name, env_or_default("SERVICE_NAME", "wg-tunnel"), sizeof(mgr->service_name) - 1);
	strncpy(mgr->cluster_name, env_or_default("CLUSTER_NAME", "k8s-main"), sizeof(mgr->cluster_name) - 1);
	strncpy(mgr->node_name, env_or_default("NODE_NAME", ""), sizeof(mgr->node_name) - 1);
	strncpy(mgr->role, env_or_default("WG_ROLE", "hub"), sizeof(mgr->role) - 1);

	return 0;
}

void wg_tunnel_manager_destroy(TunnelManager *mgr)
{
	if (!mgr)
		return;
	pthread_rwlock_destroy(&mgr->mu);
}

static bool is_ip_used_locked(const TunnelManager *mgr, const char *cand_ip, const char *self_ip)
{
	if (strcmp(cand_ip, self_ip) == 0)
		return true;
	char cand_cidr[MAX_CIDR_LEN];
	snprintf(cand_cidr, sizeof(cand_cidr), "%s/32", cand_ip);
	for (size_t i = 0; i < mgr->peers_count; i++) {
		if (strcmp(mgr->peers[i].tunnel_ip, cand_ip) == 0)
			return true;
		for (size_t j = 0; j < mgr->peers[i].allowed_ips_count; j++) {
			if (strcmp(mgr->peers[i].allowed_ips[j], cand_cidr) == 0)
				return true;
		}
	}
	return false;
}

static int allocate_tunnel_ip_locked(const TunnelManager *mgr, char *ip_out, size_t ip_sz, int *mask_out)
{
	struct in_addr self_ip, net_ip;
	int ones = 0;
	if (wg_tunnel_validate_ifaddr(mgr->cfg.address, &self_ip, &net_ip, &ones) < 0)
		return -1;
	if (ones >= 31 || ones <= 0)
		return -1;

	char self_str[INET_ADDRSTRLEN];
	inet_ntop(AF_INET, &self_ip, self_str, sizeof(self_str));

	uint32_t base = ntohl(net_ip.s_addr);
	uint32_t host_count = 1u << (32 - ones);
	for (uint32_t offset = 2; offset < host_count - 1; offset++) {
		struct in_addr cand;
		cand.s_addr = htonl(base + offset);
		char cand_str[INET_ADDRSTRLEN];
		inet_ntop(AF_INET, &cand, cand_str, sizeof(cand_str));
		if (!is_ip_used_locked(mgr, cand_str, self_str)) {
			strncpy(ip_out, cand_str, ip_sz - 1);
			ip_out[ip_sz - 1] = '\0';
			*mask_out = ones;
			return 0;
		}
	}
	return -1;
}

static int add_unique_cidr(char list[][MAX_CIDR_LEN], size_t *count, const char *raw)
{
	char norm[MAX_CIDR_LEN];
	if (wg_tunnel_normalize_cidr(raw, norm, sizeof(norm)) < 0)
		return -1;
	for (size_t i = 0; i < *count; i++) {
		if (strcmp(list[i], norm) == 0)
			return 0;
	}
	if (*count >= MAX_CIDRS)
		return -1;
	strncpy(list[*count], norm, MAX_CIDR_LEN - 1);
	list[*count][MAX_CIDR_LEN - 1] = '\0';
	(*count)++;
	return 0;
}

int wg_tunnel_upsert_peer(TunnelManager *mgr, const PeerConfig *in_peer, PeerConfig *applied_out, char *assigned_cidr_out, size_t cidr_sz, char *err_out, size_t err_sz)
{
	pthread_rwlock_wrlock(&mgr->mu);

	PeerConfig peer = *in_peer;
	trim_whitespace(peer.public_key);
	if (wg_tunnel_validate_pubkey(peer.public_key) < 0) {
		snprintf(err_out, err_sz, "invalid base64 public_key");
		pthread_rwlock_unlock(&mgr->mu);
		return -1;
	}

	if (assigned_cidr_out && cidr_sz > 0)
		assigned_cidr_out[0] = '\0';

	for (size_t i = 0; i < mgr->peers_count; i++) {
		if (strcmp(mgr->peers[i].public_key, peer.public_key) == 0 && !peer.tunnel_ip[0]) {
			strncpy(peer.tunnel_ip, mgr->peers[i].tunnel_ip, sizeof(peer.tunnel_ip) - 1);
			break;
		}
	}

	if (!peer.tunnel_ip[0] && mgr->cfg.address[0]) {
		char alloc_ip[INET_ADDRSTRLEN];
		int mask_len = 24;
		if (allocate_tunnel_ip_locked(mgr, alloc_ip, sizeof(alloc_ip), &mask_len) == 0) {
			strncpy(peer.tunnel_ip, alloc_ip, sizeof(peer.tunnel_ip) - 1);
			if (assigned_cidr_out && cidr_sz > 0)
				snprintf(assigned_cidr_out, cidr_sz, "%s/%d", alloc_ip, mask_len);
		}
	} else if (peer.tunnel_ip[0]) {
		char *slash = strchr(peer.tunnel_ip, '/');
		if (slash) {
			struct in_addr ip4;
			int ones = 24;
			if (wg_tunnel_validate_ifaddr(peer.tunnel_ip, &ip4, NULL, &ones) < 0) {
				snprintf(err_out, err_sz, "invalid tunnel_ip %s", peer.tunnel_ip);
				pthread_rwlock_unlock(&mgr->mu);
				return -1;
			}
			inet_ntop(AF_INET, &ip4, peer.tunnel_ip, sizeof(peer.tunnel_ip));
			if (assigned_cidr_out && cidr_sz > 0)
				snprintf(assigned_cidr_out, cidr_sz, "%s/%d", peer.tunnel_ip, ones);
		} else {
			struct in_addr ip4;
			if (inet_pton(AF_INET, peer.tunnel_ip, &ip4) != 1) {
				snprintf(err_out, err_sz, "invalid tunnel_ip %s", peer.tunnel_ip);
				pthread_rwlock_unlock(&mgr->mu);
				return -1;
			}
			inet_ntop(AF_INET, &ip4, peer.tunnel_ip, sizeof(peer.tunnel_ip));
			int mask_len = 24;
			wg_tunnel_validate_ifaddr(mgr->cfg.address, NULL, NULL, &mask_len);
			if (assigned_cidr_out && cidr_sz > 0)
				snprintf(assigned_cidr_out, cidr_sz, "%s/%d", peer.tunnel_ip, mask_len);
		}
	}

	char norm_allowed[MAX_CIDRS][MAX_CIDR_LEN];
	size_t norm_count = 0;

	if (peer.tunnel_ip[0]) {
		char tip_cidr[MAX_CIDR_LEN];
		snprintf(tip_cidr, sizeof(tip_cidr), "%s/32", peer.tunnel_ip);
		if (add_unique_cidr(norm_allowed, &norm_count, tip_cidr) < 0) {
			snprintf(err_out, err_sz, "invalid tunnel_ip %s", peer.tunnel_ip);
			pthread_rwlock_unlock(&mgr->mu);
			return -1;
		}
	}

	for (size_t i = 0; i < peer.allowed_ips_count; i++) {
		if (!peer.allowed_ips[i][0])
			continue;
		if (add_unique_cidr(norm_allowed, &norm_count, peer.allowed_ips[i]) < 0) {
			snprintf(err_out, err_sz, "invalid allowed_ip %s", peer.allowed_ips[i]);
			pthread_rwlock_unlock(&mgr->mu);
			return -1;
		}
	}

	for (size_t i = 0; i < peer.routes_count; i++) {
		if (!peer.routes[i][0])
			continue;
		if (add_unique_cidr(norm_allowed, &norm_count, peer.routes[i]) < 0) {
			snprintf(err_out, err_sz, "invalid route %s", peer.routes[i]);
			pthread_rwlock_unlock(&mgr->mu);
			return -1;
		}
	}

	if (norm_count == 0) {
		snprintf(err_out, err_sz, "at least one allowed_ip, route, or tunnel_ip is required");
		pthread_rwlock_unlock(&mgr->mu);
		return -1;
	}

	memcpy(peer.allowed_ips, norm_allowed, sizeof(norm_allowed));
	peer.allowed_ips_count = norm_count;
	if (peer.persistent_keepalive <= 0)
		peer.persistent_keepalive = 25;
	iso8601_now(peer.updated_at);

	if (mgr->backend->apply_peer(mgr->backend, mgr->cfg.interface, &peer, err_out, err_sz) < 0) {
		pthread_rwlock_unlock(&mgr->mu);
		return -1;
	}

	bool updated = false;
	for (size_t i = 0; i < mgr->peers_count; i++) {
		if (strcmp(mgr->peers[i].public_key, peer.public_key) == 0) {
			mgr->peers[i] = peer;
			updated = true;
			break;
		}
	}
	if (!updated && mgr->peers_count < MAX_PEERS)
		mgr->peers[mgr->peers_count++] = peer;

	fprintf(stderr, "[WG-C] configured peer name=\"%s\" cluster=\"%s\" pubkey=%s endpoint=\"%s\" tunnel_ip=\"%s\"\n",
		peer.name, peer.cluster, peer.public_key, peer.endpoint, peer.tunnel_ip);

	if (applied_out)
		*applied_out = peer;

	pthread_rwlock_unlock(&mgr->mu);
	return 0;
}

int wg_tunnel_remove_peer(TunnelManager *mgr, const char *public_key, const char *name, PeerConfig *removed_out, char *err_out, size_t err_sz)
{
	pthread_rwlock_wrlock(&mgr->mu);

	int target_idx = -1;
	if (public_key && public_key[0]) {
		for (size_t i = 0; i < mgr->peers_count; i++) {
			if (strcmp(mgr->peers[i].public_key, public_key) == 0) {
				target_idx = (int)i;
				break;
			}
		}
	} else if (name && name[0]) {
		for (size_t i = 0; i < mgr->peers_count; i++) {
			if (strcmp(mgr->peers[i].name, name) == 0 || strcmp(mgr->peers[i].cluster, name) == 0) {
				target_idx = (int)i;
				break;
			}
		}
	} else {
		snprintf(err_out, err_sz, "public_key or name is required");
		pthread_rwlock_unlock(&mgr->mu);
		return -1;
	}

	if (target_idx < 0) {
		snprintf(err_out, err_sz, "peer not found");
		pthread_rwlock_unlock(&mgr->mu);
		return -1;
	}

	PeerConfig peer = mgr->peers[target_idx];
	char routes[MAX_CIDRS * 2][MAX_CIDR_LEN];
	size_t rcount = 0;
	for (size_t i = 0; i < peer.allowed_ips_count && rcount < MAX_CIDRS * 2; i++)
		strncpy(routes[rcount++], peer.allowed_ips[i], MAX_CIDR_LEN - 1);
	for (size_t i = 0; i < peer.routes_count && rcount < MAX_CIDRS * 2; i++)
		strncpy(routes[rcount++], peer.routes[i], MAX_CIDR_LEN - 1);

	if (mgr->backend->remove_peer(mgr->backend, mgr->cfg.interface, peer.public_key, routes, rcount, err_out, err_sz) < 0) {
		pthread_rwlock_unlock(&mgr->mu);
		return -1;
	}

	for (size_t i = (size_t)target_idx; i + 1 < mgr->peers_count; i++)
		mgr->peers[i] = mgr->peers[i + 1];
	mgr->peers_count--;

	if (removed_out)
		*removed_out = peer;

	pthread_rwlock_unlock(&mgr->mu);
	return 0;
}

int wg_tunnel_reconfigure(TunnelManager *mgr, const ConfigureRequest *req, char *err_out, size_t err_sz)
{
	pthread_rwlock_wrlock(&mgr->mu);
	InterfaceConfig next = mgr->cfg;

	if (req->interface[0])
		strncpy(next.interface, req->interface, IFNAMSIZ - 1);
	if (req->address[0]) {
		if (wg_tunnel_validate_ifaddr(req->address, NULL, NULL, NULL) < 0) {
			snprintf(err_out, err_sz, "invalid interface address %s", req->address);
			pthread_rwlock_unlock(&mgr->mu);
			return -1;
		}
		strncpy(next.address, req->address, sizeof(next.address) - 1);
	}
	if (req->listen_port > 0)
		next.listen_port = req->listen_port;
	if (req->mtu > 0)
		next.mtu = req->mtu;
	if (req->private_key[0]) {
		if (wg_tunnel_derive_pubkey(req->private_key, next.public_key) < 0) {
			snprintf(err_out, err_sz, "invalid private_key");
			pthread_rwlock_unlock(&mgr->mu);
			return -1;
		}
		strncpy(next.private_key, req->private_key, sizeof(next.private_key) - 1);
	}
	if (req->has_local_cidrs) {
		next.local_cidrs_count = 0;
		for (size_t i = 0; i < req->local_cidrs_count; i++) {
			char norm[MAX_CIDR_LEN];
			if (wg_tunnel_normalize_cidr(req->local_cidrs[i], norm, sizeof(norm)) < 0) {
				snprintf(err_out, err_sz, "invalid local_cidr %s", req->local_cidrs[i]);
				pthread_rwlock_unlock(&mgr->mu);
				return -1;
			}
			strncpy(next.local_cidrs[next.local_cidrs_count++], norm, MAX_CIDR_LEN - 1);
		}
	}
	if (req->has_masquerade)
		next.masquerade = req->masquerade;

	if (mgr->backend->configure_interface(mgr->backend, &next, next.mode, sizeof(next.mode), err_out, err_sz) < 0) {
		pthread_rwlock_unlock(&mgr->mu);
		return -1;
	}
	mgr->cfg = next;
	pthread_rwlock_unlock(&mgr->mu);

	for (size_t i = 0; i < req->routes_count; i++) {
		if (mgr->backend->add_route(mgr->backend, next.interface, req->routes[i], "", err_out, err_sz) < 0)
			return -1;
	}
	for (size_t i = 0; i < req->peers_count; i++) {
		if (wg_tunnel_upsert_peer(mgr, &req->peers[i], NULL, NULL, 0, err_out, err_sz) < 0)
			return -1;
	}
	return 0;
}

/* ============================================================================
 * Lightweight JSON Parser Helpers for API Requests & Hub Responses
 * ============================================================================ */

static const char *skip_ws(const char *p)
{
	while (p && *p && isspace((unsigned char)*p))
		p++;
	return p;
}

static const char *find_json_key(const char *json, const char *key)
{
	if (!json || !key)
		return NULL;
	char pat[128];
	snprintf(pat, sizeof(pat), "\"%s\"", key);
	size_t pat_len = strlen(pat);

	const char *p = json;
	while ((p = strstr(p, pat)) != NULL) {
		const char *after = skip_ws(p + pat_len);
		if (after && *after == ':')
			return skip_ws(after + 1);
		p += pat_len;
	}
	return NULL;
}

static bool extract_json_string(const char *json, const char *key, char *out, size_t out_sz)
{
	const char *v = find_json_key(json, key);
	if (!v || *v != '\"')
		return false;
	v++;
	size_t i = 0;
	while (*v && *v != '\"' && i + 1 < out_sz) {
		if (*v == '\\' && *(v + 1))
			v++;
		out[i++] = *v++;
	}
	out[i] = '\0';
	return true;
}

static bool extract_json_int(const char *json, const char *key, int *out)
{
	const char *v = find_json_key(json, key);
	if (!v || (!isdigit((unsigned char)*v) && *v != '-'))
		return false;
	*out = atoi(v);
	return true;
}

static bool extract_json_bool(const char *json, const char *key, bool *out)
{
	const char *v = find_json_key(json, key);
	if (!v)
		return false;
	if (strncmp(v, "true", 4) == 0) {
		*out = true;
		return true;
	}
	if (strncmp(v, "false", 5) == 0) {
		*out = false;
		return true;
	}
	return false;
}

static bool extract_json_string_array(const char *json, const char *key, char arr[][MAX_CIDR_LEN], size_t max_items, size_t *count_out)
{
	*count_out = 0;
	const char *v = find_json_key(json, key);
	if (!v || *v != '[')
		return false;
	v++;
	while (*v && *v != ']') {
		v = skip_ws(v);
		if (*v == '\"') {
			v++;
			size_t i = 0;
			char item[MAX_CIDR_LEN] = { 0 };
			while (*v && *v != '\"' && i + 1 < sizeof(item)) {
				if (*v == '\\' && *(v + 1))
					v++;
				item[i++] = *v++;
			}
			if (*v == '\"')
				v++;
			if (*count_out < max_items) {
				strncpy(arr[*count_out], item, MAX_CIDR_LEN - 1);
				(*count_out)++;
			}
		} else if (*v == ',') {
			v++;
		} else {
			break;
		}
	}
	return true;
}

int wg_tunnel_parse_peer_json(const char *json, PeerConfig *peer, char *err_out, size_t err_sz)
{
	if (!json || !skip_ws(json)[0]) {
		snprintf(err_out, err_sz, "request body is empty");
		return -1;
	}
	memset(peer, 0, sizeof(*peer));
	extract_json_string(json, "name", peer->name, sizeof(peer->name));
	extract_json_string(json, "cluster", peer->cluster, sizeof(peer->cluster));
	extract_json_string(json, "public_key", peer->public_key, sizeof(peer->public_key));
	extract_json_string(json, "preshared_key", peer->preshared_key, sizeof(peer->preshared_key));
	extract_json_string(json, "endpoint", peer->endpoint, sizeof(peer->endpoint));
	extract_json_string(json, "tunnel_ip", peer->tunnel_ip, sizeof(peer->tunnel_ip));
	extract_json_int(json, "persistent_keepalive", &peer->persistent_keepalive);
	extract_json_string_array(json, "allowed_ips", peer->allowed_ips, MAX_CIDRS, &peer->allowed_ips_count);
	extract_json_string_array(json, "routes", peer->routes, MAX_CIDRS, &peer->routes_count);
	return 0;
}

int wg_tunnel_parse_peers_array_json(const char *json, PeerConfig *peers, size_t max_peers, size_t *count_out, char *err_out, size_t err_sz)
{
	*count_out = 0;
	const char *p = skip_ws(json);
	if (!p || *p != '[') {
		snprintf(err_out, err_sz, "expected JSON array of peers");
		return -1;
	}
	p++;
	while (*p && *p != ']') {
		p = skip_ws(p);
		if (*p == '{') {
			int depth = 0;
			const char *start = p;
			while (*p) {
				if (*p == '{')
					depth++;
				else if (*p == '}') {
					depth--;
					if (depth == 0) {
						p++;
						break;
					}
				}
				p++;
			}
			size_t obj_len = (size_t)(p - start);
			char *obj = malloc(obj_len + 1);
			if (obj) {
				memcpy(obj, start, obj_len);
				obj[obj_len] = '\0';
				if (*count_out < max_peers) {
					wg_tunnel_parse_peer_json(obj, &peers[*count_out], err_out, err_sz);
					(*count_out)++;
				}
				free(obj);
			}
		} else if (*p == ',') {
			p++;
		} else {
			break;
		}
	}
	return 0;
}

int wg_tunnel_parse_configure_json(const char *json, ConfigureRequest *req, char *err_out, size_t err_sz)
{
	if (!json || !skip_ws(json)[0]) {
		snprintf(err_out, err_sz, "request body is empty");
		return -1;
	}
	memset(req, 0, sizeof(*req));
	extract_json_string(json, "interface", req->interface, sizeof(req->interface));
	extract_json_string(json, "address", req->address, sizeof(req->address));
	extract_json_int(json, "listen_port", &req->listen_port);
	extract_json_int(json, "mtu", &req->mtu);
	extract_json_string(json, "private_key", req->private_key, sizeof(req->private_key));
	if (extract_json_string_array(json, "local_cidrs", req->local_cidrs, MAX_CIDRS, &req->local_cidrs_count))
		req->has_local_cidrs = true;
	if (extract_json_bool(json, "masquerade", &req->masquerade))
		req->has_masquerade = true;
	extract_json_string_array(json, "routes", req->routes, MAX_CIDRS, &req->routes_count);

	const char *peers_arr = find_json_key(json, "peers");
	if (peers_arr && *peers_arr == '[')
		wg_tunnel_parse_peers_array_json(peers_arr, req->peers, MAX_PEERS, &req->peers_count, err_out, err_sz);
	return 0;
}

/* ============================================================================
 * JSON Serialization Helpers
 * ============================================================================ */

static void append_peer_json(StrBuf *sb, const PeerConfig *p, const PeerRuntimeStats *st)
{
	sb_appendf(sb, "{");
	bool first = true;
	if (p->name[0]) {
		sb_appendf(sb, "\"name\": ");
		sb_append_json_str(sb, p->name);
		first = false;
	}
	if (p->cluster[0]) {
		sb_appendf(sb, "%s\"cluster\": ", first ? "" : ", ");
		sb_append_json_str(sb, p->cluster);
		first = false;
	}
	sb_appendf(sb, "%s\"public_key\": ", first ? "" : ", ");
	sb_append_json_str(sb, p->public_key);

	if (p->endpoint[0]) {
		sb_appendf(sb, ", \"endpoint\": ");
		sb_append_json_str(sb, p->endpoint);
	}
	if (p->tunnel_ip[0]) {
		sb_appendf(sb, ", \"tunnel_ip\": ");
		sb_append_json_str(sb, p->tunnel_ip);
	}
	sb_appendf(sb, ", \"allowed_ips\": [");
	for (size_t i = 0; i < p->allowed_ips_count; i++) {
		if (i > 0)
			sb_appendf(sb, ", ");
		sb_append_json_str(sb, p->allowed_ips[i]);
	}
	sb_appendf(sb, "]");

	if (p->persistent_keepalive > 0)
		sb_appendf(sb, ", \"persistent_keepalive\": %d", p->persistent_keepalive);
	if (p->updated_at[0]) {
		sb_appendf(sb, ", \"updated_at\": ");
		sb_append_json_str(sb, p->updated_at);
	}
	if (st && st->has_stats) {
		sb_appendf(sb, ", \"stats\": {");
		sb_appendf(sb, "\"public_key\": ");
		sb_append_json_str(sb, st->public_key);
		if (st->endpoint[0]) {
			sb_appendf(sb, ", \"endpoint\": ");
			sb_append_json_str(sb, st->endpoint);
		}
		if (st->allowed_ips[0]) {
			sb_appendf(sb, ", \"allowed_ips\": ");
			sb_append_json_str(sb, st->allowed_ips);
		}
		if (st->latest_handshake_unix > 0) {
			sb_appendf(sb, ", \"latest_handshake_unix\": %lld", (long long)st->latest_handshake_unix);
			sb_appendf(sb, ", \"latest_handshake_ago\": ");
			sb_append_json_str(sb, st->latest_handshake_ago);
		}
		sb_appendf(sb, ", \"receive_bytes\": %lld, \"transmit_bytes\": %lld",
			   (long long)st->receive_bytes, (long long)st->transmit_bytes);
		if (st->persistent_keepalive > 0)
			sb_appendf(sb, ", \"persistent_keepalive\": %d", st->persistent_keepalive);
		sb_appendf(sb, "}");
	}
	sb_appendf(sb, "}");
}

/* ============================================================================
 * HTTP Request Handler (/ping, /healthz, /status, /configure, /peers, /routes)
 * ============================================================================ */

static void parse_query_param(const char *query, const char *key, char *out, size_t out_sz)
{
	out[0] = '\0';
	if (!query || !key)
		return;
	size_t klen = strlen(key);
	const char *p = query;
	while (*p) {
		if (strncmp(p, key, klen) == 0 && p[klen] == '=') {
			const char *val = p + klen + 1;
			const char *amp = strchr(val, '&');
			size_t vlen = amp ? (size_t)(amp - val) : strlen(val);
			if (vlen >= out_sz)
				vlen = out_sz - 1;
			memcpy(out, val, vlen);
			out[vlen] = '\0';
			return;
		}
		const char *amp = strchr(p, '&');
		if (!amp)
			break;
		p = amp + 1;
	}
}

static int build_error_json(int status, const char *msg, char **resp_body_out)
{
	StrBuf sb;
	sb_init(&sb);
	sb_appendf(&sb, "{\n  \"error\": ");
	sb_append_json_str(&sb, msg);
	sb_appendf(&sb, "\n}\n");
	*resp_body_out = sb.data;
	return status;
}

static int build_status_response(TunnelManager *mgr, char **resp_body_out)
{
	PeerConfig *peers = calloc(MAX_PEERS, sizeof(PeerConfig));
	PeerRuntimeStats *stats = calloc(MAX_PEERS, sizeof(PeerRuntimeStats));
	if (!peers || !stats) {
		free(peers);
		free(stats);
		return build_error_json(500, "out of memory", resp_body_out);
	}

	pthread_rwlock_rdlock(&mgr->mu);
	InterfaceConfig cfg = mgr->cfg;
	size_t peers_count = mgr->peers_count;
	memcpy(peers, mgr->peers, peers_count * sizeof(PeerConfig));
	pthread_rwlock_unlock(&mgr->mu);

	size_t stats_count = 0;
	char unused_err[128];
	mgr->backend->peer_stats(mgr->backend, cfg.interface, stats, MAX_PEERS, &stats_count, unused_err, sizeof(unused_err));

	char **routes = NULL;
	size_t routes_count = 0;
	mgr->backend->list_routes(mgr->backend, cfg.interface, &routes, &routes_count, unused_err, sizeof(unused_err));

	char ts[64];
	iso8601_now(ts);

	StrBuf sb;
	sb_init(&sb);
	sb_appendf(&sb, "{\n  \"status\": \"ok\",\n  \"service_name\": ");
	sb_append_json_str(&sb, mgr->service_name);
	if (mgr->cluster_name[0]) {
		sb_appendf(&sb, ",\n  \"cluster_name\": ");
		sb_append_json_str(&sb, mgr->cluster_name);
	}
	if (mgr->node_name[0]) {
		sb_appendf(&sb, ",\n  \"node_name\": ");
		sb_append_json_str(&sb, mgr->node_name);
	}
	sb_appendf(&sb, ",\n  \"role\": ");
	sb_append_json_str(&sb, mgr->role);

	sb_appendf(&sb, ",\n  \"interface\": {\n    \"interface\": ");
	sb_append_json_str(&sb, cfg.interface);
	sb_appendf(&sb, ",\n    \"address\": ");
	sb_append_json_str(&sb, cfg.address);
	sb_appendf(&sb, ",\n    \"listen_port\": %d", cfg.listen_port);
	if (cfg.mtu > 0)
		sb_appendf(&sb, ",\n    \"mtu\": %d", cfg.mtu);
	sb_appendf(&sb, ",\n    \"public_key\": ");
	sb_append_json_str(&sb, cfg.public_key);
	if (cfg.local_cidrs_count > 0) {
		sb_appendf(&sb, ",\n    \"local_cidrs\": [");
		for (size_t i = 0; i < cfg.local_cidrs_count; i++) {
			if (i > 0)
				sb_appendf(&sb, ", ");
			sb_append_json_str(&sb, cfg.local_cidrs[i]);
		}
		sb_appendf(&sb, "]");
	}
	sb_appendf(&sb, ",\n    \"masquerade\": %s", cfg.masquerade ? "true" : "false");
	if (cfg.mode[0]) {
		sb_appendf(&sb, ",\n    \"mode\": ");
		sb_append_json_str(&sb, cfg.mode);
	}
	sb_appendf(&sb, "\n  },\n  \"peers\": [");

	for (size_t i = 0; i < peers_count; i++) {
		if (i > 0)
			sb_appendf(&sb, ", ");
		const PeerRuntimeStats *matched_st = NULL;
		for (size_t j = 0; j < stats_count; j++) {
			if (strcmp(stats[j].public_key, peers[i].public_key) == 0) {
				matched_st = &stats[j];
				break;
			}
		}
		append_peer_json(&sb, &peers[i], matched_st);
	}

	sb_appendf(&sb, "],\n  \"routes\": [");
	for (size_t i = 0; i < routes_count; i++) {
		if (i > 0)
			sb_appendf(&sb, ", ");
		sb_append_json_str(&sb, routes[i]);
		free(routes[i]);
	}
	free(routes);
	free(peers);
	free(stats);

	sb_appendf(&sb, "],\n  \"timestamp\": ");
	sb_append_json_str(&sb, ts);
	sb_appendf(&sb, "\n}\n");

	*resp_body_out = sb.data;
	return 200;
}

int wg_tunnel_handle_http(TunnelManager *mgr, const char *method, const char *path, const char *query, const char *body, char **resp_body_out)
{
	char ts[64];
	iso8601_now(ts);

	if (strcmp(path, "/") == 0 || strcmp(path, "/ping") == 0 || strcmp(path, "/healthz") == 0) {
		pthread_rwlock_rdlock(&mgr->mu);
		StrBuf sb;
		sb_init(&sb);
		sb_appendf(&sb, "{\n  \"status\": \"ok\",\n  \"service_name\": ");
		sb_append_json_str(&sb, mgr->service_name);
		if (mgr->cluster_name[0]) {
			sb_appendf(&sb, ",\n  \"cluster_name\": ");
			sb_append_json_str(&sb, mgr->cluster_name);
		}
		if (mgr->node_name[0]) {
			sb_appendf(&sb, ",\n  \"node_name\": ");
			sb_append_json_str(&sb, mgr->node_name);
		}
		sb_appendf(&sb, ",\n  \"role\": ");
		sb_append_json_str(&sb, mgr->role);
		sb_appendf(&sb, ",\n  \"interface\": ");
		sb_append_json_str(&sb, mgr->cfg.interface);
		sb_appendf(&sb, ",\n  \"address\": ");
		sb_append_json_str(&sb, mgr->cfg.address);
		sb_appendf(&sb, ",\n  \"public_key\": ");
		sb_append_json_str(&sb, mgr->cfg.public_key);
		sb_appendf(&sb, ",\n  \"listen_port\": %d", mgr->cfg.listen_port);
		sb_appendf(&sb, ",\n  \"mode\": ");
		sb_append_json_str(&sb, mgr->cfg.mode);
		if (mgr->cfg.local_cidrs_count > 0) {
			sb_appendf(&sb, ",\n  \"local_cidrs\": [");
			for (size_t i = 0; i < mgr->cfg.local_cidrs_count; i++) {
				if (i > 0)
					sb_appendf(&sb, ", ");
				sb_append_json_str(&sb, mgr->cfg.local_cidrs[i]);
			}
			sb_appendf(&sb, "]");
		}
		sb_appendf(&sb, ",\n  \"peer_count\": %zu,\n  \"timestamp\": ", mgr->peers_count);
		sb_append_json_str(&sb, ts);
		sb_appendf(&sb, "\n}\n");
		pthread_rwlock_unlock(&mgr->mu);

		*resp_body_out = sb.data;
		return 200;
	}

	if (strcmp(path, "/status") == 0) {
		if (strcmp(method, "GET") != 0)
			return build_error_json(405, "method not allowed", resp_body_out);
		return build_status_response(mgr, resp_body_out);
	}

	if (strcmp(path, "/configure") == 0) {
		if (strcmp(method, "POST") != 0 && strcmp(method, "PUT") != 0)
			return build_error_json(405, "method not allowed", resp_body_out);
		ConfigureRequest req;
		char err[256] = { 0 };
		if (wg_tunnel_parse_configure_json(body, &req, err, sizeof(err)) < 0)
			return build_error_json(400, err, resp_body_out);
		if (wg_tunnel_reconfigure(mgr, &req, err, sizeof(err)) < 0)
			return build_error_json(400, err, resp_body_out);
		return build_status_response(mgr, resp_body_out);
	}

	if (strcmp(path, "/peers") == 0) {
		if (strcmp(method, "GET") == 0) {
			pthread_rwlock_rdlock(&mgr->mu);
			char iface[IFNAMSIZ];
			strncpy(iface, mgr->cfg.interface, IFNAMSIZ - 1);
			iface[IFNAMSIZ - 1] = '\0';
			size_t peers_count = mgr->peers_count;
			PeerConfig peers[MAX_PEERS];
			memcpy(peers, mgr->peers, peers_count * sizeof(PeerConfig));
			pthread_rwlock_unlock(&mgr->mu);

			PeerRuntimeStats stats[MAX_PEERS];
			size_t stats_count = 0;
			char unused_err[128];
			mgr->backend->peer_stats(mgr->backend, iface, stats, MAX_PEERS, &stats_count, unused_err, sizeof(unused_err));

			StrBuf sb;
			sb_init(&sb);
			sb_appendf(&sb, "{\n  \"peers\": [");
			for (size_t i = 0; i < peers_count; i++) {
				if (i > 0)
					sb_appendf(&sb, ", ");
				const PeerRuntimeStats *matched_st = NULL;
				for (size_t j = 0; j < stats_count; j++) {
					if (strcmp(stats[j].public_key, peers[i].public_key) == 0) {
						matched_st = &stats[j];
						break;
					}
				}
				append_peer_json(&sb, &peers[i], matched_st);
			}
			sb_appendf(&sb, "],\n  \"count\": %zu,\n  \"timestamp\": ", peers_count);
			sb_append_json_str(&sb, ts);
			sb_appendf(&sb, "\n}\n");
			*resp_body_out = sb.data;
			return 200;
		}

		if (strcmp(method, "POST") == 0 || strcmp(method, "PUT") == 0) {
			PeerConfig peer, applied;
			char assigned_cidr[MAX_CIDR_LEN] = { 0 };
			char err[256] = { 0 };
			if (wg_tunnel_parse_peer_json(body, &peer, err, sizeof(err)) < 0)
				return build_error_json(400, err, resp_body_out);
			if (wg_tunnel_upsert_peer(mgr, &peer, &applied, assigned_cidr, sizeof(assigned_cidr), err, sizeof(err)) < 0)
				return build_error_json(400, err, resp_body_out);

			pthread_rwlock_rdlock(&mgr->mu);
			char hub_tunnel_ip[INET_ADDRSTRLEN] = { 0 };
			struct in_addr hip;
			if (mgr->cfg.address[0] && wg_tunnel_validate_ifaddr(mgr->cfg.address, &hip, NULL, NULL) == 0)
				inet_ntop(AF_INET, &hip, hub_tunnel_ip, sizeof(hub_tunnel_ip));

			StrBuf sb;
			sb_init(&sb);
			sb_appendf(&sb, "{\n  \"status\": \"ok\"");
			if (assigned_cidr[0]) {
				sb_appendf(&sb, ",\n  \"assigned_tunnel_ip\": ");
				sb_append_json_str(&sb, assigned_cidr);
			}
			sb_appendf(&sb, ",\n  \"peer\": ");
			append_peer_json(&sb, &applied, NULL);

			sb_appendf(&sb, ",\n  \"hub\": {\n    \"cluster_name\": ");
			sb_append_json_str(&sb, mgr->cluster_name);
			if (mgr->node_name[0]) {
				sb_appendf(&sb, ",\n    \"node_name\": ");
				sb_append_json_str(&sb, mgr->node_name);
			}
			sb_appendf(&sb, ",\n    \"public_key\": ");
			sb_append_json_str(&sb, mgr->cfg.public_key);
			sb_appendf(&sb, ",\n    \"address\": ");
			sb_append_json_str(&sb, mgr->cfg.address);
			sb_appendf(&sb, ",\n    \"tunnel_ip\": ");
			sb_append_json_str(&sb, hub_tunnel_ip);
			sb_appendf(&sb, ",\n    \"listen_port\": %d", mgr->cfg.listen_port);
			if (mgr->cfg.local_cidrs_count > 0) {
				sb_appendf(&sb, ",\n    \"local_cidrs\": [");
				for (size_t i = 0; i < mgr->cfg.local_cidrs_count; i++) {
					if (i > 0)
						sb_appendf(&sb, ", ");
					sb_append_json_str(&sb, mgr->cfg.local_cidrs[i]);
				}
				sb_appendf(&sb, "]");
			}
			sb_appendf(&sb, "\n  },\n  \"timestamp\": ");
			sb_append_json_str(&sb, ts);
			sb_appendf(&sb, "\n}\n");
			pthread_rwlock_unlock(&mgr->mu);

			*resp_body_out = sb.data;
			return 200;
		}

		if (strcmp(method, "DELETE") == 0) {
			char pubkey[64] = { 0 };
			char name[MAX_STR_LEN] = { 0 };
			parse_query_param(query, "public_key", pubkey, sizeof(pubkey));
			parse_query_param(query, "name", name, sizeof(name));
			if (!pubkey[0] && !name[0] && body && body[0]) {
				extract_json_string(body, "public_key", pubkey, sizeof(pubkey));
				extract_json_string(body, "name", name, sizeof(name));
			}
			PeerConfig removed;
			char err[256] = { 0 };
			if (wg_tunnel_remove_peer(mgr, pubkey, name, &removed, err, sizeof(err)) < 0)
				return build_error_json(400, err, resp_body_out);

			StrBuf sb;
			sb_init(&sb);
			sb_appendf(&sb, "{\n  \"status\": \"deleted\",\n  \"removed_peer\": ");
			append_peer_json(&sb, &removed, NULL);
			sb_appendf(&sb, ",\n  \"timestamp\": ");
			sb_append_json_str(&sb, ts);
			sb_appendf(&sb, "\n}\n");
			*resp_body_out = sb.data;
			return 200;
		}

		return build_error_json(405, "method not allowed", resp_body_out);
	}

	if (strcmp(path, "/routes") == 0) {
		pthread_rwlock_rdlock(&mgr->mu);
		char iface[IFNAMSIZ];
		strncpy(iface, mgr->cfg.interface, IFNAMSIZ - 1);
		iface[IFNAMSIZ - 1] = '\0';
		pthread_rwlock_unlock(&mgr->mu);

		if (strcmp(method, "GET") == 0) {
			char **routes = NULL;
			size_t rcount = 0;
			char err[256] = { 0 };
			if (mgr->backend->list_routes(mgr->backend, iface, &routes, &rcount, err, sizeof(err)) < 0)
				return build_error_json(500, err, resp_body_out);

			StrBuf sb;
			sb_init(&sb);
			sb_appendf(&sb, "{\n  \"interface\": ");
			sb_append_json_str(&sb, iface);
			sb_appendf(&sb, ",\n  \"routes\": [");
			for (size_t i = 0; i < rcount; i++) {
				if (i > 0)
					sb_appendf(&sb, ", ");
				sb_append_json_str(&sb, routes[i]);
				free(routes[i]);
			}
			free(routes);
			sb_appendf(&sb, "],\n  \"timestamp\": ");
			sb_append_json_str(&sb, ts);
			sb_appendf(&sb, "\n}\n");
			*resp_body_out = sb.data;
			return 200;
		}

		if (strcmp(method, "POST") == 0 || strcmp(method, "PUT") == 0) {
			RouteRequest rreq;
			memset(&rreq, 0, sizeof(rreq));
			extract_json_string(body, "gateway", rreq.gateway, sizeof(rreq.gateway));
			extract_json_string_array(body, "cidrs", rreq.cidrs, MAX_CIDRS, &rreq.cidrs_count);
			if (rreq.cidrs_count == 0)
				return build_error_json(400, "at least one CIDR in 'cidrs' is required", resp_body_out);

			char err[256] = { 0 };
			for (size_t i = 0; i < rreq.cidrs_count; i++) {
				if (mgr->backend->add_route(mgr->backend, iface, rreq.cidrs[i], rreq.gateway, err, sizeof(err)) < 0)
					return build_error_json(400, err, resp_body_out);
			}

			char **routes = NULL;
			size_t rcount = 0;
			mgr->backend->list_routes(mgr->backend, iface, &routes, &rcount, err, sizeof(err));
			StrBuf sb;
			sb_init(&sb);
			sb_appendf(&sb, "{\n  \"status\": \"ok\",\n  \"interface\": ");
			sb_append_json_str(&sb, iface);
			sb_appendf(&sb, ",\n  \"routes\": [");
			for (size_t i = 0; i < rcount; i++) {
				if (i > 0)
					sb_appendf(&sb, ", ");
				sb_append_json_str(&sb, routes[i]);
				free(routes[i]);
			}
			free(routes);
			sb_appendf(&sb, "],\n  \"timestamp\": ");
			sb_append_json_str(&sb, ts);
			sb_appendf(&sb, "\n}\n");
			*resp_body_out = sb.data;
			return 200;
		}

		if (strcmp(method, "DELETE") == 0) {
			RouteRequest rreq;
			memset(&rreq, 0, sizeof(rreq));
			char qcidr[MAX_CIDR_LEN] = { 0 };
			parse_query_param(query, "cidr", qcidr, sizeof(qcidr));
			if (qcidr[0]) {
				strncpy(rreq.cidrs[0], qcidr, MAX_CIDR_LEN - 1);
				rreq.cidrs_count = 1;
			} else {
				extract_json_string_array(body, "cidrs", rreq.cidrs, MAX_CIDRS, &rreq.cidrs_count);
			}
			char err[256] = { 0 };
			for (size_t i = 0; i < rreq.cidrs_count; i++) {
				if (mgr->backend->remove_route(mgr->backend, iface, rreq.cidrs[i], err, sizeof(err)) < 0)
					return build_error_json(400, err, resp_body_out);
			}
			char **routes = NULL;
			size_t rcount = 0;
			mgr->backend->list_routes(mgr->backend, iface, &routes, &rcount, err, sizeof(err));
			StrBuf sb;
			sb_init(&sb);
			sb_appendf(&sb, "{\n  \"status\": \"deleted\",\n  \"interface\": ");
			sb_append_json_str(&sb, iface);
			sb_appendf(&sb, ",\n  \"routes\": [");
			for (size_t i = 0; i < rcount; i++) {
				if (i > 0)
					sb_appendf(&sb, ", ");
				sb_append_json_str(&sb, routes[i]);
				free(routes[i]);
			}
			free(routes);
			sb_appendf(&sb, "],\n  \"timestamp\": ");
			sb_append_json_str(&sb, ts);
			sb_appendf(&sb, "\n}\n");
			*resp_body_out = sb.data;
			return 200;
		}

		return build_error_json(405, "method not allowed", resp_body_out);
	}

	return build_error_json(404, "not found", resp_body_out);
}

/* ============================================================================
 * Spoke RegisterWithHub HTTP Client
 * ============================================================================ */

int wg_tunnel_register_with_hub(TunnelManager *mgr, const char *hub_api_url, const char *hub_endpoint, const char *spoke_endpoint, char *err_out, size_t err_sz)
{
	if (!hub_api_url || !hub_api_url[0]) {
		snprintf(err_out, err_sz, "empty hub_api_url");
		return -1;
	}

	const char *u = hub_api_url;
	if (strncmp(u, "http://", 7) == 0)
		u += 7;
	char host[128] = { 0 };
	int port = 80;
	const char *slash = strchr(u, '/');
	size_t hostport_len = slash ? (size_t)(slash - u) : strlen(u);
	char hostport[160] = { 0 };
	if (hostport_len >= sizeof(hostport))
		hostport_len = sizeof(hostport) - 1;
	memcpy(hostport, u, hostport_len);

	char *colon = strchr(hostport, ':');
	if (colon) {
		*colon = '\0';
		port = atoi(colon + 1);
	}
	strncpy(host, hostport, sizeof(host) - 1);

	pthread_rwlock_rdlock(&mgr->mu);
	char my_pubkey[64], my_addr[MAX_CIDR_LEN], my_cluster[MAX_STR_LEN], my_node[MAX_STR_LEN];
	strncpy(my_pubkey, mgr->cfg.public_key, sizeof(my_pubkey) - 1);
	strncpy(my_addr, mgr->cfg.address, sizeof(my_addr) - 1);
	strncpy(my_cluster, mgr->cluster_name, sizeof(my_cluster) - 1);
	strncpy(my_node, mgr->node_name, sizeof(my_node) - 1);

	char my_tunnel_ip[INET_ADDRSTRLEN] = { 0 };
	struct in_addr mip;
	if (my_addr[0] && wg_tunnel_validate_ifaddr(my_addr, &mip, NULL, NULL) == 0)
		inet_ntop(AF_INET, &mip, my_tunnel_ip, sizeof(my_tunnel_ip));

	StrBuf payload;
	sb_init(&payload);
	sb_appendf(&payload, "{\"name\": ");
	sb_append_json_str(&payload, my_cluster);
	sb_appendf(&payload, ", \"cluster\": ");
	sb_append_json_str(&payload, my_cluster);
	sb_appendf(&payload, ", \"public_key\": ");
	sb_append_json_str(&payload, my_pubkey);
	if (spoke_endpoint && spoke_endpoint[0]) {
		sb_appendf(&payload, ", \"endpoint\": ");
		sb_append_json_str(&payload, spoke_endpoint);
	}
	if (my_tunnel_ip[0]) {
		sb_appendf(&payload, ", \"tunnel_ip\": ");
		sb_append_json_str(&payload, my_tunnel_ip);
	}
	sb_appendf(&payload, ", \"allowed_ips\": [");
	for (size_t i = 0; i < mgr->cfg.local_cidrs_count; i++) {
		if (i > 0)
			sb_appendf(&payload, ", ");
		sb_append_json_str(&payload, mgr->cfg.local_cidrs[i]);
	}
	sb_appendf(&payload, "]}");
	pthread_rwlock_unlock(&mgr->mu);

	char port_str[16];
	snprintf(port_str, sizeof(port_str), "%d", port);
	struct addrinfo hints = { .ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM };
	struct addrinfo *res = NULL;
	if (getaddrinfo(host, port_str, &hints, &res) != 0 || !res) {
		free(payload.data);
		snprintf(err_out, err_sz, "failed resolving hub host %s:%d", host, port);
		return -1;
	}

	int fd = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
	if (fd < 0) {
		freeaddrinfo(res);
		free(payload.data);
		snprintf(err_out, err_sz, "socket failed: %s", strerror(errno));
		return -1;
	}

	struct timeval tv = { .tv_sec = 10, .tv_usec = 0 };
	setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
	setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

	if (connect(fd, res->ai_addr, res->ai_addrlen) < 0) {
		snprintf(err_out, err_sz, "connect %s:%d failed: %s", host, port, strerror(errno));
		close(fd);
		freeaddrinfo(res);
		free(payload.data);
		return -1;
	}
	freeaddrinfo(res);

	StrBuf req;
	sb_init(&req);
	sb_appendf(&req,
		   "POST /peers HTTP/1.1\r\n"
		   "Host: %s:%d\r\n"
		   "Content-Type: application/json\r\n"
		   "Content-Length: %zu\r\n"
		   "Connection: close\r\n",
		   host, port, payload.len);
	if (my_node[0])
		sb_appendf(&req, "X-Requester-Node: %s\r\n", my_node);
	sb_appendf(&req, "\r\n%s", payload.data);
	free(payload.data);

	ssize_t s = send(fd, req.data, req.len, 0);
	free(req.data);
	if (s < 0) {
		snprintf(err_out, err_sz, "send POST /peers failed: %s", strerror(errno));
		close(fd);
		return -1;
	}

	char rbuf[16384];
	size_t rlen = 0;
	while (rlen + 1 < sizeof(rbuf)) {
		ssize_t n = recv(fd, rbuf + rlen, sizeof(rbuf) - rlen - 1, 0);
		if (n <= 0)
			break;
		rlen += (size_t)n;
	}
	rbuf[rlen] = '\0';
	close(fd);

	int http_status = 0;
	if (sscanf(rbuf, "HTTP/%*s %d", &http_status) != 1 || http_status < 200 || http_status >= 300) {
		snprintf(err_out, err_sz, "hub returned HTTP %d", http_status);
		return -1;
	}

	const char *json_body = strstr(rbuf, "\r\n\r\n");
	json_body = json_body ? json_body + 4 : rbuf;

	char assigned_ip[MAX_CIDR_LEN] = { 0 };
	extract_json_string(json_body, "assigned_tunnel_ip", assigned_ip, sizeof(assigned_ip));

	if (!my_addr[0] && assigned_ip[0]) {
		ConfigureRequest creq;
		memset(&creq, 0, sizeof(creq));
		strncpy(creq.address, assigned_ip, sizeof(creq.address) - 1);
		if (wg_tunnel_reconfigure(mgr, &creq, err_out, err_sz) < 0)
			return -1;
	}

	const char *hub_obj = find_json_key(json_body, "hub");
	if (!hub_obj) {
		snprintf(err_out, err_sz, "missing hub object in registration response");
		return -1;
	}

	PeerConfig hub_peer;
	memset(&hub_peer, 0, sizeof(hub_peer));
	extract_json_string(hub_obj, "cluster_name", hub_peer.name, sizeof(hub_peer.name));
	strncpy(hub_peer.cluster, hub_peer.name, sizeof(hub_peer.cluster) - 1);
	extract_json_string(hub_obj, "public_key", hub_peer.public_key, sizeof(hub_peer.public_key));
	extract_json_string(hub_obj, "tunnel_ip", hub_peer.tunnel_ip, sizeof(hub_peer.tunnel_ip));
	if (hub_endpoint && hub_endpoint[0])
		strncpy(hub_peer.endpoint, hub_endpoint, sizeof(hub_peer.endpoint) - 1);
	hub_peer.persistent_keepalive = 25;

	if (hub_peer.tunnel_ip[0]) {
		snprintf(hub_peer.allowed_ips[hub_peer.allowed_ips_count++], MAX_CIDR_LEN, "%s/32", hub_peer.tunnel_ip);
	}
	char hub_addr[MAX_CIDR_LEN] = { 0 };
	if (extract_json_string(hub_obj, "address", hub_addr, sizeof(hub_addr)) && hub_addr[0]) {
		char norm_net[MAX_CIDR_LEN];
		if (wg_tunnel_normalize_cidr(hub_addr, norm_net, sizeof(norm_net)) == 0)
			strncpy(hub_peer.allowed_ips[hub_peer.allowed_ips_count++], norm_net, MAX_CIDR_LEN - 1);
	}

	char hub_local_cidrs[MAX_CIDRS][MAX_CIDR_LEN];
	size_t hlc_count = 0;
	if (extract_json_string_array(hub_obj, "local_cidrs", hub_local_cidrs, MAX_CIDRS, &hlc_count)) {
		for (size_t i = 0; i < hlc_count && hub_peer.allowed_ips_count < MAX_CIDRS; i++)
			strncpy(hub_peer.allowed_ips[hub_peer.allowed_ips_count++], hub_local_cidrs[i], MAX_CIDR_LEN - 1);
	}

	if (wg_tunnel_upsert_peer(mgr, &hub_peer, NULL, NULL, 0, err_out, err_sz) < 0)
		return -1;

	return 0;
}

/* ============================================================================
 * Embedded POSIX TCP HTTP Server
 * ============================================================================ */

typedef struct {
	TunnelManager *mgr;
	int client_fd;
} ClientConnArg;

static const char *status_text(int code)
{
	switch (code) {
	case 200:
		return "OK";
	case 400:
		return "Bad Request";
	case 404:
		return "Not Found";
	case 405:
		return "Method Not Allowed";
	default:
		return "Internal Server Error";
	}
}

static void *handle_client_thread(void *arg)
{
	ClientConnArg *ca = (ClientConnArg *)arg;
	int fd = ca->client_fd;
	TunnelManager *mgr = ca->mgr;
	free(ca);

	struct timeval tv = { .tv_sec = 5, .tv_usec = 0 };
	setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

	char buf[32768];
	size_t total = 0;
	ssize_t n = recv(fd, buf, sizeof(buf) - 1, 0);
	if (n <= 0) {
		close(fd);
		return NULL;
	}
	total = (size_t)n;
	buf[total] = '\0';

	char *hdr_end = strstr(buf, "\r\n\r\n");
	if (hdr_end) {
		size_t hdr_len = (size_t)(hdr_end - buf) + 4;
		size_t content_len = 0;
		const char *cl = strcasestr(buf, "Content-Length:");
		if (cl && cl < hdr_end)
			content_len = (size_t)atoi(cl + 15);
		while (total < hdr_len + content_len && total + 1 < sizeof(buf)) {
			n = recv(fd, buf + total, sizeof(buf) - total - 1, 0);
			if (n <= 0)
				break;
			total += (size_t)n;
			buf[total] = '\0';
		}
	}

	char method[16] = { 0 }, uri[1024] = { 0 };
	if (sscanf(buf, "%15s %1023s", method, uri) != 2) {
		close(fd);
		return NULL;
	}

	char path[1024] = { 0 }, query[1024] = { 0 };
	char *qmark = strchr(uri, '?');
	if (qmark) {
		size_t plen = (size_t)(qmark - uri);
		memcpy(path, uri, plen);
		strncpy(query, qmark + 1, sizeof(query) - 1);
	} else {
		strncpy(path, uri, sizeof(path) - 1);
	}

	const char *body = hdr_end ? (hdr_end + 4) : "";
	char *resp_body = NULL;
	int status = wg_tunnel_handle_http(mgr, method, path, query, body, &resp_body);
	if (!resp_body)
		resp_body = strdup("{}\n");

	char hdr[512];
	int hlen = snprintf(hdr, sizeof(hdr),
			    "HTTP/1.1 %d %s\r\n"
			    "Content-Type: application/json; charset=utf-8\r\n"
			    "Content-Length: %zu\r\n"
			    "Connection: close\r\n"
			    "\r\n",
			    status, status_text(status), strlen(resp_body));

	send(fd, hdr, (size_t)hlen, 0);
	send(fd, resp_body, strlen(resp_body), 0);

	free(resp_body);
	close(fd);
	return NULL;
}

int wg_tunnel_serve_http(TunnelManager *mgr, int port, int *bound_port_out, volatile bool *stop_flag)
{
	int srv_fd = socket(AF_INET, SOCK_STREAM, 0);
	if (srv_fd < 0)
		return -errno;

	int opt = 1;
	setsockopt(srv_fd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

	struct sockaddr_in addr;
	memset(&addr, 0, sizeof(addr));
	addr.sin_family = AF_INET;
	addr.sin_addr.s_addr = htonl(INADDR_ANY);
	addr.sin_port = htons((uint16_t)port);

	if (bind(srv_fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
		int err = -errno;
		close(srv_fd);
		return err;
	}

	if (bound_port_out) {
		struct sockaddr_in sin;
		socklen_t len = sizeof(sin);
		if (getsockname(srv_fd, (struct sockaddr *)&sin, &len) == 0)
			*bound_port_out = ntohs(sin.sin_port);
	}

	if (listen(srv_fd, 64) < 0) {
		int err = -errno;
		close(srv_fd);
		return err;
	}

	while (!stop_flag || !(*stop_flag)) {
		struct pollfd pfd = { .fd = srv_fd, .events = POLLIN };
		int pr = poll(&pfd, 1, 100);
		if (pr <= 0)
			continue;

		struct sockaddr_in cli_addr;
		socklen_t cli_len = sizeof(cli_addr);
		int cfd = accept(srv_fd, (struct sockaddr *)&cli_addr, &cli_len);
		if (cfd < 0) {
			if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)
				continue;
			break;
		}
		ClientConnArg *ca = malloc(sizeof(*ca));
		if (!ca) {
			close(cfd);
			continue;
		}
		ca->mgr = mgr;
		ca->client_fd = cfd;
		pthread_t tid;
		pthread_attr_t attr;
		pthread_attr_init(&attr);
		pthread_attr_setstacksize(&attr, 2 * 1024 * 1024);
		pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
		if (pthread_create(&tid, &attr, handle_client_thread, ca) != 0) {
			free(ca);
			close(cfd);
		}
		pthread_attr_destroy(&attr);
	}

	close(srv_fd);
	return 0;
}
