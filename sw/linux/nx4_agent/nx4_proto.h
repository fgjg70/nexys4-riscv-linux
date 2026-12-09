/* ============================================================================
 * sw/linux/nx4_agent/nx4_proto.h — Unified Line-Framed Bridge Transport
 * ----------------------------------------------------------------------------
 * Identical wire protocol over:
 *   1) TCP loopback/host socket ("tcp://127.0.0.1:8765" -> tools/deepseek_bridge.py)
 *   2) Linux serial TTY ("/dev/console", "/dev/ttyS0", "/dev/ttyS1")
 *   3) Direct NS16550A MMIO via /dev/mem ("mmio://0x10006000[@115200]" for future
 *      ESP32 UART1 without requiring a Linux kernel serial driver rebuild)
 *
 * Wire format (UTF-8 escaped single lines):
 *   Client -> Bridge : PING | CONFIG ... | CLEAR | USER <msg> | TRES <id>\t<name>\t<out>
 *   Bridge -> Client : PONG ... | RSN <delta> | TOK <delta> | CALL <id>\t<name>\t<args>
 *                    | DONE <in_tok> <out_tok> <ms> | ERR <msg>
 * ============================================================================ */
#ifndef NX4_PROTO_H
#define NX4_PROTO_H

#ifndef NX4_AGENT_RV32_FREESTANDING
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
typedef SOCKET nx4_sock_t;
#define NX4_INVALID_SOCK INVALID_SOCKET
#else
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <termios.h>
#include <unistd.h>
typedef int nx4_sock_t;
#define NX4_INVALID_SOCK (-1)
static int nx4_fd_wait_readable(int fd, int timeout_ms) {
    struct pollfd pfd = { fd, POLLIN, 0 };
    return (poll(&pfd, 1, timeout_ms) > 0 && (pfd.revents & (POLLIN | POLLERR | POLLHUP | POLLNVAL))) ? 1 : 0;
}
static int nx4_fd_wait_link_or_abort(int link_fd, int stdin_fd, int timeout_ms) {
    struct pollfd pfds[2];
    pfds[0].fd = link_fd;  pfds[0].events = POLLIN; pfds[0].revents = 0;
    pfds[1].fd = stdin_fd; pfds[1].events = POLLIN; pfds[1].revents = 0;
    nfds_t nfds = (stdin_fd >= 0) ? 2 : 1;
    int r = poll(pfds, nfds, timeout_ms);
    if (r <= 0) return 0;
    if (nfds == 2 && (pfds[1].revents & POLLIN)) {
        unsigned char kb[16];
        ssize_t kn = read(stdin_fd, kb, sizeof(kb));
        if (kn > 0) {
            for (ssize_t i = 0; i < kn; i++) {
                if (kb[i] == 0x03u) return -2;
            }
            if (kn == 1 && kb[0] == 0x1Bu) return -2;
        }
    }
    return (pfds[0].revents & (POLLIN | POLLERR | POLLHUP | POLLNVAL)) ? 1 : 0;
}
static void nx4_tty_ensure_cooked_echo(int fd) {
    struct termios t;
    if (tcgetattr(fd, &t) == 0) {
        t.c_iflag |= ICRNL;
#ifdef IUTF8
        t.c_iflag |= IUTF8;
#endif
        t.c_oflag |= OPOST | ONLCR;
        t.c_lflag |= ISIG | ICANON | ECHO | ECHOE | ECHOK;
        t.c_cc[VMIN]  = 1;
        t.c_cc[VTIME] = 0;
        tcsetattr(fd, TCSANOW, &t);
    }
}
static void nx4_tty_set_interrupt_mode(int fd) {
    struct termios t;
    if (tcgetattr(fd, &t) == 0) {
        t.c_lflag &= ~(tcflag_t)(ISIG | ICANON | ECHO);
        t.c_cc[VMIN]  = 0;
        t.c_cc[VTIME] = 0;
        tcsetattr(fd, TCSANOW, &t);
    }
}
#endif
#else
typedef int nx4_sock_t;
#define NX4_INVALID_SOCK (-1)
#endif /* NX4_AGENT_RV32_FREESTANDING */

#define NX4_LINK_NONE 0
#define NX4_LINK_TCP  1
#define NX4_LINK_TTY  2
#define NX4_LINK_MMIO 3
#define NX4_LINK_EXEC 4

