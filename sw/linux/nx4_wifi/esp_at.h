/* ============================================================================
 * sw/linux/nx4_wifi/esp_at.h
 * Bulletproof ESP-01 / ESP8266EX (AT 1.2.0.0+) TCP & Wi-Fi driver over
 * Nexys 4 DDR UART1 MMIO (0x1000_6000, 256B TX + 4KB BRAM RX FIFO).
 *
 * Key hardening:
 *   1. Exclusive lockfile (/tmp/nx4_wifi.lock) with stale-PID recovery so CLI
 *      commands never silently collide with a running `nx4-wifi bridge`.
 *   2. Dedicated background RX-pump child process during active TCP sessions
 *      draining UART1 RX FIFO every 300 us into a 64 KB Linux kernel pipe,
 *      preventing RX overruns during heavy BearSSL RSA/ECDHE/X.509 math or
 *      SVGA terminal scheduling (even on older 256B bitstreams, and doubly
 *      bulletproof on 4KB BRAM bitstreams!).
 *   3. Unified +IPD,<len>:<raw> / AT-status parser + 32 KB ring buffer.
 *   4. Paced 64B TX bursts so ESP-01's own 128B hardware RX FIFO never overflows.
 * ============================================================================ */
#ifndef NX4_WIFI_ESP_AT_H
#define NX4_WIFI_ESP_AT_H

#include "rt_syscalls.h"

#define ESP_UART1_PHYS 0x10006000u
#define U1_RBR 0
#define U1_THR 0
#define U1_DLL 0
#define U1_IER 1
#define U1_DLM 1
#define U1_IIR 2
#define U1_FCR 2
#define U1_LCR 3
#define U1_MCR 4
#define U1_LSR 5
#define U1_CNT 8   /* {rx_cnt[15:0], tx_cnt[15:0]} */
#define U1_CAP 9   /* 0x4E580100 (256B) or 0x4E581000 (4096B BRAM) */
#define U1_AUX 10  /* [4]=RXD, [3:0]={JD10,JD8,JD7,JD4} */

#define ESP_LOCK_PATH  "/tmp/nx4_wifi.lock"
#define ESP_RING_SIZE  32768u
#define ESP_RING_MASK  (ESP_RING_SIZE - 1u)

#define ESP_RX_ST_TEXT     0
#define ESP_RX_ST_IPD_LEN  1
#define ESP_RX_ST_IPD_DATA 2

typedef struct {
    int                mem_fd;
    volatile uint32_t *u1;
    uint32_t           cap;
    uint32_t           baud;
    int                has_lock;

    /* Dedicated TCP background RX-pump child + 64 KB pipe + shared ovf counter */
    int                pump_fd;
    long               pump_pid;
    volatile uint32_t *ovf_shm;

    /* Unified async +IPD / AT-status parser */
    int                rx_state;
    int                ipd_match;
    uint32_t           ipd_rem;
    char               txt_buf[2048];
    int                txt_len;
    int                got_prompt;    /* '>' seen for CIPSEND */
    int                got_send_ok;   /* "SEND OK" seen */
    int                got_send_fail; /* "SEND FAIL" or "ERROR" seen */
    int                tcp_closed;    /* "CLOSED" seen */
    int                rx_overruns;
    uint32_t           tcp_rx_total;
    uint32_t           tcp_tx_total;

    /* 32 KB TCP payload ring buffer */
    uint8_t            ring[ESP_RING_SIZE];
    uint32_t           r_head;
    uint32_t           r_tail;
} esp_t;

static inline uint32_t esp_ring_avail(const esp_t *e) {
    return (e->r_tail - e->r_head) & ESP_RING_MASK;
}

static inline uint32_t esp_ring_free(const esp_t *e) {
    return (ESP_RING_SIZE - 1u) - esp_ring_avail(e);
}

