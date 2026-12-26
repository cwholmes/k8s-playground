/* SPDX-License-Identifier: LGPL-2.1+ */
/*
 * Embeddable WireGuard C Library Implementation
 * Based on wireguard-tools contrib/embeddable-wg-library (Jason A. Donenfeld)
 * with Linux Generic Netlink, RTNetlink L3 routing/addressing, and Userspace UAPI socket support.
 */

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include "wireguard.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <netdb.h>
#include <netinet/in.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#ifdef __linux__
#include <linux/genetlink.h>
#include <linux/if_addr.h>
#include <linux/if_link.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <sys/random.h>
#endif

/* ============================================================================
 * Curve25519 (RFC 7748) & Key Utilities (from embeddable-wg-library)
 * ============================================================================ */

static inline void encode_base64(char dest[4], const uint8_t src[3])
{
	const uint8_t input[] = {
		(src[0] >> 2) & 63,
		((src[0] << 4) | (src[1] >> 4)) & 63,
		((src[1] << 2) | (src[2] >> 6)) & 63,
		src[2] & 63
	};
	for (unsigned int i = 0; i < 4; ++i)
		dest[i] = input[i] + 'A'
			  + (((25 - input[i]) >> 8) & 6)
			  - (((51 - input[i]) >> 8) & 75)
			  - (((61 - input[i]) >> 8) & 15)
			  + (((62 - input[i]) >> 8) & 3);
}

void wg_key_to_base64(wg_key_b64_string base64, const wg_key key)
{
	unsigned int i;
	for (i = 0; i < 32 / 3; ++i)
		encode_base64(&base64[i * 4], &key[i * 3]);
	encode_base64(&base64[i * 4], (const uint8_t[]){ key[i * 3 + 0], key[i * 3 + 1], 0 });
	base64[sizeof(wg_key_b64_string) - 2] = '=';
	base64[sizeof(wg_key_b64_string) - 1] = '\0';
}

static inline int decode_base64(const char src[4])
{
	int val = 0;
	for (unsigned int i = 0; i < 4; ++i)
		val |= (-1
			    + ((((('A' - 1) - src[i]) & (src[i] - ('Z' + 1))) >> 8) & (src[i] - 64))
			    + ((((('a' - 1) - src[i]) & (src[i] - ('z' + 1))) >> 8) & (src[i] - 70))
			    + ((((('0' - 1) - src[i]) & (src[i] - ('9' + 1))) >> 8) & (src[i] + 5))
			    + ((((('+' - 1) - src[i]) & (src[i] - ('+' + 1))) >> 8) & 63)
			    + ((((('/' - 1) - src[i]) & (src[i] - ('/' + 1))) >> 8) & 64)
			) << (18 - 6 * i);
	return val;
}

int wg_key_from_base64(wg_key key, const wg_key_b64_string base64)
{
	unsigned int i;
	int val;
	volatile uint8_t ret = 0;

	if (!base64 || strlen(base64) != sizeof(wg_key_b64_string) - 1 || base64[sizeof(wg_key_b64_string) - 2] != '=') {
		errno = EINVAL;
		goto out;
	}

	for (i = 0; i < 32 / 3; ++i) {
		val = decode_base64(&base64[i * 4]);
		ret |= (uint32_t)val >> 31;
		key[i * 3 + 0] = (val >> 16) & 0xff;
		key[i * 3 + 1] = (val >> 8) & 0xff;
		key[i * 3 + 2] = val & 0xff;
	}
	val = decode_base64((const char[]){ base64[i * 4 + 0], base64[i * 4 + 1], base64[i * 4 + 2], 'A' });
	ret |= ((uint32_t)val >> 31) | (val & 0xff);
	key[i * 3 + 0] = (val >> 16) & 0xff;
	key[i * 3 + 1] = (val >> 8) & 0xff;
	errno = EINVAL & ~((ret - 1) >> 8);
out:
	return -errno;
}

bool wg_key_is_zero(const wg_key key)
{
	volatile uint8_t acc = 0;
	for (unsigned int i = 0; i < sizeof(wg_key); ++i) {
		acc |= key[i];
		__asm__ ("" : "=r" (acc) : "0" (acc));
	}
	return 1 & ((acc - 1) >> 8);
}

static void wg_key_to_hex(char hex[65], const wg_key key)
{
	static const char hexchars[] = "0123456789abcdef";
	for (size_t i = 0; i < 32; ++i) {
		hex[i * 2] = hexchars[(key[i] >> 4) & 0xf];
		hex[i * 2 + 1] = hexchars[key[i] & 0xf];
	}
	hex[64] = '\0';
}

static int wg_key_from_hex(wg_key key, const char *hex)
{
	if (!hex || strlen(hex) != 64)
		return -EINVAL;
	for (size_t i = 0; i < 32; ++i) {
		unsigned int byte_val = 0;
		if (sscanf(&hex[i * 2], "%2x", &byte_val) != 1)
			return -EINVAL;
		key[i] = (uint8_t)byte_val;
	}
	return 0;
}

/* Field element for Curve25519 (GF(2^255 - 19)) */
typedef int64_t limb;
typedef limb fe[16];

static inline void carry25519(fe elem)
{
	for (int i = 0; i < 16; ++i) {
		limb carry = elem[i] >> 16;
		elem[i] -= carry << 16;
		if (i < 15)
			elem[i + 1] += carry;
		else
			elem[0] += 38 * carry;
	}
}

static inline void fadd(fe out, const fe a, const fe b)
{
	for (int i = 0; i < 16; ++i)
		out[i] = a[i] + b[i];
}

static inline void fsub(fe out, const fe a, const fe b)
{
	for (int i = 0; i < 16; ++i)
		out[i] = a[i] - b[i];
}

static inline void fmul(fe out, const fe a, const fe b)
{
	limb prod[31] = { 0 };
	for (int i = 0; i < 16; ++i) {
		for (int j = 0; j < 16; ++j)
			prod[i + j] += a[i] * b[j];
	}
	for (int i = 0; i < 15; ++i)
		prod[i] += 38 * prod[i + 16];
	for (int i = 0; i < 16; ++i)
		out[i] = prod[i];
	carry25519(out);
	carry25519(out);
}

static inline void finverse(fe out, const fe in)
{
	fe c;
	memcpy(c, in, sizeof(fe));
	for (int i = 253; i >= 0; --i) {
		fmul(c, c, c);
		if (i != 2 && i != 4)
			fmul(c, c, in);
	}
	memcpy(out, c, sizeof(fe));
}

static inline void swap25519(fe p, fe q, int bit)
{
	limb t, c = ~(bit - 1);
	for (int i = 0; i < 16; ++i) {
		t = c & (p[i] ^ q[i]);
		p[i] ^= t;
		q[i] ^= t;
	}
}

static inline void pack25519(uint8_t out[32], const fe in)
{
	fe m, t;
	memcpy(t, in, sizeof(fe));
	carry25519(t);
	carry25519(t);
	carry25519(t);
	for (int j = 0; j < 2; ++j) {
		m[0] = t[0] - 0xffed;
		for (int i = 1; i < 15; ++i) {
			m[i] = t[i] - 0xffff - ((m[i - 1] >> 16) & 1);
			m[i - 1] &= 0xffff;
		}
		m[15] = t[15] - 0x7fff - ((m[14] >> 16) & 1);
		limb carry = (m[15] >> 16) & 1;
		m[14] &= 0xffff;
		swap25519(t, m, 1 - carry);
	}
	for (int i = 0; i < 16; ++i) {
		out[2 * i] = t[i] & 0xff;
		out[2 * i + 1] = t[i] >> 8;
	}
}

static inline void clamp_key(uint8_t k[32])
{
	k[0] &= 248;
	k[31] = (k[31] & 127) | 64;
}

