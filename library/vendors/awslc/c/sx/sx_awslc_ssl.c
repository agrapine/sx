/*
 * sx-added: the setup and the steps of an AWS-LC session that
 * std/http/tls/awslc.sx calls, over the SSL API of AWS-LC.
 */
#include <openssl/ssl.h>
#include <openssl/bio.h>
#include <openssl/err.h>
#include <openssl/pem.h>
#include <openssl/pool.h>
#include <openssl/x509.h>

#include <errno.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>

/* A context of a server (`server` 1) or of a client: TLS 1.2 or 1.3, and the
 * TLS 1.3 suites with TLS_AES_128_GCM_SHA256 first. A server picks the suite
 * in its own order, and keeps no session cache: a TLS 1.3 client resumes by a
 * session ticket, which the server sends after each handshake. */
SSL_CTX *sx_awslc_ctx_new(int server)
{
    SSL_CTX *ctx = SSL_CTX_new(server ? TLS_server_method() : TLS_client_method());
    if (ctx == NULL) {
        return NULL;
    }
    if (!SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION) ||
        !SSL_CTX_set_ciphersuites(ctx, "TLS_AES_128_GCM_SHA256:TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256")) {
        SSL_CTX_free(ctx);
        return NULL;
    }
    SSL_CTX_set_mode(ctx, SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);
    if (server) {
        SSL_CTX_set_options(ctx, SSL_OP_CIPHER_SERVER_PREFERENCE);
        SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_OFF);
    }
    return ctx;
}

/* Gives `ctx` the PEM certificate chain of the `cert_len` bytes at `cert`
 * (the leaf first) and the PEM private key of the `key_len` bytes at `key`.
 * Gives 0, 1 where a certificate of the chain does not parse, and 2 where
 * the key does not parse or does not match the leaf. */
int sx_awslc_ctx_use_pem(SSL_CTX *ctx, const uint8_t *cert, size_t cert_len, const uint8_t *key, size_t key_len)
{
    BIO *bio = BIO_new_mem_buf(cert, (ossl_ssize_t) cert_len);
    if (bio == NULL) {
        return 1;
    }
    X509 *leaf = PEM_read_bio_X509_AUX(bio, NULL, NULL, NULL);
    if (leaf == NULL) {
        BIO_free(bio);
        ERR_clear_error();
        return 1;
    }
    int ok = SSL_CTX_use_certificate(ctx, leaf);
    X509_free(leaf);
    if (!ok || !SSL_CTX_clear_chain_certs(ctx)) {
        BIO_free(bio);
        ERR_clear_error();
        return 1;
    }
    X509 *above;
    while ((above = PEM_read_bio_X509(bio, NULL, NULL, NULL)) != NULL) {
        if (!SSL_CTX_add0_chain_cert(ctx, above)) {
            X509_free(above);
            BIO_free(bio);
            ERR_clear_error();
            return 1;
        }
    }
    /* The chain ends where no PEM block starts. Any other error is a block
     * that does not parse. */
    uint32_t end = ERR_peek_last_error();
    BIO_free(bio);
    ERR_clear_error();
    if (ERR_GET_LIB(end) != ERR_LIB_PEM || ERR_GET_REASON(end) != PEM_R_NO_START_LINE) {
        return 1;
    }
    bio = BIO_new_mem_buf(key, (ossl_ssize_t) key_len);
    if (bio == NULL) {
        return 2;
    }
    EVP_PKEY *pkey = PEM_read_bio_PrivateKey(bio, NULL, NULL, NULL);
    BIO_free(bio);
    if (pkey == NULL) {
        ERR_clear_error();
        return 2;
    }
    ok = SSL_CTX_use_PrivateKey(ctx, pkey) && SSL_CTX_check_private_key(ctx);
    EVP_PKEY_free(pkey);
    ERR_clear_error();
    return ok ? 0 : 2;
}

/* Adds the PEM certificates of the `len` bytes at `pem` to the trust store of
 * `ctx`. Gives the count of certificates added. */
int sx_awslc_ctx_trust_pem(SSL_CTX *ctx, const uint8_t *pem, size_t len)
{
    BIO *bio = BIO_new_mem_buf(pem, (ossl_ssize_t) len);
    if (bio == NULL) {
        return 0;
    }
    X509_STORE *store = SSL_CTX_get_cert_store(ctx);
    int added = 0;
    X509 *cert;
    while ((cert = PEM_read_bio_X509(bio, NULL, NULL, NULL)) != NULL) {
        if (X509_STORE_add_cert(store, cert)) {
            added++;
        }
        X509_free(cert);
    }
    BIO_free(bio);
    ERR_clear_error();
    return added;
}

/* Sets what `ctx` checks of the peer: 0 nothing, 1 a chain that its trust
 * store and the name of the session verify, 2 a client certificate that its
 * trust store verifies (a client with none fails the handshake). */