static int esp_acquire_lock_ex(esp_t *e, int wait_ms, int quiet) {
    if (e->has_lock) return 0;
    uint32_t t0 = rt_monotonic_ms();
    for (;;) {
        int fd = rt_open(ESP_LOCK_PATH, O_WRONLY | O_CREAT | O_EXCL, 0644);
        if (fd >= 0) {
            char pbuf[32];
            int n = rt_snprintf(pbuf, sizeof(pbuf), "%d\n", (int)rt_getpid());
            rt_write_all(fd, pbuf, (size_t)n);
            rt_close(fd);
            e->has_lock = 1;
            return 0;
        }
        /* Check if existing lock owner is still alive */
        int rfd = rt_open(ESP_LOCK_PATH, O_RDONLY, 0);
        long owner = 0;
        if (rfd >= 0) {
            char pbuf[32];
            long r = rt_read(rfd, pbuf, sizeof(pbuf) - 1);
            rt_close(rfd);
            if (r > 0) {
                pbuf[r] = '\0';
                for (int i = 0; pbuf[i] >= '0' && pbuf[i] <= '9'; i++) {
                    owner = owner * 10 + (pbuf[i] - '0');
                }
            }
        }
        if (owner > 1 && rt_kill(owner, 0) == 0) {
            if (wait_ms > 0 && (uint32_t)(rt_monotonic_ms() - t0) < (uint32_t)wait_ms) {
                rt_usleep(50000);
                continue;
            }
            if (!quiet) {
                err_printf("[esp] UART1 正被另一进程占用 (PID %d)，请稍候或退出占用程序\n", (int)owner);
            }
            return -4;
        }
        /* Stale lockfile: unlink and retry */
        rt_unlink(ESP_LOCK_PATH);
    }
}

static int esp_acquire_lock(esp_t *e) {
    return esp_acquire_lock_ex(e, 1500, 0);
}

static void esp_release_lock(esp_t *e) {
    if (e->has_lock) {
        rt_unlink(ESP_LOCK_PATH);
        e->has_lock = 0;
    }
}

static void esp_set_baud(esp_t *e, uint32_t baud) {
    uint32_t div = (100000000u + baud * 8u) / (baud * 16u);
    if (div == 0u) div = 1u;
    e->baud = baud;
    e->u1[U1_IER] = 0u;
    e->u1[U1_LCR] = 0x83u;
    e->u1[U1_DLL] = div & 0xFFu;
    e->u1[U1_DLM] = (div >> 8) & 0xFFu;
    e->u1[U1_LCR] = 0x03u;
    e->u1[U1_FCR] = 0x06u;
    (void)e->u1[U1_LSR];
}

static void esp_tcp_stop_pump(esp_t *e) {
    if (e->pump_pid > 0) {
        rt_kill(e->pump_pid, 9);
        rt_waitpid_reap(e->pump_pid);
        e->pump_pid = -1;
    }
    if (e->pump_fd >= 0) {
        rt_close(e->pump_fd);
        e->pump_fd = -1;
    }
    if (e->ovf_shm) {
        e->rx_overruns += (int)e->ovf_shm[0];
        e->ovf_shm[0] = 0u;
    }
}

static int esp_tcp_start_pump(esp_t *e) {
    esp_tcp_stop_pump(e);
    if (!e->ovf_shm) {
        void *shm = rt_mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
        if (shm != MAP_FAILED) {
            e->ovf_shm = (volatile uint32_t *)shm;
            e->ovf_shm[0] = 0u;
        }
    } else {
        e->ovf_shm[0] = 0u;
    }

    int pfds[2] = { -1, -1 };
    if (rt_pipe2(pfds, O_NONBLOCK) < 0) return -1;
    long parent_pid = rt_getpid();
    long pid = rt_fork();
    if (pid < 0) {
        rt_close(pfds[0]);
        rt_close(pfds[1]);
        return -1;
    }
    if (pid == 0) {
        /* Dedicated RX-drainer child: never blocks on BearSSL crypto! */
        rt_close(pfds[0]);
        uint8_t chunk[512];
        uint32_t idle_ticks = 0u;
        for (;;) {
            int n = 0;
            uint32_t lsr = e->u1[U1_LSR];
            if ((lsr & 2u) && e->ovf_shm) e->ovf_shm[0] = e->ovf_shm[0] + 1u;
            while ((lsr & 1u) && n < (int)sizeof(chunk)) {
                chunk[n++] = (uint8_t)(e->u1[U1_RBR] & 0xFFu);
                lsr = e->u1[U1_LSR];
                if ((lsr & 2u) && e->ovf_shm) e->ovf_shm[0] = e->ovf_shm[0] + 1u;
            }
            if (n > 0) {
                idle_ticks = 0u;
                int off = 0;
                while (off < n) {
                    long w = rt_write(pfds[1], chunk + off, (size_t)(n - off));
                    if (w > 0) {
                        off += (int)w;
                    } else if (w == -11 || w == -4) { /* EAGAIN or EINTR: retry safely */
                        if (rt_kill(parent_pid, 0) != 0) rt_exit_now(0);
                        rt_usleep(300);
                    } else {
                        rt_exit_now(0); /* parent closed pipe */
                    }
                }
            } else {
                if (++idle_ticks >= 100u) {
                    idle_ticks = 0u;
                    if (rt_kill(parent_pid, 0) != 0) rt_exit_now(0);
                }
                rt_usleep(300);
            }
        }
    }
    rt_close(pfds[1]);
    e->pump_fd  = pfds[0];
    e->pump_pid = pid;
    return 0;
}