void wg_generate_public_key(wg_key public_key, const wg_key private_key)
{
	uint8_t z[32];
	fe a = { 1 }, b = { 9 }, c = { 0 }, d = { 1 }, e, f;
	fe x = { 9 };

	memcpy(z, private_key, 32);
	clamp_key(z);

	for (int i = 254; i >= 0; --i) {
		int r = (z[i >> 3] >> (i & 7)) & 1;
		swap25519(a, b, r);
		swap25519(c, d, r);
		fadd(e, a, c);
		fsub(a, a, c);
		fadd(c, b, d);
		fsub(b, b, d);
		fmul(d, e, e);
		fmul(f, a, a);
		fmul(a, c, a);
		fmul(c, b, e);
		fadd(e, a, c);
		fsub(a, a, c);
		fmul(b, a, a);
		fsub(c, d, f);
		fmul(a, c, (const fe){ 0xdb41, 1 });
		fadd(a, a, d);
		fmul(c, c, a);
		fmul(a, d, f);
		fmul(d, b, x);
		fmul(b, e, e);
		swap25519(a, b, r);
		swap25519(c, d, r);
	}
	finverse(c, c);
	fmul(a, a, c);
	pack25519(public_key, a);
}

static bool get_random_bytes(uint8_t *out, size_t len)
{
	size_t total = 0;
#ifdef __linux__
	while (total < len) {
		ssize_t n = getrandom(out + total, len - total, 0);
		if (n > 0) {
			total += (size_t)n;
			continue;
		}
		if (n < 0 && errno == EINTR)
			continue;
		break;
	}
	if (total == len)
		return true;
#endif
	int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
	if (fd < 0)
		return false;
	while (total < len) {
		ssize_t n = read(fd, out + total, len - total);
		if (n <= 0) {
			if (n < 0 && errno == EINTR)
				continue;
			close(fd);
			return false;
		}
		total += (size_t)n;
	}
	close(fd);
	return true;
}

void wg_generate_preshared_key(wg_key preshared_key)
{
	if (!get_random_bytes(preshared_key, sizeof(wg_key)))
		memset(preshared_key, 0, sizeof(wg_key));
}

void wg_generate_private_key(wg_key private_key)
{
	wg_generate_preshared_key(private_key);
	clamp_key(private_key);
}

void wg_free_device(wg_device *dev)
{
	if (!dev)
		return;
	for (wg_peer *peer = dev->first_peer, *np = peer ? peer->next_peer : NULL; peer; peer = np, np = peer ? peer->next_peer : NULL) {
		for (wg_allowedip *aip = peer->first_allowedip, *na = aip ? aip->next_allowedip : NULL; aip; aip = na, na = aip ? aip->next_allowedip : NULL)
			free(aip);
		free(peer);
	}
	free(dev);
}

/* ============================================================================
 * Direct WireGuard Userspace UAPI Socket (/var/run/wireguard/<iface>.sock)
 * ============================================================================ */

static int open_uapi_socket(const char *device_name)
{
	struct sockaddr_un addr;
	memset(&addr, 0, sizeof(addr));
	addr.sun_family = AF_UNIX;
	int n = snprintf(addr.sun_path, sizeof(addr.sun_path), "/var/run/wireguard/%s.sock", device_name);
	if (n < 0 || (size_t)n >= sizeof(addr.sun_path))
		return -ENAMETOOLONG;

	int fd = socket(AF_UNIX, SOCK_STREAM, 0);
	if (fd < 0)
		return -errno;

	if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
		int err = -errno;
		close(fd);
		return err;
	}
	return fd;
}

static int write_all_fd(int fd, const char *buf, size_t len)
{
	size_t off = 0;
	while (off < len) {
		ssize_t n = write(fd, buf + off, len - off);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			return -errno;
		}
		off += (size_t)n;
	}
	return 0;
}

int wg_uapi_set_device(wg_device *dev)
{
	if (!dev || !dev->name[0])
		return -EINVAL;

	int fd = open_uapi_socket(dev->name);
	if (fd < 0)
		return fd;

	char line[512];
	int ret = write_all_fd(fd, "set=1\n", 6);
	if (ret < 0)
		goto out;

	if (dev->flags & WGDEVICE_HAS_PRIVATE_KEY) {
		char hex[65];
		wg_key_to_hex(hex, dev->private_key);
		int len = snprintf(line, sizeof(line), "private_key=%s\n", hex);
		if ((ret = write_all_fd(fd, line, (size_t)len)) < 0)
			goto out;
	}
	if (dev->flags & WGDEVICE_HAS_LISTEN_PORT) {
		int len = snprintf(line, sizeof(line), "listen_port=%u\n", dev->listen_port);
		if ((ret = write_all_fd(fd, line, (size_t)len)) < 0)
			goto out;
	}
	if (dev->flags & WGDEVICE_HAS_FWMARK) {
		int len = snprintf(line, sizeof(line), "fwmark=%u\n", dev->fwmark);
		if ((ret = write_all_fd(fd, line, (size_t)len)) < 0)
			goto out;
	}
	if (dev->flags & WGDEVICE_REPLACE_PEERS) {
		if ((ret = write_all_fd(fd, "replace_peers=true\n", 19)) < 0)
			goto out;
	}

	wg_peer *peer;
	wg_for_each_peer(dev, peer) {
		if (!(peer->flags & WGPEER_HAS_PUBLIC_KEY))
			continue;
		char pub_hex[65];
		wg_key_to_hex(pub_hex, peer->public_key);
		int len = snprintf(line, sizeof(line), "public_key=%s\n", pub_hex);
		if ((ret = write_all_fd(fd, line, (size_t)len)) < 0)
			goto out;

		if (peer->flags & WGPEER_REMOVE_ME) {
			if ((ret = write_all_fd(fd, "remove=true\n", 12)) < 0)
				goto out;
			continue;
		}
		if (peer->flags & WGPEER_HAS_PRESHARED_KEY) {
			char psk_hex[65];
			wg_key_to_hex(psk_hex, peer->preshared_key);
			len = snprintf(line, sizeof(line), "preshared_key=%s\n", psk_hex);
			if ((ret = write_all_fd(fd, line, (size_t)len)) < 0)
				goto out;
		}
		if (peer->endpoint.addr.sa_family == AF_INET) {
			char ipbuf[INET_ADDRSTRLEN];
			if (inet_ntop(AF_INET, &peer->endpoint.addr4.sin_addr, ipbuf, sizeof(ipbuf))) {
				len = snprintf(line, sizeof(line), "endpoint=%s:%u\n", ipbuf, ntohs(peer->endpoint.addr4.sin_port));
				if ((ret = write_all_fd(fd, line, (size_t)len)) < 0)
					goto out;
			}
		} else if (peer->endpoint.addr.sa_family == AF_INET6) {
			char ipbuf[INET6_ADDRSTRLEN];
			if (inet_ntop(AF_INET6, &peer->endpoint.addr6.sin6_addr, ipbuf, sizeof(ipbuf))) {
				len = snprintf(line, sizeof(line), "endpoint=[%s]:%u\n", ipbuf, ntohs(peer->endpoint.addr6.sin6_port));
				if ((ret = write_all_fd(fd, line, (size_t)len)) < 0)
					goto out;
			}
		}
		if (peer->flags & WGPEER_HAS_PERSISTENT_KEEPALIVE_INTERVAL) {
			len = snprintf(line, sizeof(line), "persistent_keepalive_interval=%u\n", peer->persistent_keepalive_interval);
			if ((ret = write_all_fd(fd, line, (size_t)len)) < 0)
				goto out;
		}
		if (peer->flags & WGPEER_REPLACE_ALLOWEDIPS) {
			if ((ret = write_all_fd(fd, "replace_allowed_ips=true\n", 25)) < 0)
				goto out;
		}
		wg_allowedip *aip;
		wg_for_each_allowedip(peer, aip) {
			char ipbuf[INET6_ADDRSTRLEN];
			if (aip->family == AF_INET && inet_ntop(AF_INET, &aip->ip4, ipbuf, sizeof(ipbuf))) {
				len = snprintf(line, sizeof(line), "allowed_ip=%s/%u\n", ipbuf, aip->cidr);
				if ((ret = write_all_fd(fd, line, (size_t)len)) < 0)
					goto out;
			} else if (aip->family == AF_INET6 && inet_ntop(AF_INET6, &aip->ip6, ipbuf, sizeof(ipbuf))) {
				len = snprintf(line, sizeof(line), "allowed_ip=%s/%u\n", ipbuf, aip->cidr);
				if ((ret = write_all_fd(fd, line, (size_t)len)) < 0)
					goto out;
			}
		}
	}

	if ((ret = write_all_fd(fd, "\n", 1)) < 0)
		goto out;

	char resp[128];
	ssize_t r = read(fd, resp, sizeof(resp) - 1);
	if (r > 0) {
		resp[r] = '\0';
		int err_num = 0;
		if (sscanf(resp, "errno=%d", &err_num) == 1 && err_num != 0)
			ret = -abs(err_num);
	}

out:
	close(fd);
	return ret;
}