void sx_awslc_ctx_verify(SSL_CTX *ctx, int mode)
{
    if (mode == 0) {
        SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, NULL);
    } else if (mode == 1) {
        SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, NULL);
    } else {
        SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT, NULL);
    }
}

/* The protocol of the server's list (ALPN wire format, after its 2-byte
 * big-endian length) that comes first in that list and is in the client's
 * list. A client whose list has none of them fails the handshake with
 * no_application_protocol. */
static int sx_awslc_alpn_select_cb(SSL *ssl, const uint8_t **out, uint8_t *out_len, const uint8_t *in,
                                   unsigned in_len, void *arg)
{
    (void) ssl;
    const uint8_t *ours = (const uint8_t *) arg;
    size_t ours_len = ((size_t) ours[0] << 8) | ours[1];
    ours += 2;
    for (size_t at = 0; at < ours_len; at += 1 + (size_t) ours[at]) {
        uint8_t n = ours[at];
        for (size_t p = 0; p < in_len; p += 1 + (size_t) in[p]) {
            if (in[p] == n && p + 1 + n <= in_len && memcmp(in + p + 1, ours + at + 1, n) == 0) {
                *out = ours + at + 1;
                *out_len = n;
                return SSL_TLSEXT_ERR_OK;
            }
        }
    }
    return SSL_TLSEXT_ERR_ALERT_FATAL;
}

/* Makes the server context `ctx` agree on a protocol of the list at
 * `prefixed` (a 2-byte big-endian length, then the ALPN wire format), which
 * must outlive `ctx`. */
void sx_awslc_ctx_alpn_select(SSL_CTX *ctx, const uint8_t *prefixed)
{
    SSL_CTX_set_alpn_select_cb(ctx, sx_awslc_alpn_select_cb, (void *) prefixed);
}

/* Makes the client context `ctx` offer the protocols of the `len` bytes of
 * ALPN wire format at `wire`. Gives 0 when `ctx` takes them. */
int sx_awslc_ctx_alpn_offer(SSL_CTX *ctx, const uint8_t *wire, size_t len)
{
    return SSL_CTX_set_alpn_protos(ctx, wire, len) == 0 ? 0 : -1;
}

/* Makes the server context `ctx` call `cb` with `arg` for the server_name of
 * each ClientHello. */
void sx_awslc_ctx_sni(SSL_CTX *ctx, int (*cb)(SSL *, int *, void *), void *arg)
{
    SSL_CTX_set_tlsext_servername_callback(ctx, cb);
    SSL_CTX_set_tlsext_servername_arg(ctx, arg);
}

/* Makes the context `dst` verify peers against the trust store of `src`:
 * after a server_name callback moves a session to `dst`, the session verifies
 * against the store of `dst`. */
void sx_awslc_ctx_share_store(SSL_CTX *dst, SSL_CTX *src)
{
    X509_STORE *store = SSL_CTX_get_cert_store(src);
    X509_STORE_up_ref(store);
    SSL_CTX_set_cert_store(dst, store);
}

/* The socket BIO of a session: the descriptor in its data, and sends that
 * raise no SIGPIPE when the peer closed its end (the socket BIO of AWS-LC
 * writes with write(2)). */
static int sx_bio_write(BIO *bio, const char *in, int len)
{
    int fd = (int) (intptr_t) BIO_get_data(bio);
    BIO_clear_retry_flags(bio);
    if (in == NULL || len <= 0) {
        return 0;
    }
    ssize_t n;
    do {
        n = send(fd, in, (size_t) len, MSG_NOSIGNAL);
    } while (n < 0 && errno == EINTR);
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
        BIO_set_retry_write(bio);
    }
    return (int) n;
}

static int sx_bio_read(BIO *bio, char *out, int len)
{
    int fd = (int) (intptr_t) BIO_get_data(bio);
    BIO_clear_retry_flags(bio);
    if (out == NULL || len <= 0) {
        return 0;
    }
    ssize_t n;
    do {
        n = recv(fd, out, (size_t) len, 0);
    } while (n < 0 && errno == EINTR);
    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            BIO_set_retry_read(bio);
        } else {
            /* sx_awslc_step finds a reset by the errno on the queue. */
            ERR_put_error(ERR_LIB_SYS, 0, errno, __FILE__, __LINE__);
        }
    }
    return (int) n;
}

static long sx_bio_ctrl(BIO *bio, int cmd, long num, void *ptr)
{
    (void) bio;
    (void) num;
    (void) ptr;
    return cmd == BIO_CTRL_FLUSH ? 1 : 0;
}

static const BIO_METHOD sx_bio_method = {
    BIO_TYPE_SOCKET, "sx socket", sx_bio_write, sx_bio_read, NULL, NULL, sx_bio_ctrl, NULL, NULL, NULL,
};

/* A session of `ctx` on the socket `fd`, as a server (`server` 1) or as a
 * client. */
