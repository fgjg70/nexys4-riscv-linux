/* ============================================================================
 * sw/linux/nx4_agent/nx4_proto.h — Unified Line-Framed Bridge Transport
 * ----------------------------------------------------------------------------
 * Identical wire protocol over:
 *   1) TCP loopback/host socket ("tcp://127.0.0.1:8765" -> tools/deepseek_bridge.py)
 *   2) Linux serial / ESP32 UART ("/dev/ttyS1" or future UART1 MMIO @ 0x10006000)
 *
 * Wire format (UTF-8 escaped single lines):
 *   Client -> Bridge : PING | CONFIG ... | CLEAR | USER <msg> | TRES <id>\t<name>\t<out>
 *   Bridge -> Client : PONG ... | RSN <delta> | TOK <delta> | CALL <id>\t<name>\t<args>
 *                    | DONE <in_tok> <out_tok> <ms> | ERR <msg>
 * ============================================================================ */
#ifndef NX4_PROTO_H
#define NX4_PROTO_H

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
typedef SOCKET nx4_sock_t;
#define NX4_INVALID_SOCK INVALID_SOCKET
#else
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <termios.h>
#include <unistd.h>
typedef int nx4_sock_t;
#define NX4_INVALID_SOCK (-1)
#endif

typedef struct {
    int        is_tcp;
    int        connected;
    nx4_sock_t sock;
    int        fd;
    char       rx_buf[4096];
    int        rx_pos;
    int        rx_len;
    char       endpoint[128];
} nx4_link_t;

static void nx4_proto_escape(const char *src, char *dst, size_t dst_sz) {
    size_t j = 0;
    for (size_t i = 0; src && src[i] && j + 3 < dst_sz; i++) {
        if (src[i] == '\\')      { dst[j++] = '\\'; dst[j++] = '\\'; }
        else if (src[i] == '\n') { dst[j++] = '\\'; dst[j++] = 'n'; }
        else if (src[i] == '\r') { /* skip CR */ }
        else if (src[i] == '\t') { dst[j++] = '\\'; dst[j++] = 't'; }
        else                     { dst[j++] = src[i]; }
    }
    dst[j] = 0;
}

static void nx4_proto_unescape(const char *src, char *dst, size_t dst_sz) {
    size_t j = 0;
    for (size_t i = 0; src && src[i] && j + 1 < dst_sz; i++) {
        if (src[i] == '\\' && src[i + 1]) {
            i++;
            if      (src[i] == 'n')  dst[j++] = '\n';
            else if (src[i] == 't')  dst[j++] = '\t';
            else if (src[i] == '\\') dst[j++] = '\\';
            else                     dst[j++] = src[i];
        } else {
            dst[j++] = src[i];
        }
    }
    dst[j] = 0;
}

static int nx4_link_open(nx4_link_t *lk, const char *endpoint) {
    memset(lk, 0, sizeof(*lk));
    lk->sock = NX4_INVALID_SOCK;
    lk->fd   = -1;
    snprintf(lk->endpoint, sizeof(lk->endpoint), "%s", endpoint ? endpoint : "demo");

    if (!endpoint || strcmp(endpoint, "demo") == 0) {
        return 0; /* offline built-in demo mode */
    }

    if (strncmp(endpoint, "tcp://", 6) == 0) {
        char host[64] = "127.0.0.1";
        int  port = 8765;
        const char *p = endpoint + 6;
        const char *colon = strchr(p, ':');
        if (colon) {
            size_t hlen = (size_t)(colon - p);
            if (hlen > 0 && hlen < sizeof(host)) {
                memcpy(host, p, hlen);
                host[hlen] = 0;
            }
            port = atoi(colon + 1);
        } else if (*p) {
            snprintf(host, sizeof(host), "%s", p);
        }

#ifdef _WIN32
        WSADATA wsa;
        if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) return -1;
#endif
        nx4_sock_t s = socket(AF_INET, SOCK_STREAM, 0);
        if (s == NX4_INVALID_SOCK) return -1;

        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_family = AF_INET;
        addr.sin_port   = htons((unsigned short)port);
        addr.sin_addr.s_addr = inet_addr(host);

        if (connect(s, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
#ifdef _WIN32
            closesocket(s);
#else
            close(s);
#endif
            return -1;
        }
        lk->is_tcp    = 1;
        lk->sock      = s;
        lk->connected = 1;
        return 0;
    }

#ifndef _WIN32
    /* POSIX serial TTY device (e.g. /dev/ttyS1 connected to ESP32) */
    int fd = open(endpoint, O_RDWR | O_NOCTTY);
    if (fd < 0) return -1;
    struct termios tio;
    if (tcgetattr(fd, &tio) == 0) {
        cfmakeraw(&tio);
        cfsetispeed(&tio, B115200);
        cfsetospeed(&tio, B115200);
        tcsetattr(fd, TCSANOW, &tio);
    }
    lk->is_tcp    = 0;
    lk->fd        = fd;
    lk->connected = 1;
    return 0;
#else
    return -1;
#endif
}

static void nx4_link_close(nx4_link_t *lk) {
    if (lk->connected) {
        if (lk->is_tcp && lk->sock != NX4_INVALID_SOCK) {
#ifdef _WIN32
            closesocket(lk->sock);
            WSACleanup();
#else
            close(lk->sock);
#endif
        } else if (!lk->is_tcp && lk->fd >= 0) {
#ifndef _WIN32
            close(lk->fd);
#endif
        }
    }
    lk->connected = 0;
    lk->sock = NX4_INVALID_SOCK;
    lk->fd   = -1;
}

static int nx4_link_send_line(nx4_link_t *lk, const char *line) {
    if (!lk->connected) return -1;
    size_t len = strlen(line);
    const char *p = line;
    size_t rem = len;
    while (rem > 0) {
        int n = lk->is_tcp ? (int)send(lk->sock, p, (int)rem, 0)
#ifndef _WIN32
                           : (int)write(lk->fd, p, rem);
#else
                           : -1;
#endif
        if (n <= 0) return -1;
        p   += n;
        rem -= (size_t)n;
    }
    const char nl = '\n';
    int n = lk->is_tcp ? (int)send(lk->sock, &nl, 1, 0)
#ifndef _WIN32
                       : (int)write(lk->fd, &nl, 1);
#else
                       : -1;
#endif
    return (n == 1) ? 0 : -1;
}

static int nx4_link_recv_line(nx4_link_t *lk, char *out, size_t out_sz) {
    if (!lk->connected) return -1;
    size_t pos = 0;
    for (;;) {
        while (lk->rx_pos < lk->rx_len) {
            char c = lk->rx_buf[lk->rx_pos++];
            if (c == '\r') continue;
            if (c == '\n') {
                out[pos] = 0;
                return (int)pos;
            }
            if (pos + 1 < out_sz) out[pos++] = c;
        }
        int n = lk->is_tcp ? (int)recv(lk->sock, lk->rx_buf, (int)sizeof(lk->rx_buf), 0)
#ifndef _WIN32
                           : (int)read(lk->fd, lk->rx_buf, sizeof(lk->rx_buf));
#else
                           : -1;
#endif
        if (n <= 0) return -1;
        lk->rx_pos = 0;
        lk->rx_len = n;
    }
}

#endif /* NX4_PROTO_H */