#define NX4_RECV_ABORT   (-2)
#define NX4_RECV_TIMEOUT (-3)

typedef struct {
    int        kind;
    int        is_tcp;
    int        connected;
    nx4_sock_t sock;
    int        fd;
    int        tx_fd;
    long       child_pid;
    int        mem_fd;
    volatile uint32_t *uart_mmio;
#if !defined(_WIN32)
    int            has_orig_tio;
    struct termios orig_tio;
#endif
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

static int nx4_is_bridge_frame(const char *line) {
    return (strncmp(line, "PONG ", 5) == 0 ||
            strcmp(line,  "PONG")    == 0 ||
            strncmp(line, "RSN ",  4) == 0 ||
            strncmp(line, "TOK ",  4) == 0 ||
            strncmp(line, "STS ",  4) == 0 ||
            strncmp(line, "CALL ", 5) == 0 ||
            strncmp(line, "DONE ", 5) == 0 ||
            strncmp(line, "ERR ",  4) == 0);
}

#ifndef _WIN32
/* Direct NS16550A (reg-shift=2, reg-io-width=4, 100 MHz) MMIO helpers */
static void nx4_mmio_uart_init(volatile uint32_t *u, uint32_t baud) {
    if (baud < 9600u) baud = 115200u;
    uint32_t div = (100000000u + (baud * 8u)) / (baud * 16u);
    if (div < 1u) div = 1u;
    u[1] = 0x00u;                    /* IER: polling mode */
    u[3] = 0x83u;                    /* LCR: DLAB=1, 8N1 */
    u[0] = div & 0xFFu;              /* DLL */
    u[1] = (div >> 8) & 0xFFu;       /* DLM */
    u[3] = 0x03u;                    /* LCR: DLAB=0, 8N1 */
    u[2] = 0x07u;                    /* FCR: enable + reset RX/TX FIFOs */
}

static void nx4_mmio_uart_tx(volatile uint32_t *u, const char *buf, size_t len) {
    for (size_t i = 0; i < len; i++) {
        while ((u[5] & 0x20u) == 0u) { /* wait LSR.THRE */ }
        u[0] = (uint8_t)buf[i];
    }
}

static int nx4_mmio_uart_rx(volatile uint32_t *u, char *buf, size_t max_len) {
    size_t got = 0;
    while (got == 0) {
        while (got < max_len && (u[5] & 0x01u)) {
            buf[got++] = (char)(u[0] & 0xFFu);
        }
        if (got == 0) {
            usleep(1000);
        }
    }
    return (int)got;
}
#endif

static int nx4_link_open(nx4_link_t *lk, const char *endpoint) {
    memset(lk, 0, sizeof(*lk));
    lk->kind      = NX4_LINK_NONE;
    lk->sock      = NX4_INVALID_SOCK;
    lk->fd        = -1;
    lk->tx_fd     = -1;
    lk->child_pid = -1;
    lk->mem_fd    = -1;
    snprintf(lk->endpoint, sizeof(lk->endpoint), "%s", endpoint ? endpoint : "demo");

    if (!endpoint || strcmp(endpoint, "demo") == 0) {
        return 0; /* offline built-in demo mode */
    }

#ifndef NX4_AGENT_RV32_FREESTANDING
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
        lk->kind      = NX4_LINK_TCP;
        lk->is_tcp    = 1;
        lk->sock      = s;
        lk->connected = 1;
        return 0;
    }
#endif /* !NX4_AGENT_RV32_FREESTANDING */

#ifndef _WIN32
    /* Local standalone Wi-Fi bridge subprocess: --bridge wifi or --bridge exec:/usr/bin/nx4-wifi */
    if (strcmp(endpoint, "wifi") == 0 || strncmp(endpoint, "exec:", 5) == 0) {
        const char *prog = (strcmp(endpoint, "wifi") == 0) ? "/usr/bin/nx4-wifi" : (endpoint + 5);
        int to_ch[2] = { -1, -1 };
        int fr_ch[2] = { -1, -1 };
#ifdef NX4_AGENT_RV32_FREESTANDING
        if (_sc3(SYS_pipe2, (long)to_ch, 0, 0) < 0) return -1;
        if (_sc3(SYS_pipe2, (long)fr_ch, 0, 0) < 0) {
            close(to_ch[0]); close(to_ch[1]);
            return -1;
        }
        long pid = _sc6(SYS_clone, 17, 0, 0, 0, 0, 0);
#else
        if (pipe(to_ch) < 0) return -1;
        if (pipe(fr_ch) < 0) {
            close(to_ch[0]); close(to_ch[1]);
            return -1;
        }
        long pid = (long)fork();
#endif
        if (pid < 0) {
            close(to_ch[0]); close(to_ch[1]);
            close(fr_ch[0]); close(fr_ch[1]);
            return -1;
        }
        if (pid == 0) {
            close(to_ch[1]);
            close(fr_ch[0]);
            dup2(to_ch[0], 0);
            dup2(fr_ch[1], 1);
            int devnull = open("/dev/null", O_WRONLY);
            if (devnull >= 0) {
                dup2(devnull, 2);
                if (devnull > 2) close(devnull);
            }
            if (to_ch[0] > 2) close(to_ch[0]);
            if (fr_ch[1] > 2) close(fr_ch[1]);
            char *argv_c[] = { (char *)"nx4-wifi", (char *)"bridge", NULL };
            char *env_c[]  = { (char *)"PATH=/bin:/sbin:/usr/bin:/usr/sbin", (char *)"HOME=/root", NULL };
#ifdef NX4_AGENT_RV32_FREESTANDING
            _sc3(SYS_execve, (long)prog, (long)argv_c, (long)env_c);
            _sc3(SYS_exit, 127, 0, 0);
#else
            execve(prog, argv_c, env_c);
            _exit(127);
#endif
        }
        close(to_ch[0]);
        close(fr_ch[1]);
        lk->kind      = NX4_LINK_EXEC;
        lk->is_tcp    = 0;
        lk->fd        = fr_ch[0];
        lk->tx_fd     = to_ch[1];
        lk->child_pid = pid;
        lk->connected = 1;
        return 0;
    }

    /* Direct NS16550A MMIO transport: mmio://0x10006000 or mmio://0x10006000@115200 */
    if (strncmp(endpoint, "mmio://", 7) == 0) {
        const char *p = endpoint + 7;
        char *endp = NULL;
        unsigned long phys = strtoul(p, &endp, 0);
        unsigned long baud = 115200ul;
        if (endp && *endp == '@') {
            baud = strtoul(endp + 1, NULL, 10);
        }
        if (phys == 0ul) return -1;
        int mfd = open("/dev/mem", O_RDWR | O_SYNC);
        if (mfd < 0) return -1;
        void *m = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, mfd, (off_t)(phys & ~0xFFFul));
        if (m == MAP_FAILED) {
            close(mfd);
            return -1;
        }
        lk->mem_fd    = mfd;
        lk->uart_mmio = (volatile uint32_t *)((uint8_t *)m + (phys & 0xFFFul));
        nx4_mmio_uart_init(lk->uart_mmio, (uint32_t)baud);
        lk->kind      = NX4_LINK_MMIO;
        lk->is_tcp    = 0;
        lk->connected = 1;
        return 0;
    }

    /* POSIX serial TTY device (e.g. /dev/console on COM9 today, or /dev/ttyS1 for ESP32) */
    int fd = open(endpoint, O_RDWR | O_NOCTTY);
    if (fd < 0) return -1;
    struct termios tio;
    if (tcgetattr(fd, &tio) == 0) {
        lk->orig_tio = tio;
        lk->has_orig_tio = 1;
        cfmakeraw(&tio);
        cfsetispeed(&tio, B115200);
        cfsetospeed(&tio, B115200);
        tio.c_cc[VMIN]  = 1;
        tio.c_cc[VTIME] = 0;
        tcsetattr(fd, TCSANOW, &tio);
    }
    lk->kind      = NX4_LINK_TTY;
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
#ifndef NX4_AGENT_RV32_FREESTANDING
        if (lk->kind == NX4_LINK_TCP && lk->sock != NX4_INVALID_SOCK) {
#ifdef _WIN32
            closesocket(lk->sock);
            WSACleanup();
#else
            close(lk->sock);
#endif
        }