int wg_uapi_get_device(wg_device **out_dev, const char *device_name)
{
	if (!out_dev || !device_name)
		return -EINVAL;
	*out_dev = NULL;

	int fd = open_uapi_socket(device_name);
	if (fd < 0)
		return fd;

	if (write_all_fd(fd, "get=1\n\n", 7) < 0) {
		int err = -errno;
		close(fd);
		return err;
	}

	size_t cap = 8192, len = 0;
	char *buf = malloc(cap);
	if (!buf) {
		close(fd);
		return -ENOMEM;
	}

	for (;;) {
		if (len + 1024 >= cap) {
			cap *= 2;
			char *nbuf = realloc(buf, cap);
			if (!nbuf) {
				free(buf);
				close(fd);
				return -ENOMEM;
			}
			buf = nbuf;
		}
		ssize_t n = read(fd, buf + len, cap - len - 1);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			free(buf);
			close(fd);
			return -errno;
		}
		if (n == 0)
			break;
		len += (size_t)n;
		buf[len] = '\0';
		if (len >= 2 && buf[len - 1] == '\n' && buf[len - 2] == '\n')
			break;
	}
	close(fd);

	wg_device *dev = calloc(1, sizeof(*dev));
	if (!dev) {
		free(buf);
		return -ENOMEM;
	}
	strncpy(dev->name, device_name, IFNAMSIZ - 1);
	dev->ifindex = if_nametoindex(device_name);

	wg_peer *cur_peer = NULL;
	char *saveptr = NULL;
	for (char *line = strtok_r(buf, "\n", &saveptr); line; line = strtok_r(NULL, "\n", &saveptr)) {
		char *eq = strchr(line, '=');
		if (!eq)
			continue;
		*eq = '\0';
		const char *k = line;
		const char *v = eq + 1;

		if (strcmp(k, "private_key") == 0) {
			if (wg_key_from_hex(dev->private_key, v) == 0) {
				dev->flags |= WGDEVICE_HAS_PRIVATE_KEY | WGDEVICE_HAS_PUBLIC_KEY;
				wg_generate_public_key(dev->public_key, dev->private_key);
			}
		} else if (strcmp(k, "listen_port") == 0) {
			dev->listen_port = (uint16_t)atoi(v);
			dev->flags |= WGDEVICE_HAS_LISTEN_PORT;
		} else if (strcmp(k, "fwmark") == 0) {
			dev->fwmark = (uint32_t)strtoul(v, NULL, 10);
			dev->flags |= WGDEVICE_HAS_FWMARK;
		} else if (strcmp(k, "public_key") == 0) {
			wg_peer *p = calloc(1, sizeof(*p));
			if (p && wg_key_from_hex(p->public_key, v) == 0) {
				p->flags |= WGPEER_HAS_PUBLIC_KEY;
				if (!dev->first_peer)
					dev->first_peer = p;
				else
					dev->last_peer->next_peer = p;
				dev->last_peer = p;
				cur_peer = p;
			} else {
				free(p);
			}
		} else if (cur_peer && strcmp(k, "preshared_key") == 0) {
			if (wg_key_from_hex(cur_peer->preshared_key, v) == 0 && !wg_key_is_zero(cur_peer->preshared_key))
				cur_peer->flags |= WGPEER_HAS_PRESHARED_KEY;
		} else if (cur_peer && strcmp(k, "endpoint") == 0) {
			const char *colon = strrchr(v, ':');
			if (colon) {
				char host[128] = { 0 };
				size_t hlen = (size_t)(colon - v);
				if (hlen < sizeof(host)) {
					memcpy(host, v, hlen);
					uint16_t port = (uint16_t)atoi(colon + 1);
					if (inet_pton(AF_INET, host, &cur_peer->endpoint.addr4.sin_addr) == 1) {
						cur_peer->endpoint.addr4.sin_family = AF_INET;
						cur_peer->endpoint.addr4.sin_port = htons(port);
					}
				}
			}
		} else if (cur_peer && strcmp(k, "persistent_keepalive_interval") == 0) {
			cur_peer->persistent_keepalive_interval = (uint16_t)atoi(v);
			cur_peer->flags |= WGPEER_HAS_PERSISTENT_KEEPALIVE_INTERVAL;
		} else if (cur_peer && strcmp(k, "last_handshake_time_sec") == 0) {
			cur_peer->last_handshake_time.tv_sec = strtoll(v, NULL, 10);
		} else if (cur_peer && strcmp(k, "last_handshake_time_nsec") == 0) {
			cur_peer->last_handshake_time.tv_nsec = strtoll(v, NULL, 10);
		} else if (cur_peer && strcmp(k, "rx_bytes") == 0) {
			cur_peer->rx_bytes = strtoull(v, NULL, 10);
		} else if (cur_peer && strcmp(k, "tx_bytes") == 0) {
			cur_peer->tx_bytes = strtoull(v, NULL, 10);
		} else if (cur_peer && strcmp(k, "allowed_ip") == 0) {
			const char *slash = strchr(v, '/');
			if (slash) {
				char ipstr[128] = { 0 };
				size_t iplen = (size_t)(slash - v);
				if (iplen < sizeof(ipstr)) {
					memcpy(ipstr, v, iplen);
					wg_allowedip *aip = calloc(1, sizeof(*aip));
					if (aip) {
						aip->cidr = (uint8_t)atoi(slash + 1);
						if (inet_pton(AF_INET, ipstr, &aip->ip4) == 1) {
							aip->family = AF_INET;
						} else if (inet_pton(AF_INET6, ipstr, &aip->ip6) == 1) {
							aip->family = AF_INET6;
						}
						if (aip->family) {
							if (!cur_peer->first_allowedip)
								cur_peer->first_allowedip = aip;
							else
								cur_peer->last_allowedip->next_allowedip = aip;
							cur_peer->last_allowedip = aip;
						} else {
							free(aip);
						}
					}
				}
			}
		} else if (strcmp(k, "errno") == 0) {
			int err_num = atoi(v);
			if (err_num != 0) {
				wg_free_device(dev);
				free(buf);
				return -abs(err_num);
			}
		}
	}

	free(buf);
	*out_dev = dev;
	return 0;
}

bool wg_iface_exists(const char *ifname)
{
	if (!ifname || !ifname[0])
		return false;
	if (if_nametoindex(ifname) != 0)
		return true;
	char sock_path[256];
	snprintf(sock_path, sizeof(sock_path), "/var/run/wireguard/%s.sock", ifname);
	struct stat st;
	return stat(sock_path, &st) == 0;
}

#ifdef __linux__

/* ============================================================================
 * Linux Kernel Generic Netlink ("wireguard") & RTNetlink Implementation
 * ============================================================================ */

#define WG_GENL_NAME "wireguard"
#define WG_GENL_VERSION 1

enum wg_cmd {
	WG_CMD_GET_DEVICE,
	WG_CMD_SET_DEVICE,
	__WG_CMD_MAX
};

enum wgdevice_attribute {
	WGDEVICE_A_UNSPEC,
	WGDEVICE_A_IFINDEX,
	WGDEVICE_A_IFNAME,
	WGDEVICE_A_PRIVATE_KEY,
	WGDEVICE_A_PUBLIC_KEY,
	WGDEVICE_A_FLAGS,
	WGDEVICE_A_LISTEN_PORT,
	WGDEVICE_A_FWMARK,
	WGDEVICE_A_PEERS,
	__WGDEVICE_A_LAST
};