static int esp_open(esp_t *e) {
    memset(e, 0, sizeof(*e));
    e->mem_fd   = -1;
    e->pump_fd  = -1;
    e->pump_pid = -1;

    int lrc = esp_acquire_lock(e);
    if (lrc != 0) return lrc;

    e->mem_fd = rt_open("/dev/mem", O_RDWR | O_SYNC, 0);
    if (e->mem_fd < 0) {
        esp_release_lock(e);
        return -1;
    }
    void *m = rt_mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, e->mem_fd, (off_t)ESP_UART1_PHYS);
    if (m == MAP_FAILED) {
        rt_close(e->mem_fd);
        e->mem_fd = -1;
        esp_release_lock(e);
        return -2;
    }
    e->u1  = (volatile uint32_t *)m;
    e->cap = e->u1[U1_CAP];
    if ((e->cap & 0xFFFF0000u) != 0x4E580000u) {
        rt_munmap((void *)e->u1, 4096);
        e->u1 = NULL;
        rt_close(e->mem_fd);
        e->mem_fd = -1;
        esp_release_lock(e);
        return -3;
    }
    e->u1[U1_MCR] = 0x00u; /* ESP_RST_N=1, ESP_CH_PD=1 */
    esp_set_baud(e, 115200u);
    return 0;
}

static void esp_close(esp_t *e) {
    esp_tcp_stop_pump(e);
    if (e->ovf_shm) {
        rt_munmap((void *)e->ovf_shm, 4096);
        e->ovf_shm = NULL;
    }
    if (e->u1) {
        rt_munmap((void *)e->u1, 4096);
        e->u1 = NULL;
    }
    if (e->mem_fd >= 0) {
        rt_close(e->mem_fd);
        e->mem_fd = -1;
    }
    esp_release_lock(e);
}

static void esp_tx_raw(esp_t *e, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    for (size_t i = 0; i < len; i++) {
        /* Keep <= 64B in flight so ESP-01's 128B hardware RX FIFO never overflows */
        while ((e->u1[U1_CNT] & 0xFFFFu) >= 64u) {
            rt_usleep(150);
        }
        e->u1[U1_THR] = p[i];
    }
}

static void esp_tx_wait_idle(esp_t *e) {
    uint32_t t0 = rt_monotonic_ms();
    if (e->pump_fd >= 0) {
        /* Avoid touching U1_LSR while RX-pump child owns LSR overrun tracking */
        while (((e->u1[U1_CNT] & 0xFFFFu) != 0u) && (uint32_t)(rt_monotonic_ms() - t0) < 500u) {
            rt_usleep(100);
        }
        rt_usleep(150); /* 1+ byte shift time @ 115200 baud */
        return;
    }
    while (((e->u1[U1_LSR] & 0x40u) == 0u) && (uint32_t)(rt_monotonic_ms() - t0) < 500u) {
        rt_usleep(100);
    }
}

static void esp_tx_str(esp_t *e, const char *s) {
    esp_tx_raw(e, s, strlen(s));
}

static void esp_reset_parser(esp_t *e) {
    e->rx_state      = ESP_RX_ST_TEXT;
    e->ipd_match     = 0;
    e->ipd_rem       = 0;
    e->txt_len       = 0;
    e->txt_buf[0]    = '\0';
    e->got_prompt    = 0;
    e->got_send_ok   = 0;
    e->got_send_fail = 0;
    e->tcp_closed    = 0;
    e->rx_overruns   = 0;
    e->tcp_rx_total  = 0;
    e->tcp_tx_total  = 0;
    e->r_head        = 0;
    e->r_tail        = 0;
    if (e->ovf_shm) e->ovf_shm[0] = 0u;
}

static void esp_drain_hw(esp_t *e) {
    int guard = 8192;
    while ((e->u1[U1_LSR] & 1u) && guard-- > 0) {
        (void)e->u1[U1_RBR];
    }
}

