// See tlsglue.h. The settings are written here once and applied to every context
// (`ending-the-encrypted-connection`: "the versions and settings of the encryption are written
// down and tested, not left to defaults").

#include "tlsglue.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <openssl/err.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>

// TLS 1.3 suites, all AEAD. BoringSSL fixes its own list of the same three and has no call to set
// them.
#define SUITES_13 "TLS_AES_128_GCM_SHA256:TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256"
// TLS 1.2 suites: an ephemeral key exchange and an AEAD cipher, nothing else.
#define SUITES_12                                                                                       \
    "ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:"          \
    "ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305"
// Key exchange groups. The hybrid with ML-KEM comes first where the library has it.
#define GROUPS_PQ "X25519MLKEM768:X25519:P-256:P-384"
#define GROUPS "X25519:P-256:P-384"

struct stls_ctx {
    SSL_CTX *ctx;
    int server;
};

struct stls_conn {
    SSL *ssl;
    int server;
    int alert_received;
    int alert_sent;
    int cert_sent;
    int hello_seen;
    int last_error;
    int eof;
    // The protocol the server side selects, with its length before it.
    uint8_t alpn[34];
    char detail[200];
};

static int g_pq_groups = 0;

const char *stls_library(void) {
#if defined(OPENSSL_IS_BORINGSSL)
    return "BoringSSL";
#elif defined(LIBRESSL_VERSION_TEXT)
    return LIBRESSL_VERSION_TEXT;
#else
    return OpenSSL_version(OPENSSL_VERSION);
#endif
}

const char *stls_settings(void) {
    static char text[640];
    snprintf(text, sizeof text,
             "versions TLS 1.2 to 1.3 (1.3 only towards the computer when asked); TLS 1.3 suites %s%s; "
             "TLS 1.2 suites %s; groups %s; no compression; no renegotiation; no session tickets; no early data; "
             "the host's certificate checked against one file of roots and for the host's name, partial wildcards refused",
             SUITES_13,
#if defined(OPENSSL_IS_BORINGSSL)
             " (fixed by the library)",
#else
             "",
#endif
             SUITES_12, g_pq_groups ? GROUPS_PQ : GROUPS);
    return text;
}

static void last_error_text(char *out, size_t len) {
    unsigned long e = ERR_peek_last_error();
    if (e == 0) {
        snprintf(out, len, "no library error");
        return;
    }
    ERR_error_string_n(e, out, len);
}

static void msg_cb(int write_p, int version, int content_type, const void *buf, size_t len, SSL *ssl, void *arg) {
    (void)version;
    (void)ssl;
    stls_conn *c = arg;
    const unsigned char *p = buf;
    if (content_type == 21 && len >= 2) {
        if (write_p) c->alert_sent = p[1]; else c->alert_received = p[1];
    } else if (content_type == 22 && len >= 1) {
        if (write_p && p[0] == 11) c->cert_sent = 1;
        if (!write_p && p[0] == 1) c->hello_seen = 1;
    }
}

static int alpn_select_cb(SSL *ssl, const unsigned char **out, unsigned char *outlen,
                          const unsigned char *in, unsigned int inlen, void *arg) {
    (void)arg;
    stls_conn *c = SSL_get_ex_data(ssl, 0);
    if (!c || c->alpn[0] == 0) return SSL_TLSEXT_ERR_NOACK;
    // The one protocol decided before the handshake, if the program offers it.
    for (unsigned int i = 0; i < inlen;) {
        unsigned int n = in[i];
        if (i + 1 + n > inlen) break;
        if (n == c->alpn[0] && memcmp(in + i + 1, c->alpn + 1, n) == 0) {
            *out = in + i + 1;
            *outlen = (unsigned char)n;
            return SSL_TLSEXT_ERR_OK;
        }
        i += 1 + n;
    }
    // The program offers protocols and not this one: the handshake fails, as RFC 7301 says.
    return SSL_TLSEXT_ERR_ALERT_FATAL;
}