enum wgpeer_attribute {
	WGPEER_A_UNSPEC,
	WGPEER_A_PUBLIC_KEY,
	WGPEER_A_PRESHARED_KEY,
	WGPEER_A_FLAGS,
	WGPEER_A_ENDPOINT,
	WGPEER_A_PERSISTENT_KEEPALIVE_INTERVAL,
	WGPEER_A_LAST_HANDSHAKE_TIME,
	WGPEER_A_RX_BYTES,
	WGPEER_A_TX_BYTES,
	WGPEER_A_ALLOWEDIPS,
	WGPEER_A_PROTOCOL_VERSION,
	__WGPEER_A_LAST
};

enum wgallowedip_attribute {
	WGALLOWEDIP_A_UNSPEC,
	WGALLOWEDIP_A_FAMILY,
	WGALLOWEDIP_A_IPADDR,
	WGALLOWEDIP_A_CIDR_MASK,
	__WGALLOWEDIP_A_LAST
};

#define NL_BUF_SIZE 32768

static struct nlattr *nl_attr_begin(struct nlmsghdr *nlh, size_t maxlen, uint16_t type)
{
	struct nlattr *nla = (struct nlattr *)((char *)nlh + NLMSG_ALIGN(nlh->nlmsg_len));
	if (NLMSG_ALIGN(nlh->nlmsg_len) + NLA_HDRLEN > maxlen)
		return NULL;
	nla->nla_type = type;
	nla->nla_len = NLA_HDRLEN;
	nlh->nlmsg_len = NLMSG_ALIGN(nlh->nlmsg_len) + NLA_HDRLEN;
	return nla;
}

static void nl_attr_end(struct nlmsghdr *nlh, struct nlattr *nest)
{
	nest->nla_len = (uint16_t)((char *)nlh + NLMSG_ALIGN(nlh->nlmsg_len) - (char *)nest);
}

static int nl_attr_put(struct nlmsghdr *nlh, size_t maxlen, uint16_t type, const void *data, size_t alen)
{
	size_t len = NLA_HDRLEN + alen;
	if (NLMSG_ALIGN(nlh->nlmsg_len) + NLA_ALIGN(len) > maxlen)
		return -EMSGSIZE;
	struct nlattr *nla = (struct nlattr *)((char *)nlh + NLMSG_ALIGN(nlh->nlmsg_len));
	nla->nla_type = type;
	nla->nla_len = (uint16_t)len;
	if (alen && data)
		memcpy((char *)nla + NLA_HDRLEN, data, alen);
	if (NLA_ALIGN(len) > len)
		memset((char *)nla + len, 0, NLA_ALIGN(len) - len);
	nlh->nlmsg_len = NLMSG_ALIGN(nlh->nlmsg_len) + NLA_ALIGN(len);
	return 0;
}

static int nl_transact(int protocol, struct nlmsghdr *nlh)
{
	int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, protocol);
	if (fd < 0)
		return -errno;

	struct sockaddr_nl sa = { .nl_family = AF_NETLINK };
	if (bind(fd, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
		int err = -errno;
		close(fd);
		return err;
	}

	uint32_t seq = (uint32_t)time(NULL) ^ (uint32_t)getpid();
	nlh->nlmsg_seq = seq;
	nlh->nlmsg_flags |= NLM_F_ACK;

	if (send(fd, nlh, nlh->nlmsg_len, 0) < 0) {
		int err = -errno;
		close(fd);
		return err;
	}

	char rbuf[8192];
	int ret = 0;
	ssize_t rlen = recv(fd, rbuf, sizeof(rbuf), 0);
	if (rlen < 0) {
		ret = -errno;
	} else {
		struct nlmsghdr *rnlh = (struct nlmsghdr *)rbuf;
		if (NLMSG_OK(rnlh, (size_t)rlen) && rnlh->nlmsg_type == NLMSG_ERROR) {
			struct nlmsgerr *err = (struct nlmsgerr *)NLMSG_DATA(rnlh);
			ret = err->error;
		}
	}

	close(fd);
	return ret;
}

static int wg_resolve_genl_family_id(void)
{
	int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_GENERIC);
	if (fd < 0)
		return -errno;

	struct sockaddr_nl sa = { .nl_family = AF_NETLINK };
	if (bind(fd, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
		int err = -errno;
		close(fd);
		return err;
	}

	char buf[512];
	memset(buf, 0, sizeof(buf));
	struct nlmsghdr *nlh = (struct nlmsghdr *)buf;
	nlh->nlmsg_len = NLMSG_LENGTH(GENL_HDRLEN);
	nlh->nlmsg_type = GENL_ID_CTRL;
	nlh->nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK;
	nlh->nlmsg_seq = 1;

	struct genlmsghdr *genl = (struct genlmsghdr *)NLMSG_DATA(nlh);
	genl->cmd = CTRL_CMD_GETFAMILY;
	genl->version = 1;

	nl_attr_put(nlh, sizeof(buf), CTRL_ATTR_FAMILY_NAME, WG_GENL_NAME, strlen(WG_GENL_NAME) + 1);

	if (send(fd, nlh, nlh->nlmsg_len, 0) < 0) {
		int err = -errno;
		close(fd);
		return err;
	}

	int family_id = -ENOENT;
	char rbuf[4096];
	ssize_t rlen = recv(fd, rbuf, sizeof(rbuf), 0);
	if (rlen > 0) {
		for (struct nlmsghdr *rnlh = (struct nlmsghdr *)rbuf; NLMSG_OK(rnlh, (size_t)rlen); rnlh = NLMSG_NEXT(rnlh, rlen)) {
			if (rnlh->nlmsg_type == NLMSG_ERROR) {
				struct nlmsgerr *err = (struct nlmsgerr *)NLMSG_DATA(rnlh);
				if (err->error != 0)
					family_id = err->error;
				break;
			}
			if (rnlh->nlmsg_type == GENL_ID_CTRL) {
				struct nlattr *head = (struct nlattr *)((char *)NLMSG_DATA(rnlh) + GENL_HDRLEN);
				int alen = (int)rnlh->nlmsg_len - NLMSG_SPACE(GENL_HDRLEN);
				for (struct nlattr *nla = head; alen >= (int)NLA_HDRLEN && nla->nla_len >= NLA_HDRLEN && (int)nla->nla_len <= alen;
				     alen -= NLA_ALIGN(nla->nla_len), nla = (struct nlattr *)((char *)nla + NLA_ALIGN(nla->nla_len))) {
					if ((nla->nla_type & NLA_TYPE_MASK) == CTRL_ATTR_FAMILY_ID) {
						family_id = *(uint16_t *)((char *)nla + NLA_HDRLEN);
						break;
					}
				}
			}
		}
	}

	close(fd);
	return family_id;
}

int wg_add_device(const char *device_name)
{
	if (!device_name || strlen(device_name) >= IFNAMSIZ)
		return -EINVAL;

	char buf[512];
	memset(buf, 0, sizeof(buf));
	struct nlmsghdr *nlh = (struct nlmsghdr *)buf;
	nlh->nlmsg_len = NLMSG_LENGTH(sizeof(struct ifinfomsg));
	nlh->nlmsg_type = RTM_NEWLINK;
	nlh->nlmsg_flags = NLM_F_REQUEST | NLM_F_CREATE | NLM_F_EXCL | NLM_F_ACK;

	struct ifinfomsg *ifm = (struct ifinfomsg *)NLMSG_DATA(nlh);
	ifm->ifi_family = AF_UNSPEC;

	nl_attr_put(nlh, sizeof(buf), IFLA_IFNAME, device_name, strlen(device_name) + 1);
	struct nlattr *linkinfo = nl_attr_begin(nlh, sizeof(buf), IFLA_LINKINFO);
	nl_attr_put(nlh, sizeof(buf), IFLA_INFO_KIND, "wireguard", strlen("wireguard") + 1);
	nl_attr_end(nlh, linkinfo);

	return nl_transact(NETLINK_ROUTE, nlh);
}