static void esp_check_text_events(esp_t *e) {
    e->txt_buf[e->txt_len] = '\0';
    if (rt_strstr(e->txt_buf, "SEND OK"))   e->got_send_ok = 1;
    if (rt_strstr(e->txt_buf, "SEND FAIL")) e->got_send_fail = 1;
    if (rt_strstr(e->txt_buf, "CLOSED"))    e->tcp_closed = 1;
    if (rt_strstr(e->txt_buf, "ERROR\r") || rt_strstr(e->txt_buf, "ERROR\n")) e->got_send_fail = 1;
}

static void esp_feed_byte(esp_t *e, uint8_t b) {
    static const char k_ipd[5] = { '+', 'I', 'P', 'D', ',' };
    if (e->rx_state == ESP_RX_ST_IPD_DATA) {
        e->ring[e->r_tail] = b;
        e->r_tail = (e->r_tail + 1u) & ESP_RING_MASK;
        e->tcp_rx_total++;
        if (--e->ipd_rem == 0u) {
            e->rx_state  = ESP_RX_ST_TEXT;
            e->ipd_match = 0;
        }
        return;
    }

    if (e->rx_state == ESP_RX_ST_IPD_LEN) {
        if (b >= '0' && b <= '9') {
            e->ipd_rem = e->ipd_rem * 10u + (uint32_t)(b - '0');
            if (e->ipd_rem > 65536u) {
                e->rx_state = ESP_RX_ST_TEXT;
                e->ipd_rem  = 0;
            }
        } else if (b == ':') {
            e->rx_state = (e->ipd_rem > 0u) ? ESP_RX_ST_IPD_DATA : ESP_RX_ST_TEXT;
        } else {
            e->rx_state = ESP_RX_ST_TEXT;
            e->ipd_rem  = 0;
        }
        return;
    }

    if (b == (uint8_t)k_ipd[e->ipd_match]) {
        e->ipd_match++;
        if (e->ipd_match == 5) {
            if (e->txt_len >= 4) e->txt_len -= 4;
            e->txt_buf[e->txt_len] = '\0';
            e->ipd_match = 0;
            e->ipd_rem   = 0;
            e->rx_state  = ESP_RX_ST_IPD_LEN;
            return;
        }
    } else {
        e->ipd_match = (b == '+') ? 1 : 0;
    }

    if (b == '>') e->got_prompt = 1;
    if (e->txt_len < (int)sizeof(e->txt_buf) - 1) {
        e->txt_buf[e->txt_len++] = (char)b;
        e->txt_buf[e->txt_len]   = '\0';
    } else {
        memmove(e->txt_buf, e->txt_buf + sizeof(e->txt_buf) - 512, 511);
        e->txt_len = 511;
        e->txt_buf[e->txt_len++] = (char)b;
        e->txt_buf[e->txt_len]   = '\0';
    }
    if (b == '\n') esp_check_text_events(e);
}

/* Pump all available bytes from either background RX-pump pipe or direct UART1 FIFO */
static int esp_pump_rx(esp_t *e) {
    int got = 0;
    if (e->pump_fd >= 0) {
        if (e->ovf_shm) e->rx_overruns = (int)e->ovf_shm[0];
        uint8_t tmp[512];
        for (;;) {
            uint32_t room = esp_ring_free(e);
            if (room < 16u) break;
            size_t want = (room - 8u < sizeof(tmp)) ? (size_t)(room - 8u) : sizeof(tmp);
            long r = rt_read(e->pump_fd, tmp, want);
            if (r <= 0) break;
            for (long i = 0; i < r; i++) esp_feed_byte(e, tmp[i]);
            got += (int)r;
        }
        return got;
    }
    while (1) {
        uint32_t lsr = e->u1[U1_LSR];
        if (lsr & 2u) e->rx_overruns++;
        if ((lsr & 1u) == 0u) break;
        if (e->rx_state == ESP_RX_ST_IPD_DATA && esp_ring_free(e) < 4u) break;
        esp_feed_byte(e, (uint8_t)(e->u1[U1_RBR] & 0xFFu));
        got++;
    }
    return got;
}

