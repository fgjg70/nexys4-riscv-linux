/* ============================================================================
 * sw/linux/nx4_wifi/tls_client.h
 * Slim BearSSL TLS 1.2 Client over ESP-01 AT TCP (UART1 @ 0x1000_6000)
 * - Runs on 100 MHz RV32IMA Linux (128 MB DDR2) with zero malloc
 * - Supports SNI + ECDHE-RSA/ECDSA + AES-128/256-GCM + ChaCha20-Poly1305
 * - Seeds HMAC-DRBG from Linux /dev/urandom
 * - Uses BearSSL X.509 leaf key decoder (avoids 1970-01-01 RTC expiry error)
 * ============================================================================ */
#ifndef NX4_WIFI_TLS_CLIENT_H
#define NX4_WIFI_TLS_CLIENT_H

#include "bearssl.h"
#include "esp_at.h"

/* ---- Custom X.509 leaf-key decoder (no wall-clock expiry check for RTC-less FPGA) ---- */
typedef struct {
    const br_x509_class     *vtable;
    br_x509_decoder_context  dec;
    int                      cert_idx;
    int                      have_pkey;
    int                      err;
} nx4_x509_ctx_t;

static void x509_na_start_chain(const br_x509_class **ctx, const char *server_name) {
    nx4_x509_ctx_t *xc = (nx4_x509_ctx_t *)ctx;
    (void)server_name;
    xc->cert_idx  = 0;
    xc->have_pkey = 0;
    xc->err       = 0;
}

static void x509_na_start_cert(const br_x509_class **ctx, uint32_t length) {
    nx4_x509_ctx_t *xc = (nx4_x509_ctx_t *)ctx;
    (void)length;
    if (xc->cert_idx == 0) {
        br_x509_decoder_init(&xc->dec, NULL, NULL);
    }
}

static void x509_na_append(const br_x509_class **ctx, const unsigned char *buf, size_t len) {
    nx4_x509_ctx_t *xc = (nx4_x509_ctx_t *)ctx;
    if (xc->cert_idx == 0) {
        br_x509_decoder_push(&xc->dec, buf, len);
    }
}

static void x509_na_end_cert(const br_x509_class **ctx) {
    nx4_x509_ctx_t *xc = (nx4_x509_ctx_t *)ctx;
    if (xc->cert_idx == 0) {
        xc->err = br_x509_decoder_last_error(&xc->dec);
        if (xc->err == 0 && br_x509_decoder_get_pkey(&xc->dec) != NULL) {
            xc->have_pkey = 1;
        }
    }
    xc->cert_idx++;
}

static unsigned x509_na_end_chain(const br_x509_class **ctx) {
    nx4_x509_ctx_t *xc = (nx4_x509_ctx_t *)ctx;
    if (xc->have_pkey) return 0u;
    return xc->err ? (unsigned)xc->err : (unsigned)BR_ERR_X509_EMPTY_CHAIN;
}

static const br_x509_pkey *x509_na_get_pkey(const br_x509_class *const *ctx, unsigned *usages) {
    const nx4_x509_ctx_t *xc = (const nx4_x509_ctx_t *)ctx;
    if (!xc->have_pkey) return NULL;
    if (usages) *usages = BR_KEYTYPE_KEYX | BR_KEYTYPE_SIGN;
    return &xc->dec.pkey;
}

static const br_x509_class k_x509_na_vtable = {
    sizeof(nx4_x509_ctx_t),
    x509_na_start_chain,
    x509_na_start_cert,
    x509_na_append,
    x509_na_end_cert,
    x509_na_end_chain,
    x509_na_get_pkey
};

/* ---- BearSSL TLS 1.2 Client Context ---- */
typedef struct {
    esp_t                 *esp;
    br_ssl_client_context  sc;
    nx4_x509_ctx_t         xc;
    br_sslio_context       ioc;
    unsigned char          iobuf[BR_SSL_BUFSIZE_BIDI];
    int                    read_timeout_ms;
    int                    connected;
} nx4_tls_t;

static int tls_low_read(void *ctx, unsigned char *buf, size_t len) {
    nx4_tls_t *t = (nx4_tls_t *)ctx;
    int r = esp_tcp_read(t->esp, buf, len, t->read_timeout_ms);
    if (r <= 0) return -1;
    return r;
}

static int tls_low_write(void *ctx, const unsigned char *buf, size_t len) {
    nx4_tls_t *t = (nx4_tls_t *)ctx;
    int r = esp_tcp_write(t->esp, buf, len);
    if (r <= 0) return -1;
    return r;
}

static void tls_seed_rng(br_ssl_engine_context *eng) {
    uint8_t seed[32];
    int fd = rt_open("/dev/urandom", O_RDONLY, 0);
    int got = 0;
    if (fd >= 0) {
        long r = rt_read(fd, seed, sizeof(seed));
        if (r > 0) got = (int)r;
        rt_close(fd);
    }
    if (got < 32) {
        /* Fallback mix with monotonic timer */
        uint32_t m = rt_monotonic_ms();
        for (int i = got; i < 32; i++) {
            m = m * 1664525u + 1013904223u;
            seed[i] = (uint8_t)(m >> 24);
        }
    }
    br_ssl_engine_inject_entropy(eng, seed, sizeof(seed));
}