int wg_del_device(const char *device_name)
{
	if (!device_name || strlen(device_name) >= IFNAMSIZ)
		return -EINVAL;

	char buf[512];
	memset(buf, 0, sizeof(buf));
	struct nlmsghdr *nlh = (struct nlmsghdr *)buf;
	nlh->nlmsg_len = NLMSG_LENGTH(sizeof(struct ifinfomsg));
	nlh->nlmsg_type = RTM_DELLINK;
	nlh->nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK;

	struct ifinfomsg *ifm = (struct ifinfomsg *)NLMSG_DATA(nlh);
	ifm->ifi_family = AF_UNSPEC;

	nl_attr_put(nlh, sizeof(buf), IFLA_IFNAME, device_name, strlen(device_name) + 1);
	return nl_transact(NETLINK_ROUTE, nlh);
}

int wg_set_device(wg_device *dev)
{
	if (!dev || (!dev->name[0] && !dev->ifindex))
		return -EINVAL;

	int family_id = wg_resolve_genl_family_id();
	if (family_id < 0) {
		/* Kernel WireGuard netlink family unavailable; try direct userspace UAPI socket */
		return wg_uapi_set_device(dev);
	}

	char *buf = calloc(1, NL_BUF_SIZE);
	if (!buf)
		return -ENOMEM;

	struct nlmsghdr *nlh = (struct nlmsghdr *)buf;
	nlh->nlmsg_len = NLMSG_LENGTH(GENL_HDRLEN);
	nlh->nlmsg_type = (uint16_t)family_id;
	nlh->nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK;

	struct genlmsghdr *genl = (struct genlmsghdr *)NLMSG_DATA(nlh);
	genl->cmd = WG_CMD_SET_DEVICE;
	genl->version = WG_GENL_VERSION;

	if (dev->ifindex)
		nl_attr_put(nlh, NL_BUF_SIZE, WGDEVICE_A_IFINDEX, &dev->ifindex, sizeof(dev->ifindex));
	else
		nl_attr_put(nlh, NL_BUF_SIZE, WGDEVICE_A_IFNAME, dev->name, strlen(dev->name) + 1);

	if (dev->flags & WGDEVICE_HAS_PRIVATE_KEY)
		nl_attr_put(nlh, NL_BUF_SIZE, WGDEVICE_A_PRIVATE_KEY, dev->private_key, sizeof(dev->private_key));
	if (dev->flags & WGDEVICE_HAS_LISTEN_PORT)
		nl_attr_put(nlh, NL_BUF_SIZE, WGDEVICE_A_LISTEN_PORT, &dev->listen_port, sizeof(dev->listen_port));
	if (dev->flags & WGDEVICE_HAS_FWMARK)
		nl_attr_put(nlh, NL_BUF_SIZE, WGDEVICE_A_FWMARK, &dev->fwmark, sizeof(dev->fwmark));
	if (dev->flags & WGDEVICE_REPLACE_PEERS) {
		uint32_t flags = 1U << 0; /* __WGDEVICE_F_REPLACE_PEERS */
		nl_attr_put(nlh, NL_BUF_SIZE, WGDEVICE_A_FLAGS, &flags, sizeof(flags));
	}

	if (dev->first_peer) {
		struct nlattr *peers_nest = nl_attr_begin(nlh, NL_BUF_SIZE, WGDEVICE_A_PEERS | NLA_F_NESTED);
		uint16_t peer_idx = 0;
		wg_peer *peer;
		wg_for_each_peer(dev, peer) {
			struct nlattr *peer_nest = nl_attr_begin(nlh, NL_BUF_SIZE, (++peer_idx) | NLA_F_NESTED);
			if (peer->flags & WGPEER_HAS_PUBLIC_KEY)
				nl_attr_put(nlh, NL_BUF_SIZE, WGPEER_A_PUBLIC_KEY, peer->public_key, sizeof(peer->public_key));
			if (peer->flags & WGPEER_HAS_PRESHARED_KEY)
				nl_attr_put(nlh, NL_BUF_SIZE, WGPEER_A_PRESHARED_KEY, peer->preshared_key, sizeof(peer->preshared_key));

			uint32_t pflags = 0;
			if (peer->flags & WGPEER_REMOVE_ME)
				pflags |= (1U << 0); /* __WGPEER_F_REMOVE_ME */
			if (peer->flags & WGPEER_REPLACE_ALLOWEDIPS)
				pflags |= (1U << 1); /* __WGPEER_F_REPLACE_ALLOWEDIPS */
			if (pflags)
				nl_attr_put(nlh, NL_BUF_SIZE, WGPEER_A_FLAGS, &pflags, sizeof(pflags));

			if (peer->endpoint.addr.sa_family == AF_INET)
				nl_attr_put(nlh, NL_BUF_SIZE, WGPEER_A_ENDPOINT, &peer->endpoint.addr4, sizeof(peer->endpoint.addr4));
			else if (peer->endpoint.addr.sa_family == AF_INET6)
				nl_attr_put(nlh, NL_BUF_SIZE, WGPEER_A_ENDPOINT, &peer->endpoint.addr6, sizeof(peer->endpoint.addr6));

			if (peer->flags & WGPEER_HAS_PERSISTENT_KEEPALIVE_INTERVAL)
				nl_attr_put(nlh, NL_BUF_SIZE, WGPEER_A_PERSISTENT_KEEPALIVE_INTERVAL,
					    &peer->persistent_keepalive_interval, sizeof(peer->persistent_keepalive_interval));

			if (peer->first_allowedip) {
				struct nlattr *aips_nest = nl_attr_begin(nlh, NL_BUF_SIZE, WGPEER_A_ALLOWEDIPS | NLA_F_NESTED);
				uint16_t aip_idx = 0;
				wg_allowedip *aip;
				wg_for_each_allowedip(peer, aip) {
					struct nlattr *aip_nest = nl_attr_begin(nlh, NL_BUF_SIZE, (++aip_idx) | NLA_F_NESTED);
					nl_attr_put(nlh, NL_BUF_SIZE, WGALLOWEDIP_A_FAMILY, &aip->family, sizeof(aip->family));
					if (aip->family == AF_INET)
						nl_attr_put(nlh, NL_BUF_SIZE, WGALLOWEDIP_A_IPADDR, &aip->ip4, sizeof(aip->ip4));
					else if (aip->family == AF_INET6)
						nl_attr_put(nlh, NL_BUF_SIZE, WGALLOWEDIP_A_IPADDR, &aip->ip6, sizeof(aip->ip6));
					nl_attr_put(nlh, NL_BUF_SIZE, WGALLOWEDIP_A_CIDR_MASK, &aip->cidr, sizeof(aip->cidr));
					nl_attr_end(nlh, aip_nest);
				}
				nl_attr_end(nlh, aips_nest);
			}
			nl_attr_end(nlh, peer_nest);
		}
		nl_attr_end(nlh, peers_nest);
	}

	int ret = nl_transact(NETLINK_GENERIC, nlh);
	free(buf);
	if (ret < 0 && (ret == -ENODEV || ret == -ENOENT || ret == -EOPNOTSUPP || ret == -ENOTSUP)) {
		int uret = wg_uapi_set_device(dev);
		if (uret == 0)
			return 0;
	}
	return ret;
}