static int esp_at_cmd(esp_t *e, const char *cmd, char *resp, size_t resp_sz, int timeout_ms) {
    esp_tcp_stop_pump(e);
    esp_drain_hw(e);
    if (cmd && cmd[0]) {
        esp_tx_str(e, cmd);
        esp_tx_str(e, "\r\n");
        esp_tx_wait_idle(e);
    }
    size_t n = 0;
    if (resp && resp_sz > 0) resp[0] = '\0';
    uint32_t t0 = rt_monotonic_ms();
    int rc = -1;
    while ((uint32_t)(rt_monotonic_ms() - t0) < (uint32_t)timeout_ms) {
        if (e->u1[U1_LSR] & 1u) {
            while (e->u1[U1_LSR] & 1u) {
                uint8_t b = (uint8_t)(e->u1[U1_RBR] & 0xFFu);
                if (resp && n + 1 < resp_sz) {
                    resp[n++] = (char)b;
                    resp[n]   = '\0';
                }
            }
            if (resp) {
                if (rt_strstr(resp, "\r\nOK\r\n") || rt_strstr(resp, "\nOK\r\n") ||
                    (n >= 4 && strcmp(resp + n - 4, "OK\r\n") == 0)) {
                    rc = 0;
                    break;
                }
                if (rt_strstr(resp, "\r\nERROR\r\n") || rt_strstr(resp, "\nERROR\r\n") ||
                    rt_strstr(resp, "\r\nFAIL\r\n") || rt_strstr(resp, "ALREADY CONNECT")) {
                    rc = rt_strstr(resp, "ALREADY CONNECT") ? 0 : 1;
                    break;
                }
            }
        } else {
            rt_usleep(500);
        }
    }
    return rc;
}

static void esp_hw_reset(esp_t *e) {
    esp_tcp_stop_pump(e);
    e->u1[U1_MCR] = 0x01u;
    rt_usleep(80000);
    e->u1[U1_FCR] = 0x06u;
    (void)e->u1[U1_LSR];
    e->u1[U1_MCR] = 0x00u;
    char tmp[1024];
    size_t n = 0;
    tmp[0] = '\0';
    uint32_t t0 = rt_monotonic_ms();
    while ((uint32_t)(rt_monotonic_ms() - t0) < 2500u) {
        if (e->u1[U1_LSR] & 1u) {
            while (e->u1[U1_LSR] & 1u) {
                uint8_t b = (uint8_t)(e->u1[U1_RBR] & 0xFFu);
                if (n + 1 < sizeof(tmp)) { tmp[n++] = (char)b; tmp[n] = '\0'; }
                else { memmove(tmp, tmp + 512, 511); n = 511; tmp[n++] = (char)b; tmp[n] = '\0'; }
            }
            if (rt_strstr(tmp, "ready\r\n") || rt_strstr(tmp, "WIFI GOT IP")) {
                rt_usleep(120000);
                break;
            }
        } else {
            rt_usleep(1000);
        }
    }
    esp_drain_hw(e);
}

static int esp_ensure_ready(esp_t *e) {
    char resp[512];
    int ok = 0;
    for (int i = 0; i < 3; i++) {
        if (esp_at_cmd(e, "AT", resp, sizeof(resp), 400) == 0) { ok = 1; break; }
        rt_usleep(100000);
    }
    if (!ok) {
        esp_hw_reset(e);
        if (esp_at_cmd(e, "AT", resp, sizeof(resp), 1000) != 0) return -1;
    }
    esp_at_cmd(e, "ATE0", resp, sizeof(resp), 500);
    /* Only set CWMODE=1 if not already STA mode so we never disturb an active Wi-Fi link! */
    if (esp_at_cmd(e, "AT+CWMODE?", resp, sizeof(resp), 600) != 0 || !rt_strstr(resp, "+CWMODE:1")) {
        esp_at_cmd(e, "AT+CWMODE=1", resp, sizeof(resp), 800);
    }
    esp_at_cmd(e, "AT+CIPMUX=0", resp, sizeof(resp), 500);
    esp_at_cmd(e, "AT+CIPMODE=0", resp, sizeof(resp), 500);
    return 0;
}

static int esp_is_wifi_connected(esp_t *e, char *ssid_out, size_t ssid_sz) {
    char resp[512];
    if (ssid_out && ssid_sz > 0) ssid_out[0] = '\0';
    if (esp_at_cmd(e, "AT+CWJAP?", resp, sizeof(resp), 1500) != 0) return 0;
    const char *p = rt_strstr(resp, "+CWJAP:\"");
    if (!p) return 0;
    p += 8;
    if (ssid_out && ssid_sz > 0) {
        size_t i = 0;
        while (*p && *p != '"' && i + 1 < ssid_sz) ssid_out[i++] = *p++;
        ssid_out[i] = '\0';
    }
    if (esp_at_cmd(e, "AT+CIFSR", resp, sizeof(resp), 1200) != 0) return 0;
    if (rt_strstr(resp, "0.0.0.0")) return 0;
    return rt_strstr(resp, "STAIP,\"") ? 1 : 0;
}