static void tls_init_profile(nx4_tls_t *t) {
    static const uint16_t k_suites[] = {
        BR_TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256,
        BR_TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256,
        BR_TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256,
        BR_TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256,
        BR_TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384,
        BR_TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384,
    };

    br_ssl_client_zero(&t->sc);
    br_ssl_engine_set_versions(&t->sc.eng, BR_TLS12, BR_TLS12);

    t->xc.vtable = &k_x509_na_vtable;
    br_ssl_engine_set_x509(&t->sc.eng, &t->xc.vtable);

    br_ssl_engine_set_suites(&t->sc.eng, k_suites, sizeof(k_suites) / sizeof(k_suites[0]));

    br_ssl_engine_set_hash(&t->sc.eng, br_sha256_ID, &br_sha256_vtable);
    br_ssl_engine_set_hash(&t->sc.eng, br_sha384_ID, &br_sha384_vtable);
    br_ssl_engine_set_hash(&t->sc.eng, br_sha512_ID, &br_sha512_vtable);
    br_ssl_engine_set_hash(&t->sc.eng, br_sha1_ID,   &br_sha1_vtable);

    br_ssl_engine_set_prf_sha256(&t->sc.eng, &br_tls12_sha256_prf);
    br_ssl_engine_set_prf_sha384(&t->sc.eng, &br_tls12_sha384_prf);

    br_ssl_engine_set_ec(&t->sc.eng, &br_ec_all_m31);
    br_ssl_engine_set_ecdsa(&t->sc.eng, &br_ecdsa_i31_vrfy_asn1);
    br_ssl_engine_set_rsavrfy(&t->sc.eng, &br_rsa_i31_pkcs1_vrfy);
    br_ssl_client_set_rsapub(&t->sc, &br_rsa_i31_public);

    br_ssl_engine_set_gcm(&t->sc.eng, &br_sslrec_in_gcm_vtable, &br_sslrec_out_gcm_vtable);
    br_ssl_engine_set_aes_ctr(&t->sc.eng, &br_aes_ct_ctr_vtable);
    br_ssl_engine_set_ghash(&t->sc.eng, &br_ghash_ctmul32);

    br_ssl_engine_set_chapol(&t->sc.eng, &br_sslrec_in_chapol_vtable, &br_sslrec_out_chapol_vtable);
    br_ssl_engine_set_chacha20(&t->sc.eng, &br_chacha20_ct_run);
    br_ssl_engine_set_poly1305(&t->sc.eng, &br_poly1305_ctmul32_run);

    br_ssl_engine_set_buffer(&t->sc.eng, t->iobuf, sizeof(t->iobuf), 1);
    tls_seed_rng(&t->sc.eng);
}

static int nx4_tls_connect(nx4_tls_t *t, esp_t *esp, const char *host, int port) {
    t->esp = esp;
    t->read_timeout_ms = 20000;
    t->connected = 0;

    if (esp_tcp_connect(esp, host, port, 12000) != 0) {
        return -1;
    }
    tls_init_profile(t);
    if (!br_ssl_client_reset(&t->sc, host, 0)) {
        esp_tcp_close(esp);
        return -2;
    }
    br_sslio_init(&t->ioc, &t->sc.eng, tls_low_read, t, tls_low_write, t);

    /* Force handshake completion immediately so errors surface early */
    if (br_sslio_flush(&t->ioc) != 0) {
        int err = br_ssl_engine_last_error(&t->sc.eng);
        err_printf("[tls] handshake failed: bearssl err=%d (tx=%u rx=%u ovf=%d closed=%d)\n",
                   err, t->esp->tcp_tx_total, t->esp->tcp_rx_total,
                   t->esp->rx_overruns, t->esp->tcp_closed);
        esp_tcp_close(esp);
        return -3;
    }
    t->connected = 1;
    return 0;
}

static int nx4_tls_write_all(nx4_tls_t *t, const void *buf, size_t len) {
    if (!t->connected) return -1;
    if (br_sslio_write_all(&t->ioc, buf, len) != 0) return -1;
    return br_sslio_flush(&t->ioc);
}

static int nx4_tls_read(nx4_tls_t *t, void *buf, size_t len, int timeout_ms) {
    if (!t->connected) return -1;
    t->read_timeout_ms = timeout_ms;
    return br_sslio_read(&t->ioc, buf, len);
}

static void nx4_tls_close(nx4_tls_t *t) {
    if (t->connected) {
        t->read_timeout_ms = 1000;
        br_sslio_close(&t->ioc);
        t->connected = 0;
    }
    if (t->esp) {
        esp_tcp_close(t->esp);
    }
}

#endif /* NX4_WIFI_TLS_CLIENT_H */