stls_ctx *stls_ctx_new(int server, const char *roots_pem, int min_tls13, char *err, size_t err_len) {
    SSL_CTX *ctx = SSL_CTX_new(server ? TLS_server_method() : TLS_client_method());
    if (!ctx) {
        last_error_text(err, err_len);
        return NULL;
    }
    int ok = SSL_CTX_set_min_proto_version(ctx, min_tls13 ? TLS1_3_VERSION : TLS1_2_VERSION) &&
             SSL_CTX_set_max_proto_version(ctx, TLS1_3_VERSION) &&
             SSL_CTX_set_cipher_list(ctx, SUITES_12);
#if !defined(OPENSSL_IS_BORINGSSL)
    ok = ok && SSL_CTX_set_ciphersuites(ctx, SUITES_13);
#endif
    if (ok) {
        if (SSL_CTX_set1_groups_list(ctx, GROUPS_PQ) == 1) {
            g_pq_groups = 1;
        } else {
            ERR_clear_error();
            ok = SSL_CTX_set1_groups_list(ctx, GROUPS) == 1;
        }
    }
    if (!ok) {
        last_error_text(err, err_len);
        SSL_CTX_free(ctx);
        return NULL;
    }
    SSL_CTX_set_options(ctx, SSL_OP_NO_COMPRESSION | SSL_OP_NO_TICKET
#ifdef SSL_OP_NO_RENEGOTIATION
                                 | SSL_OP_NO_RENEGOTIATION
#endif
    );
    SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_OFF);
#if !defined(OPENSSL_IS_BORINGSSL) && !defined(LIBRESSL_VERSION_NUMBER)
    // No tickets after a TLS 1.3 handshake either.
    SSL_CTX_set_num_tickets(ctx, 0);
#endif
    if (server) {
        SSL_CTX_set_alpn_select_cb(ctx, alpn_select_cb, NULL);
    } else {
        // Hosts are held to keys and signatures of 112 bits of security at least: no RSA under
        // 2048 bits, no SHA-1 signature.
        SSL_CTX_set_security_level(ctx, 2);
        // Only the roots of this one file. The library's default locations are never loaded.
        if (!roots_pem || SSL_CTX_load_verify_locations(ctx, roots_pem, NULL) != 1) {
            last_error_text(err, err_len);
            SSL_CTX_free(ctx);
            return NULL;
        }
        SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, NULL);
    }
    stls_ctx *out = calloc(1, sizeof *out);
    if (!out) {
        SSL_CTX_free(ctx);
        return NULL;
    }
    out->ctx = ctx;
    out->server = server;
    return out;
}

void stls_ctx_free(stls_ctx *ctx) {
    if (!ctx) return;
    SSL_CTX_free(ctx->ctx);
    free(ctx);
}

static stls_conn *conn_new(stls_ctx *ctx, int fd) {
    stls_conn *c = calloc(1, sizeof *c);
    if (!c) return NULL;
    c->ssl = SSL_new(ctx->ctx);
    if (!c->ssl || SSL_set_fd(c->ssl, fd) != 1) {
        if (c->ssl) SSL_free(c->ssl);
        free(c);
        return NULL;
    }
    c->server = ctx->server;
    c->alert_received = -1;
    c->alert_sent = -1;
    SSL_set_ex_data(c->ssl, 0, c);
    SSL_set_msg_callback(c->ssl, msg_cb);
    SSL_set_msg_callback_arg(c->ssl, c);
    return c;
}

stls_conn *stls_server_new(stls_ctx *ctx, int fd, const uint8_t *leaf, size_t leaf_len,
                           const uint8_t *chain, size_t chain_len, const uint8_t *key, size_t key_len,
                           const char *alpn) {
    stls_conn *c = conn_new(ctx, fd);
    if (!c) return NULL;
    const unsigned char *p = leaf;
    X509 *cert = d2i_X509(NULL, &p, (long)leaf_len);
    p = chain;
    X509 *ca = d2i_X509(NULL, &p, (long)chain_len);
    p = key;
    EVP_PKEY *pkey = d2i_AutoPrivateKey(NULL, &p, (long)key_len);
    int ok = cert && ca && pkey && SSL_use_certificate(c->ssl, cert) == 1 &&
             SSL_use_PrivateKey(c->ssl, pkey) == 1 && SSL_add1_chain_cert(c->ssl, ca) == 1;
    X509_free(cert);
    X509_free(ca);
    EVP_PKEY_free(pkey);
    if (!ok) {
        last_error_text(c->detail, sizeof c->detail);
        stls_free(c);
        return NULL;
    }
    if (alpn && strlen(alpn) < sizeof c->alpn - 1) {
        c->alpn[0] = (uint8_t)strlen(alpn);
        memcpy(c->alpn + 1, alpn, c->alpn[0]);
    }
    SSL_set_accept_state(c->ssl);
    return c;
}