static int esp_tcp_close(esp_t *e) {
    char resp[256];
    esp_tcp_stop_pump(e);
    esp_at_cmd(e, "AT+CIPCLOSE", resp, sizeof(resp), 1000);
    esp_reset_parser(e);
    return 0;
}

static int esp_tcp_connect(esp_t *e, const char *host, int port, int timeout_ms) {
    char cmd[256];
    char resp[512];
    esp_tcp_stop_pump(e);
    esp_at_cmd(e, "AT+CIPCLOSE", resp, sizeof(resp), 500);
    esp_reset_parser(e);
    rt_snprintf(cmd, sizeof(cmd), "AT+CIPSTART=\"TCP\",\"%s\",%d", host, port);
    int rc = esp_at_cmd(e, cmd, resp, sizeof(resp), timeout_ms);
    if (rc != 0) {
        err_printf("[esp_tcp] connect %s:%d failed: %s\n", host, port, resp);
        return -1;
    }
    esp_reset_parser(e);
    esp_tcp_start_pump(e);
    return 0;
}

static int esp_tcp_write(esp_t *e, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t sent = 0;
    while (sent < len) {
        esp_pump_rx(e);
        if (e->tcp_closed) return -1;
        size_t chunk = len - sent;
        if (chunk > 1024u) chunk = 1024u;

        e->got_prompt    = 0;
        e->got_send_ok   = 0;
        e->got_send_fail = 0;
        e->txt_len       = 0;
        e->txt_buf[0]    = '\0';

        char cmd[48];
        rt_snprintf(cmd, sizeof(cmd), "AT+CIPSEND=%u\r\n", (unsigned)chunk);
        esp_tx_str(e, cmd);
        esp_tx_wait_idle(e);

        uint32_t t0 = rt_monotonic_ms();
        while (!e->got_prompt) {
            esp_pump_rx(e);
            if (e->got_send_fail || e->tcp_closed) return -1;
            if ((uint32_t)(rt_monotonic_ms() - t0) > 6000u) return -1;
            rt_usleep(300);
        }
        rt_usleep(2000); /* 2ms settle for trailing space after '>' */

        for (size_t i = 0; i < chunk; i++) {
            while ((e->u1[U1_CNT] & 0xFFFFu) >= 64u) {
                esp_pump_rx(e);
                rt_usleep(150);
            }
            e->u1[U1_THR] = p[sent + i];
            if ((i & 31u) == 31u) esp_pump_rx(e);
        }

        t0 = rt_monotonic_ms();
        while (!e->got_send_ok) {
            esp_pump_rx(e);
            if (e->got_send_fail || e->tcp_closed) return -1;
            if ((uint32_t)(rt_monotonic_ms() - t0) > 12000u) return -1;
            rt_usleep(300);
        }
        sent += chunk;
        e->tcp_tx_total += (uint32_t)chunk;
        if (sent < len) {
            /* Give ESP8266 AT 1.2.0.0 lwIP TCP stack brief breathing room between 1KB CIPSEND bursts */
            rt_usleep(12000);
            esp_pump_rx(e);
        }
    }
    return (int)sent;
}

static int esp_tcp_read(esp_t *e, void *buf, size_t len, int timeout_ms) {
    uint8_t *dst = (uint8_t *)buf;
    uint32_t t0 = rt_monotonic_ms();
    for (;;) {
        esp_pump_rx(e);
        uint32_t avail = esp_ring_avail(e);
        if (avail > 0u) {
            size_t take = (avail < len) ? (size_t)avail : len;
            for (size_t i = 0; i < take; i++) {
                dst[i] = e->ring[e->r_head];
                e->r_head = (e->r_head + 1u) & ESP_RING_MASK;
            }
            return (int)take;
        }
        if (e->tcp_closed) return 0;
        if ((uint32_t)(rt_monotonic_ms() - t0) >= (uint32_t)timeout_ms) return -1;
        if (e->pump_fd >= 0) rt_fd_readable(e->pump_fd, 5);
        else                 rt_usleep(400);
    }
}

#endif /* NX4_WIFI_ESP_AT_H */