#endif
#ifndef _WIN32
        if (lk->kind == NX4_LINK_TTY && lk->fd >= 0) {
            if (lk->has_orig_tio) {
                tcsetattr(lk->fd, TCSANOW, &lk->orig_tio);
            }
            close(lk->fd);
        } else if (lk->kind == NX4_LINK_EXEC) {
            if (lk->tx_fd >= 0) { close(lk->tx_fd); lk->tx_fd = -1; }
            if (lk->fd >= 0)    { close(lk->fd);    lk->fd    = -1; }
            if (lk->child_pid > 0) {
#ifdef NX4_AGENT_RV32_FREESTANDING
                _sc3(SYS_kill, lk->child_pid, 15, 0);
                uint32_t siginfo[32];
                memset(siginfo, 0, sizeof(siginfo));
                _sc6(SYS_waitid, 1, lk->child_pid, (long)siginfo, 4, 0, 0);
#endif
                lk->child_pid = -1;
            }
        } else if (lk->kind == NX4_LINK_MMIO) {
            if (lk->uart_mmio) {
                munmap((void *)((uintptr_t)lk->uart_mmio & ~(uintptr_t)0xFFF), 4096);
                lk->uart_mmio = NULL;
            }
            if (lk->mem_fd >= 0) {
                close(lk->mem_fd);
                lk->mem_fd = -1;
            }
        }