static void parse_allowedips_nla(wg_peer *peer, struct nlattr *head, int len)
{
	for (struct nlattr *nest = head; len >= (int)NLA_HDRLEN && nest->nla_len >= NLA_HDRLEN && (int)nest->nla_len <= len;
	     len -= NLA_ALIGN(nest->nla_len), nest = (struct nlattr *)((char *)nest + NLA_ALIGN(nest->nla_len))) {
		wg_allowedip *aip = calloc(1, sizeof(*aip));
		if (!aip)
			return;
		struct nlattr *attr = (struct nlattr *)((char *)nest + NLA_HDRLEN);
		int alen = (int)nest->nla_len - NLA_HDRLEN;
		for (; alen >= (int)NLA_HDRLEN && attr->nla_len >= NLA_HDRLEN && (int)attr->nla_len <= alen;
		     alen -= NLA_ALIGN(attr->nla_len), attr = (struct nlattr *)((char *)attr + NLA_ALIGN(attr->nla_len))) {
			uint16_t type = attr->nla_type & NLA_TYPE_MASK;
			void *data = (char *)attr + NLA_HDRLEN;
			size_t dlen = attr->nla_len - NLA_HDRLEN;
			if (type == WGALLOWEDIP_A_FAMILY && dlen == sizeof(uint16_t))
				aip->family = *(uint16_t *)data;
			else if (type == WGALLOWEDIP_A_IPADDR && dlen == sizeof(struct in_addr))
				memcpy(&aip->ip4, data, sizeof(struct in_addr));
			else if (type == WGALLOWEDIP_A_IPADDR && dlen == sizeof(struct in6_addr))
				memcpy(&aip->ip6, data, sizeof(struct in6_addr));
			else if (type == WGALLOWEDIP_A_CIDR_MASK && dlen == sizeof(uint8_t))
				aip->cidr = *(uint8_t *)data;
		}
		if (aip->family) {
			if (!peer->first_allowedip)
				peer->first_allowedip = aip;
			else
				peer->last_allowedip->next_allowedip = aip;
			peer->last_allowedip = aip;
		} else {
			free(aip);
		}
	}
}

static void parse_peers_nla(wg_device *dev, struct nlattr *head, int len)
{
	for (struct nlattr *nest = head; len >= (int)NLA_HDRLEN && nest->nla_len >= NLA_HDRLEN && (int)nest->nla_len <= len;
	     len -= NLA_ALIGN(nest->nla_len), nest = (struct nlattr *)((char *)nest + NLA_ALIGN(nest->nla_len))) {
		wg_peer *peer = calloc(1, sizeof(*peer));
		if (!peer)
			return;
		struct nlattr *attr = (struct nlattr *)((char *)nest + NLA_HDRLEN);
		int alen = (int)nest->nla_len - NLA_HDRLEN;
		for (; alen >= (int)NLA_HDRLEN && attr->nla_len >= NLA_HDRLEN && (int)attr->nla_len <= alen;
		     alen -= NLA_ALIGN(attr->nla_len), attr = (struct nlattr *)((char *)attr + NLA_ALIGN(attr->nla_len))) {
			uint16_t type = attr->nla_type & NLA_TYPE_MASK;
			void *data = (char *)attr + NLA_HDRLEN;
			size_t dlen = attr->nla_len - NLA_HDRLEN;
			if (type == WGPEER_A_PUBLIC_KEY && dlen == sizeof(wg_key)) {
				memcpy(peer->public_key, data, sizeof(wg_key));
				peer->flags |= WGPEER_HAS_PUBLIC_KEY;
			} else if (type == WGPEER_A_PRESHARED_KEY && dlen == sizeof(wg_key)) {
				memcpy(peer->preshared_key, data, sizeof(wg_key));
				if (!wg_key_is_zero(peer->preshared_key))
					peer->flags |= WGPEER_HAS_PRESHARED_KEY;
			} else if (type == WGPEER_A_ENDPOINT && (dlen == sizeof(struct sockaddr_in) || dlen == sizeof(struct sockaddr_in6))) {
				memcpy(&peer->endpoint, data, dlen);
			} else if (type == WGPEER_A_PERSISTENT_KEEPALIVE_INTERVAL && dlen == sizeof(uint16_t)) {
				peer->persistent_keepalive_interval = *(uint16_t *)data;
				peer->flags |= WGPEER_HAS_PERSISTENT_KEEPALIVE_INTERVAL;
			} else if (type == WGPEER_A_LAST_HANDSHAKE_TIME && dlen == sizeof(struct timespec64)) {
				memcpy(&peer->last_handshake_time, data, sizeof(struct timespec64));
			} else if (type == WGPEER_A_RX_BYTES && dlen == sizeof(uint64_t)) {
				peer->rx_bytes = *(uint64_t *)data;
			} else if (type == WGPEER_A_TX_BYTES && dlen == sizeof(uint64_t)) {
				peer->tx_bytes = *(uint64_t *)data;
			} else if (type == WGPEER_A_ALLOWEDIPS) {
				parse_allowedips_nla(peer, (struct nlattr *)data, (int)dlen);
			}
		}
		if (peer->flags & WGPEER_HAS_PUBLIC_KEY) {
			if (!dev->first_peer)
				dev->first_peer = peer;
			else
				dev->last_peer->next_peer = peer;
			dev->last_peer = peer;
		} else {
			free(peer);
		}
	}
}

int wg_get_device(wg_device **out_dev, const char *device_name)
{
	if (!out_dev || !device_name)
		return -EINVAL;
	*out_dev = NULL;

	int family_id = wg_resolve_genl_family_id();
	if (family_id < 0)
		return wg_uapi_get_device(out_dev, device_name);

	int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_GENERIC);
	if (fd < 0)
		return -errno;

	struct sockaddr_nl sa = { .nl_family = AF_NETLINK };
	if (bind(fd, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
		int err = -errno;
		close(fd);
		return err;
	}

	char reqbuf[512];
	memset(reqbuf, 0, sizeof(reqbuf));
	struct nlmsghdr *nlh = (struct nlmsghdr *)reqbuf;
	nlh->nlmsg_len = NLMSG_LENGTH(GENL_HDRLEN);
	nlh->nlmsg_type = (uint16_t)family_id;
	nlh->nlmsg_flags = NLM_F_REQUEST | NLM_F_DUMP | NLM_F_ACK;
	nlh->nlmsg_seq = 1;

	struct genlmsghdr *genl = (struct genlmsghdr *)NLMSG_DATA(nlh);
	genl->cmd = WG_CMD_GET_DEVICE;
	genl->version = WG_GENL_VERSION;

	nl_attr_put(nlh, sizeof(reqbuf), WGDEVICE_A_IFNAME, device_name, strlen(device_name) + 1);

	if (send(fd, nlh, nlh->nlmsg_len, 0) < 0) {
		int err = -errno;
		close(fd);
		return err;
	}

	wg_device *dev = calloc(1, sizeof(*dev));
	if (!dev) {
		close(fd);
		return -ENOMEM;
	}
	strncpy(dev->name, device_name, IFNAMSIZ - 1);

	char *rbuf = malloc(NL_BUF_SIZE);
	if (!rbuf) {
		wg_free_device(dev);
		close(fd);
		return -ENOMEM;
	}

	int ret = 0;
	bool done = false;
	while (!done) {
		ssize_t rlen = recv(fd, rbuf, NL_BUF_SIZE, 0);
		if (rlen < 0) {
			if (errno == EINTR)
				continue;
			ret = -errno;
			break;
		}
		if (rlen == 0)
			break;

		for (struct nlmsghdr *rnlh = (struct nlmsghdr *)rbuf; NLMSG_OK(rnlh, (size_t)rlen); rnlh = NLMSG_NEXT(rnlh, rlen)) {
			if (rnlh->nlmsg_type == NLMSG_DONE) {
				done = true;
				break;
			}
			if (rnlh->nlmsg_type == NLMSG_ERROR) {
				struct nlmsgerr *err = (struct nlmsgerr *)NLMSG_DATA(rnlh);
				ret = err->error;
				done = true;
				break;
			}
			struct nlattr *head = (struct nlattr *)((char *)NLMSG_DATA(rnlh) + GENL_HDRLEN);
			int alen = (int)rnlh->nlmsg_len - NLMSG_SPACE(GENL_HDRLEN);
			for (struct nlattr *attr = head; alen >= (int)NLA_HDRLEN && attr->nla_len >= NLA_HDRLEN && (int)attr->nla_len <= alen;
			     alen -= NLA_ALIGN(attr->nla_len), attr = (struct nlattr *)((char *)attr + NLA_ALIGN(attr->nla_len))) {
				uint16_t type = attr->nla_type & NLA_TYPE_MASK;
				void *data = (char *)attr + NLA_HDRLEN;
				size_t dlen = attr->nla_len - NLA_HDRLEN;
				if (type == WGDEVICE_A_IFINDEX && dlen == sizeof(uint32_t)) {
					dev->ifindex = *(uint32_t *)data;
				} else if (type == WGDEVICE_A_IFNAME && dlen <= IFNAMSIZ) {
					strncpy(dev->name, (const char *)data, IFNAMSIZ - 1);
				} else if (type == WGDEVICE_A_PRIVATE_KEY && dlen == sizeof(wg_key)) {
					memcpy(dev->private_key, data, sizeof(wg_key));
					if (!wg_key_is_zero(dev->private_key))
						dev->flags |= WGDEVICE_HAS_PRIVATE_KEY;
				} else if (type == WGDEVICE_A_PUBLIC_KEY && dlen == sizeof(wg_key)) {
					memcpy(dev->public_key, data, sizeof(wg_key));
					if (!wg_key_is_zero(dev->public_key))
						dev->flags |= WGDEVICE_HAS_PUBLIC_KEY;
				} else if (type == WGDEVICE_A_LISTEN_PORT && dlen == sizeof(uint16_t)) {
					dev->listen_port = *(uint16_t *)data;
					dev->flags |= WGDEVICE_HAS_LISTEN_PORT;
				} else if (type == WGDEVICE_A_FWMARK && dlen == sizeof(uint32_t)) {
					dev->fwmark = *(uint32_t *)data;
					dev->flags |= WGDEVICE_HAS_FWMARK;
				} else if (type == WGDEVICE_A_PEERS) {
					parse_peers_nla(dev, (struct nlattr *)data, (int)dlen);
				}
			}
		}
	}

	free(rbuf);
	close(fd);

	if (ret < 0) {
		wg_free_device(dev);
		if (ret == -ENODEV || ret == -ENOENT || ret == -EOPNOTSUPP || ret == -ENOTSUP)
			return wg_uapi_get_device(out_dev, device_name);
		return ret;
	}
	*out_dev = dev;
	return 0;
}