stls_conn *stls_client_new(stls_ctx *ctx, int fd, const char *host, const uint8_t *alpn_wire, size_t alpn_wire_len) {
    stls_conn *c = conn_new(ctx, fd);
    if (!c) return NULL;
    X509_VERIFY_PARAM *param = SSL_get0_param(c->ssl);
    // A certificate with no DNS name is not checked against its common name: the name must be
    // a subject alternative name.
    X509_VERIFY_PARAM_set_hostflags(param, X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS | X509_CHECK_FLAG_NEVER_CHECK_SUBJECT);
    // The name is checked through the verification parameters, the one call every library of the
    // family has under the same name.
    int ok = SSL_set_tlsext_host_name(c->ssl, host) == 1 && X509_VERIFY_PARAM_set1_host(param, host, strlen(host)) == 1;
    // SSL_set_alpn_protos answers 0 when it worked.
    if (ok && alpn_wire_len > 0) ok = SSL_set_alpn_protos(c->ssl, alpn_wire, (unsigned int)alpn_wire_len) == 0;
    if (!ok) {
        stls_free(c);
        return NULL;
    }
    SSL_set_connect_state(c->ssl);
    return c;
}

// Turns the library's answer to a call into the caller's four cases.
static int classify(stls_conn *c, int rc, int want_read, int want_write, int failed) {
    int e = SSL_get_error(c->ssl, rc);
    c->last_error = e;
    if (e == SSL_ERROR_WANT_READ) return want_read;
    if (e == SSL_ERROR_WANT_WRITE) return want_write;
    if (e == SSL_ERROR_SYSCALL && ERR_peek_error() == 0) c->eof = 1;
    last_error_text(c->detail, sizeof c->detail);
#ifdef SSL_R_UNEXPECTED_EOF_WHILE_READING
    if (e == SSL_ERROR_SSL && ERR_GET_REASON(ERR_peek_last_error()) == SSL_R_UNEXPECTED_EOF_WHILE_READING) c->eof = 1;
#endif
    ERR_clear_error();
    return failed;
}

int stls_handshake(stls_conn *c) {
    ERR_clear_error();
    int rc = SSL_do_handshake(c->ssl);
    if (rc == 1) return STLS_DONE;
    return classify(c, rc, STLS_WANT_READ, STLS_WANT_WRITE, STLS_FAILED);
}

int stls_read(stls_conn *c, void *buf, int len) {
    ERR_clear_error();
    int rc = SSL_read(c->ssl, buf, len);
    if (rc > 0) return rc;
    if (SSL_get_error(c->ssl, rc) == SSL_ERROR_ZERO_RETURN) return STLS_IO_END;
    return classify(c, rc, STLS_IO_WANT_READ, STLS_IO_WANT_WRITE, STLS_IO_FAILED);
}

int stls_write(stls_conn *c, const void *buf, int len) {
    ERR_clear_error();
    int rc = SSL_write(c->ssl, buf, len);
    if (rc > 0) return rc;
    return classify(c, rc, STLS_IO_WANT_READ, STLS_IO_WANT_WRITE, STLS_IO_FAILED);
}

int stls_pending(stls_conn *c) { return SSL_pending(c->ssl); }

void stls_shutdown(stls_conn *c) {
    ERR_clear_error();
    SSL_shutdown(c->ssl);
    ERR_clear_error();
}

void stls_free(stls_conn *c) {
    if (!c) return;
    if (c->ssl) SSL_free(c->ssl);
    free(c);
}

void stls_failure(stls_conn *c, stls_fail *out) {
    memset(out, 0, sizeof *out);
    out->ssl_error = c->last_error;
    out->alert_received = c->alert_received;
    out->alert_sent = c->alert_sent;
    out->verify = c->server ? 0 : SSL_get_verify_result(c->ssl);
    out->cert_sent = c->cert_sent;
    out->hello_seen = c->hello_seen;
    out->eof = c->eof;
    snprintf(out->detail, sizeof out->detail, "%s", c->detail);
}

const char *stls_version(stls_conn *c) { return SSL_get_version(c->ssl); }

const char *stls_cipher(stls_conn *c) {
    const SSL_CIPHER *cipher = SSL_get_current_cipher(c->ssl);
    return cipher ? SSL_CIPHER_get_name(cipher) : "";
}

size_t stls_alpn(stls_conn *c, const uint8_t **protocol) {
    unsigned int len = 0;
    SSL_get0_alpn_selected(c->ssl, protocol, &len);
    return len;
}

const char *stls_server_name(stls_conn *c) { return SSL_get_servername(c->ssl, TLSEXT_NAMETYPE_host_name); }

const char *stls_verify_text(long verify) { return X509_verify_cert_error_string(verify); }