#endif
    }
    lk->connected = 0;
    lk->kind      = NX4_LINK_NONE;
    lk->sock      = NX4_INVALID_SOCK;
    lk->fd        = -1;
    lk->mem_fd    = -1;
}

static int nx4_link_write_all(nx4_link_t *lk, const char *p, size_t rem) {
#ifndef _WIN32
    if (lk->kind == NX4_LINK_MMIO) {
        nx4_mmio_uart_tx(lk->uart_mmio, p, rem);
        return 0;
    }
#endif
    while (rem > 0) {
        int n = -1;
#ifndef NX4_AGENT_RV32_FREESTANDING
        if (lk->kind == NX4_LINK_TCP) {
            n = (int)send(lk->sock, p, (int)rem, 0);
        }
#endif
#ifndef _WIN32
        if (lk->kind == NX4_LINK_TTY) {
            n = (int)write(lk->fd, p, rem);
        } else if (lk->kind == NX4_LINK_EXEC) {
            n = (int)write(lk->tx_fd, p, rem);
        }
#endif
        if (n <= 0) return -1;
        p   += n;
        rem -= (size_t)n;
    }
    return 0;
}

static int nx4_link_send_line(nx4_link_t *lk, const char *line) {
    if (!lk->connected) return -1;
    if (nx4_link_write_all(lk, line, strlen(line)) != 0) return -1;
    const char nl = '\n';
    return nx4_link_write_all(lk, &nl, 1);
}

static void nx4_link_drain_rx(nx4_link_t *lk) {
    lk->rx_pos = 0;
    lk->rx_len = 0;
#ifndef _WIN32
    if (lk->connected && (lk->kind == NX4_LINK_TTY || lk->kind == NX4_LINK_EXEC) && lk->fd >= 0) {
        char tmp[256];
        for (int k = 0; k < 8; k++) {
            if (!nx4_fd_wait_readable(lk->fd, 30)) break;
            if (read(lk->fd, tmp, sizeof(tmp)) <= 0) break;
        }
    } else if (lk->connected && lk->kind == NX4_LINK_MMIO && lk->uart_mmio) {
        while (lk->uart_mmio[5] & 0x01u) (void)lk->uart_mmio[0];
    }
#endif
}