char *wg_list_device_names(void)
{
	char *names = calloc(1, 4096);
	return names;
}

/* ============================================================================
 * Direct Linux RTNetlink Interface Address, Link State & L3 Route Management
 * ============================================================================ */

int wg_netlink_set_ifaddr4(const char *ifname, const char *cidr)
{
	if (!ifname || !cidr)
		return -EINVAL;

	unsigned int ifindex = if_nametoindex(ifname);
	if (ifindex == 0)
		return -ENODEV;

	char ipstr[64] = { 0 };
	int prefixlen = 32;
	const char *slash = strchr(cidr, '/');
	if (slash) {
		size_t len = (size_t)(slash - cidr);
		if (len >= sizeof(ipstr))
			return -EINVAL;
		memcpy(ipstr, cidr, len);
		prefixlen = atoi(slash + 1);
	} else {
		strncpy(ipstr, cidr, sizeof(ipstr) - 1);
	}

	struct in_addr addr;
	if (inet_pton(AF_INET, ipstr, &addr) != 1 || prefixlen < 0 || prefixlen > 32)
		return -EINVAL;

	char buf[512];
	memset(buf, 0, sizeof(buf));
	struct nlmsghdr *nlh = (struct nlmsghdr *)buf;
	nlh->nlmsg_len = NLMSG_LENGTH(sizeof(struct ifaddrmsg));
	nlh->nlmsg_type = RTM_NEWADDR;
	nlh->nlmsg_flags = NLM_F_REQUEST | NLM_F_CREATE | NLM_F_REPLACE | NLM_F_ACK;

	struct ifaddrmsg *ifa = (struct ifaddrmsg *)NLMSG_DATA(nlh);
	ifa->ifa_family = AF_INET;
	ifa->ifa_prefixlen = (uint8_t)prefixlen;
	ifa->ifa_scope = RT_SCOPE_UNIVERSE;
	ifa->ifa_index = ifindex;

	nl_attr_put(nlh, sizeof(buf), IFA_LOCAL, &addr, sizeof(addr));
	nl_attr_put(nlh, sizeof(buf), IFA_ADDRESS, &addr, sizeof(addr));

	return nl_transact(NETLINK_ROUTE, nlh);
}

int wg_netlink_set_link_up(const char *ifname, int mtu)
{
	if (!ifname)
		return -EINVAL;

	unsigned int ifindex = if_nametoindex(ifname);
	if (ifindex == 0)
		return -ENODEV;

	char buf[512];
	memset(buf, 0, sizeof(buf));
	struct nlmsghdr *nlh = (struct nlmsghdr *)buf;
	nlh->nlmsg_len = NLMSG_LENGTH(sizeof(struct ifinfomsg));
	nlh->nlmsg_type = RTM_NEWLINK;
	nlh->nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK;

	struct ifinfomsg *ifm = (struct ifinfomsg *)NLMSG_DATA(nlh);
	ifm->ifi_family = AF_UNSPEC;
	ifm->ifi_index = (int)ifindex;
	ifm->ifi_flags = IFF_UP;
	ifm->ifi_change = IFF_UP;

	if (mtu > 0) {
		uint32_t mtu_val = (uint32_t)mtu;
		nl_attr_put(nlh, sizeof(buf), IFLA_MTU, &mtu_val, sizeof(mtu_val));
	}

	return nl_transact(NETLINK_ROUTE, nlh);
}

int wg_netlink_add_route4(const char *ifname, const char *cidr, const char *gateway)
{
	if (!ifname || !cidr)
		return -EINVAL;

	unsigned int ifindex = if_nametoindex(ifname);
	if (ifindex == 0)
		return -ENODEV;

	char ipstr[64] = { 0 };
	int prefixlen = 32;
	const char *slash = strchr(cidr, '/');
	if (slash) {
		size_t len = (size_t)(slash - cidr);
		if (len >= sizeof(ipstr))
			return -EINVAL;
		memcpy(ipstr, cidr, len);
		prefixlen = atoi(slash + 1);
	} else {
		strncpy(ipstr, cidr, sizeof(ipstr) - 1);
	}

	struct in_addr dst;
	if (inet_pton(AF_INET, ipstr, &dst) != 1 || prefixlen < 0 || prefixlen > 32)
		return -EINVAL;

	uint32_t mask = (prefixlen == 0) ? 0 : htonl(0xFFFFFFFFu << (32 - prefixlen));
	dst.s_addr &= mask;

	char buf[512];
	memset(buf, 0, sizeof(buf));
	struct nlmsghdr *nlh = (struct nlmsghdr *)buf;
	nlh->nlmsg_len = NLMSG_LENGTH(sizeof(struct rtmsg));
	nlh->nlmsg_type = RTM_NEWROUTE;
	nlh->nlmsg_flags = NLM_F_REQUEST | NLM_F_CREATE | NLM_F_REPLACE | NLM_F_ACK;

	struct rtmsg *rtm = (struct rtmsg *)NLMSG_DATA(nlh);
	rtm->rtm_family = AF_INET;
	rtm->rtm_table = RT_TABLE_MAIN;
	rtm->rtm_protocol = RTPROT_BOOT;
	rtm->rtm_scope = (gateway && gateway[0]) ? RT_SCOPE_UNIVERSE : RT_SCOPE_LINK;
	rtm->rtm_type = RTN_UNICAST;
	rtm->rtm_dst_len = (unsigned char)prefixlen;

	if (prefixlen > 0)
		nl_attr_put(nlh, sizeof(buf), RTA_DST, &dst, sizeof(dst));

	if (gateway && gateway[0]) {
		struct in_addr gw;
		if (inet_pton(AF_INET, gateway, &gw) != 1)
			return -EINVAL;
		nl_attr_put(nlh, sizeof(buf), RTA_GATEWAY, &gw, sizeof(gw));
	}

	uint32_t oif = ifindex;
	nl_attr_put(nlh, sizeof(buf), RTA_OIF, &oif, sizeof(oif));

	return nl_transact(NETLINK_ROUTE, nlh);
}