SSL *sx_awslc_new(SSL_CTX *ctx, int fd, int server)
{
    SSL *ssl = SSL_new(ctx);
    if (ssl == NULL) {
        return NULL;
    }
    BIO *bio = BIO_new(&sx_bio_method);
    if (bio == NULL) {
        SSL_free(ssl);
        ERR_clear_error();
        return NULL;
    }
    BIO_set_data(bio, (void *) (intptr_t) fd);
    BIO_set_init(bio, 1);
    SSL_set_bio(ssl, bio, bio);
    if (server) {
        SSL_set_accept_state(ssl);
    } else {
        SSL_set_connect_state(ssl);
    }
    SSL_set_shed_handshake_config(ssl, 1);
    return ssl;
}

/* Sets the name that the client session `ssl` sends as its server_name and
 * verifies the server's certificate against: a DNS name, or an IP address,
 * which the session does not send. Gives 0 when `ssl` takes the name. */
int sx_awslc_client_host(SSL *ssl, const char *host)
{
    X509_VERIFY_PARAM *param = SSL_get0_param(ssl);
    if (X509_VERIFY_PARAM_set1_ip_asc(param, host)) {
        return 0;
    }
    ERR_clear_error();
    if (!SSL_set_tlsext_host_name(ssl, host) || !X509_VERIFY_PARAM_set1_host(param, host, strlen(host))) {
        ERR_clear_error();
        return -1;
    }
    return 0;
}

/* Makes the client session `ssl` take the answer of `cb` on the chain that the
 * server sends, in place of a check against its trust store. `cb` finds `arg`
 * by sx_awslc_verify_arg. */
void sx_awslc_verify_with(SSL *ssl, enum ssl_verify_result_t (*cb)(SSL *, uint8_t *), void *arg)
{
    SSL_set_ex_data(ssl, 0, arg);
    SSL_set_custom_verify(ssl, SSL_VERIFY_PEER, cb);
}

/* The `arg` of sx_awslc_verify_with on `ssl`. */
void *sx_awslc_verify_arg(const SSL *ssl)
{
    return SSL_get_ex_data(ssl, 0);
}

/* The DER bytes of certificate `i` of the chain that the peer of `ssl` sent,
 * the peer's own at 0, with their count at `*len`. NULL past the end. */
const uint8_t *sx_awslc_peer_cert(const SSL *ssl, size_t i, size_t *len)
{
    const STACK_OF(CRYPTO_BUFFER) *chain = SSL_get0_peer_certificates(ssl);
    if (chain == NULL || i >= sk_CRYPTO_BUFFER_num(chain)) {
        return NULL;
    }
    const CRYPTO_BUFFER *cert = sk_CRYPTO_BUFFER_value(chain, i);
    *len = CRYPTO_BUFFER_len(cert);
    return CRYPTO_BUFFER_data(cert);
}

/* What the call on `ssl` that gave `ret` needs: 1 the socket readable, 2 the
 * socket writable, 3 the peer closed the session (a close_notify, or the end
 * of the stream in the handshake), 4 the session failed, 5 the peer reset the
 * connection, or ended its stream with no close_notify after the handshake. */
int sx_awslc_step(SSL *ssl, int ret)
{
    int err = SSL_get_error(ssl, ret);
    uint32_t e = ERR_peek_error();
    int step = 4;
    switch (err) {
        case SSL_ERROR_WANT_READ: return 1;
        case SSL_ERROR_WANT_WRITE: return 2;
        case SSL_ERROR_ZERO_RETURN: return 3;
        case SSL_ERROR_SSL:
            if (ERR_GET_LIB(e) == ERR_LIB_SSL && ERR_GET_REASON(e) == SSL_R_UNEXPECTED_EOF_WHILE_READING) {
                step = 5;
            }
            break;
        case SSL_ERROR_SYSCALL:
            if (ret == 0 && e == 0) {
                return 3;
            }
            if (ERR_GET_LIB(e) == ERR_LIB_SYS && ERR_GET_REASON(e) == ECONNRESET) {
                step = 5;
            }
            break;
        default: break;
    }
    ERR_clear_error();
    return step;
}

/* The server_name of the ClientHello of the server session `ssl`, or NULL. */
const char *sx_awslc_servername(const SSL *ssl)
{
    return SSL_get_servername(ssl, TLSEXT_NAMETYPE_host_name);
}

/* The protocol that `ssl` agreed on through ALPN: its length, with its bytes
 * at `*out`. 0 when the session agreed on none. */
size_t sx_awslc_alpn(const SSL *ssl, const uint8_t **out)
{
    unsigned len = 0;
    *out = NULL;
    SSL_get0_alpn_selected(ssl, out, &len);
    return len;
}

/* Sends the close_notify of `ssl`; best effort. */
void sx_awslc_close_notify(SSL *ssl)
{
    if (!SSL_in_init(ssl)) {
        (void) SSL_shutdown(ssl);
    }
    ERR_clear_error();
}