static int nx4_link_recv_line_ex(nx4_link_t *lk, char *out, size_t out_sz,
                                 int stdin_abort_fd, int timeout_ms) {
    if (!lk->connected) return -1;
#ifndef NX4_AGENT_RV32_FREESTANDING
    int waited_ms = 0;
#endif
    for (;;) {
        size_t pos = 0;
        for (;;) {
            while (lk->rx_pos < lk->rx_len) {
                char c = lk->rx_buf[lk->rx_pos++];
                if (c == '\r') continue;
                if (c == '\n') {
                    out[pos] = 0;
                    goto got_line;
                }
                if (pos + 1 < out_sz) out[pos++] = c;
            }
            int n = -1;
#ifndef NX4_AGENT_RV32_FREESTANDING
            if (lk->kind == NX4_LINK_TCP) {
                n = (int)recv(lk->sock, lk->rx_buf, (int)sizeof(lk->rx_buf), 0);
            }
#endif
#ifndef _WIN32
            if (lk->kind == NX4_LINK_TTY || lk->kind == NX4_LINK_EXEC) {
                if (stdin_abort_fd >= 0 || timeout_ms > 0) {
#ifdef NX4_AGENT_RV32_FREESTANDING
                    uint32_t t0 = nx4_monotonic_ms();
                    uint32_t last_kick = t0;
#endif
                    for (;;) {
                        int st = nx4_fd_wait_link_or_abort(lk->fd, stdin_abort_fd, 200);
                        if (st == -2) return NX4_RECV_ABORT;
                        if (st > 0) break;
#ifdef NX4_AGENT_RV32_FREESTANDING
                        uint32_t now_ms = nx4_monotonic_ms();
                        if (lk->kind == NX4_LINK_TTY && timeout_ms >= 5000 && (uint32_t)(now_ms - last_kick) >= 500u) {
                            /* Trigger Linux hvc_write -> hvc_kick() so khvcd never sleeps into backoff */
                            const char ka = '\n';
                            (void)write(lk->fd, &ka, 1);
                            last_kick = now_ms;
                        }
                        if (timeout_ms > 0 && (uint32_t)(now_ms - t0) >= (uint32_t)timeout_ms)
                            return NX4_RECV_TIMEOUT;
#else
                        waited_ms += 200;
                        if (timeout_ms > 0 && waited_ms >= timeout_ms) return NX4_RECV_TIMEOUT;
#endif
                    }
#ifndef NX4_AGENT_RV32_FREESTANDING
                    waited_ms = 0;
#endif
                }
                n = (int)read(lk->fd, lk->rx_buf, sizeof(lk->rx_buf));
            } else if (lk->kind == NX4_LINK_MMIO) {
                n = nx4_mmio_uart_rx(lk->uart_mmio, lk->rx_buf, sizeof(lk->rx_buf));
            }
#else
            (void)stdin_abort_fd;
            (void)timeout_ms;
            (void)waited_ms;
#endif
            if (n <= 0) return -1;
            lk->rx_pos = 0;
            lk->rx_len = n;
        }
    got_line:
        if (strncmp(out, "@NX4>", 5) == 0) {
            memmove(out, out + 5, strlen(out + 5) + 1);
        }
        if (out[0] == 0) continue;
        /* Ignore non-protocol stray noise on shared UART lines */
        if (lk->kind != NX4_LINK_TCP && !nx4_is_bridge_frame(out)) continue;
        return (int)strlen(out);
    }
}

static inline int nx4_link_recv_line(nx4_link_t *lk, char *out, size_t out_sz) {
    return nx4_link_recv_line_ex(lk, out, out_sz, -1, 0);
}

/* Synchronize UART/ESP32 bridge with periodic PING until PONG arrives (eliminates startup race) */
static int nx4_link_wait_pong(nx4_link_t *lk, int max_sec, char *pong_out, size_t pong_sz) {
    if (!lk->connected) return -1;
    if (lk->kind == NX4_LINK_TCP) return 0;
#ifndef _WIN32
    int rounds = (max_sec > 0) ? (max_sec * 2) : 2;
    for (int r = 0; r < rounds; r++) {
        nx4_link_send_line(lk, "PING");
        if (lk->kind == NX4_LINK_TTY || lk->kind == NX4_LINK_EXEC) {
            if (nx4_fd_wait_readable(lk->fd, (lk->kind == NX4_LINK_EXEC) ? 1500 : 500)) {
                char line[256];
                if (nx4_link_recv_line(lk, line, sizeof(line)) > 0 && strncmp(line, "PONG", 4) == 0) {
                    if (pong_out && pong_sz > 0) snprintf(pong_out, pong_sz, "%s", line);
                    return 0;
                }
            }
        } else if (lk->kind == NX4_LINK_MMIO) {
            for (int ms = 0; ms < 500; ms += 5) {
                if (lk->uart_mmio[5] & 0x01u) {
                    char line[256];
                    if (nx4_link_recv_line(lk, line, sizeof(line)) > 0 && strncmp(line, "PONG", 4) == 0) {
                        if (pong_out && pong_sz > 0) snprintf(pong_out, pong_sz, "%s", line);
                        return 0;
                    }
                }
                usleep(5000);
            }
        }
    }
#else
    (void)max_sec; (void)pong_out; (void)pong_sz;
#endif
    return -1;
}

#endif /* NX4_PROTO_H */