int wg_netlink_del_route4(const char *ifname, const char *cidr)
{
	if (!ifname || !cidr)
		return -EINVAL;

	unsigned int ifindex = if_nametoindex(ifname);
	if (ifindex == 0)
		return -ENODEV;

	char ipstr[64] = { 0 };
	int prefixlen = 32;
	const char *slash = strchr(cidr, '/');
	if (slash) {
		size_t len = (size_t)(slash - cidr);
		if (len >= sizeof(ipstr))
			return -EINVAL;
		memcpy(ipstr, cidr, len);
		prefixlen = atoi(slash + 1);
	} else {
		strncpy(ipstr, cidr, sizeof(ipstr) - 1);
	}

	struct in_addr dst;
	if (inet_pton(AF_INET, ipstr, &dst) != 1 || prefixlen < 0 || prefixlen > 32)
		return -EINVAL;

	uint32_t mask = (prefixlen == 0) ? 0 : htonl(0xFFFFFFFFu << (32 - prefixlen));
	dst.s_addr &= mask;

	char buf[512];
	memset(buf, 0, sizeof(buf));
	struct nlmsghdr *nlh = (struct nlmsghdr *)buf;
	nlh->nlmsg_len = NLMSG_LENGTH(sizeof(struct rtmsg));
	nlh->nlmsg_type = RTM_DELROUTE;
	nlh->nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK;

	struct rtmsg *rtm = (struct rtmsg *)NLMSG_DATA(nlh);
	rtm->rtm_family = AF_INET;
	rtm->rtm_table = RT_TABLE_MAIN;
	rtm->rtm_dst_len = (unsigned char)prefixlen;

	if (prefixlen > 0)
		nl_attr_put(nlh, sizeof(buf), RTA_DST, &dst, sizeof(dst));

	uint32_t oif = ifindex;
	nl_attr_put(nlh, sizeof(buf), RTA_OIF, &oif, sizeof(oif));

	return nl_transact(NETLINK_ROUTE, nlh);
}

int wg_netlink_list_routes4(const char *ifname, char ***routes_out, size_t *count_out)
{
	if (!ifname || !routes_out || !count_out)
		return -EINVAL;
	*routes_out = NULL;
	*count_out = 0;

	unsigned int target_ifindex = if_nametoindex(ifname);
	if (target_ifindex == 0)
		return 0;

	int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
	if (fd < 0)
		return -errno;

	struct sockaddr_nl sa = { .nl_family = AF_NETLINK };
	if (bind(fd, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
		int err = -errno;
		close(fd);
		return err;
	}

	char reqbuf[256];
	memset(reqbuf, 0, sizeof(reqbuf));
	struct nlmsghdr *nlh = (struct nlmsghdr *)reqbuf;
	nlh->nlmsg_len = NLMSG_LENGTH(sizeof(struct rtmsg));
	nlh->nlmsg_type = RTM_GETROUTE;
	nlh->nlmsg_flags = NLM_F_REQUEST | NLM_F_DUMP;
	nlh->nlmsg_seq = 1;

	struct rtmsg *rtm = (struct rtmsg *)NLMSG_DATA(nlh);
	rtm->rtm_family = AF_INET;
	rtm->rtm_table = RT_TABLE_MAIN;

	if (send(fd, nlh, nlh->nlmsg_len, 0) < 0) {
		int err = -errno;
		close(fd);
		return err;
	}

	char *rbuf = malloc(NL_BUF_SIZE);
	if (!rbuf) {
		close(fd);
		return -ENOMEM;
	}

	char **list = NULL;
	size_t count = 0, cap = 0;
	bool done = false;

	while (!done) {
		ssize_t rlen = recv(fd, rbuf, NL_BUF_SIZE, 0);
		if (rlen < 0) {
			if (errno == EINTR)
				continue;
			break;
		}
		if (rlen == 0)
			break;

		for (struct nlmsghdr *rnlh = (struct nlmsghdr *)rbuf; NLMSG_OK(rnlh, (size_t)rlen); rnlh = NLMSG_NEXT(rnlh, rlen)) {
			if (rnlh->nlmsg_type == NLMSG_DONE || rnlh->nlmsg_type == NLMSG_ERROR) {
				done = true;
				break;
			}
			if (rnlh->nlmsg_type != RTM_NEWROUTE)
				continue;

			struct rtmsg *r = (struct rtmsg *)NLMSG_DATA(rnlh);
			if (r->rtm_family != AF_INET || r->rtm_table != RT_TABLE_MAIN || r->rtm_type != RTN_UNICAST)
				continue;

			struct in_addr dst = { 0 }, gw = { 0 };
			bool has_dst = false, has_gw = false;
			uint32_t oif = 0;

			struct rtattr *rta = RTM_RTA(r);
			int rtalen = (int)RTM_PAYLOAD(rnlh);
			for (; RTA_OK(rta, rtalen); rta = RTA_NEXT(rta, rtalen)) {
				if (rta->rta_type == RTA_DST && RTA_PAYLOAD(rta) == sizeof(struct in_addr)) {
					memcpy(&dst, RTA_DATA(rta), sizeof(dst));
					has_dst = true;
				} else if (rta->rta_type == RTA_GATEWAY && RTA_PAYLOAD(rta) == sizeof(struct in_addr)) {
					memcpy(&gw, RTA_DATA(rta), sizeof(gw));
					has_gw = true;
				} else if (rta->rta_type == RTA_OIF && RTA_PAYLOAD(rta) == sizeof(uint32_t)) {
					oif = *(uint32_t *)RTA_DATA(rta);
				}
			}

			if (oif != target_ifindex)
				continue;

			char dst_str[64] = "default";
			if (has_dst || r->rtm_dst_len > 0) {
				char ipbuf[INET_ADDRSTRLEN];
				inet_ntop(AF_INET, &dst, ipbuf, sizeof(ipbuf));
				if (r->rtm_dst_len == 32)
					snprintf(dst_str, sizeof(dst_str), "%s", ipbuf);
				else
					snprintf(dst_str, sizeof(dst_str), "%s/%u", ipbuf, r->rtm_dst_len);
			}

			char entry[160];
			if (has_gw) {
				char gwbuf[INET_ADDRSTRLEN];
				inet_ntop(AF_INET, &gw, gwbuf, sizeof(gwbuf));
				snprintf(entry, sizeof(entry), "%s via %s dev %s", dst_str, gwbuf, ifname);
			} else {
				snprintf(entry, sizeof(entry), "%s dev %s", dst_str, ifname);
			}

			if (count == cap) {
				size_t ncap = cap ? cap * 2 : 8;
				char **nlist = realloc(list, ncap * sizeof(char *));
				if (!nlist)
					break;
				list = nlist;
				cap = ncap;
			}
			list[count++] = strdup(entry);
		}
	}

	free(rbuf);
	close(fd);
	*routes_out = list;
	*count_out = count;
	return 0;
}

#else /* !__linux__ (macOS / BSD fallback using UAPI socket or ENOSYS) */

int wg_add_device(const char *device_name)
{
	(void)device_name;
	return -ENOSYS;
}

int wg_del_device(const char *device_name)
{
	(void)device_name;
	return -ENOSYS;
}

int wg_set_device(wg_device *dev)
{
	return wg_uapi_set_device(dev);
}

int wg_get_device(wg_device **dev, const char *device_name)
{
	return wg_uapi_get_device(dev, device_name);
}

char *wg_list_device_names(void)
{
	return calloc(1, 16);
}

int wg_netlink_set_ifaddr4(const char *ifname, const char *cidr)
{
	(void)ifname;
	(void)cidr;
	return -ENOSYS;
}

int wg_netlink_set_link_up(const char *ifname, int mtu)
{
	(void)ifname;
	(void)mtu;
	return -ENOSYS;
}

int wg_netlink_add_route4(const char *ifname, const char *cidr, const char *gateway)
{
	(void)ifname;
	(void)cidr;
	(void)gateway;
	return -ENOSYS;
}

int wg_netlink_del_route4(const char *ifname, const char *cidr)
{
	(void)ifname;
	(void)cidr;
	return -ENOSYS;
}

int wg_netlink_list_routes4(const char *ifname, char ***routes_out, size_t *count_out)
{
	(void)ifname;
	if (routes_out)
		*routes_out = NULL;
	if (count_out)
		*count_out = 0;
	return -ENOSYS;
}

#endif /* __linux__ */
