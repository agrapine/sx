/*
 * sx-added: Linux kernel TLS (kTLS) for a TLS 1.3 session once its handshake
 * is over. The kernel takes the record crypto of each direction that it
 * accepts the keys of, and the session reads and writes plaintext on its
 * socket in that direction.
 */
#include "common.h"

#include "mbedtls/ssl.h"
#include "mbedtls/platform_util.h"
#include "mbedtls/psa_util.h"
#include "ssl_misc.h"
#include "ssl_tls13_keys.h"

/* The sx side passes a []string as the iovec array of a writev: 64-bit Linux
 * alone has the layout of struct iovec that a string has. */
#if defined(__linux__) && defined(__LP64__)
#include <errno.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>

_Static_assert(sizeof(struct iovec) == 16, "struct iovec has the layout of an sx string");

/* The most iovecs that one sendmsg takes (UIO_MAXIOV). */
#define SX_IOV_MAX 1024

/* linux/tls.h and linux/tcp.h */
#define SX_SOL_TCP 6
#define SX_TCP_ULP 31
#define SX_SOL_TLS 282
#define SX_TLS_TX 1
#define SX_TLS_RX 2
#define SX_TLS_SET_RECORD_TYPE 1
#define SX_TLS_GET_RECORD_TYPE 2
#define SX_TLS_1_3_VERSION 0x0304
#define SX_TLS_CIPHER_AES_GCM_128 51
#define SX_TLS_CIPHER_AES_GCM_256 52
#define SX_TLS_CIPHER_CHACHA20_POLY1305 54
/* RFC 8446, 4 */
#define SX_TLS_HS_KEY_UPDATE 24

/* Writes the tls12_crypto_info of `cipher` (the struct of linux/tls.h) into
 * `out`, and gives its length. */
static size_t sx_ktls_crypto_info(unsigned char *out, int cipher, const unsigned char *key,
                                  size_t key_len, const unsigned char *iv,
                                  const unsigned char *seq)
{
    uint16_t version = SX_TLS_1_3_VERSION;
    uint16_t type = (uint16_t) cipher;
    size_t at = 0;
    memcpy(out + at, &version, 2); at += 2;
    memcpy(out + at, &type, 2); at += 2;
    if (cipher == SX_TLS_CIPHER_CHACHA20_POLY1305) {
        memcpy(out + at, iv, 12); at += 12;
        memcpy(out + at, key, key_len); at += key_len;
    } else {
        memcpy(out + at, iv + 4, 8); at += 8;
        memcpy(out + at, key, key_len); at += key_len;
        memcpy(out + at, iv, 4); at += 4;
    }
    memcpy(out + at, seq, 8); at += 8;
    return at;
}

/* The kernel cipher of the suite of `ssl`, its key length and the PSA hash of
 * its key schedule. Gives 0 where the kernel has no cipher of the suite. */
static int sx_ktls_suite(const mbedtls_ssl_context *ssl, int *cipher, size_t *key_len,
                         psa_algorithm_t *hash_alg)
{
    const mbedtls_ssl_ciphersuite_t *info = mbedtls_ssl_ciphersuite_from_id(ssl->session->ciphersuite);
    if (info == NULL) {
        return 0;
    }
    switch ((mbedtls_cipher_type_t) info->cipher) {
        case MBEDTLS_CIPHER_AES_128_GCM: *cipher = SX_TLS_CIPHER_AES_GCM_128; *key_len = 16; break;
        case MBEDTLS_CIPHER_AES_256_GCM: *cipher = SX_TLS_CIPHER_AES_GCM_256; *key_len = 32; break;
        case MBEDTLS_CIPHER_CHACHA20_POLY1305: *cipher = SX_TLS_CIPHER_CHACHA20_POLY1305; *key_len = 32; break;
        default: return 0;
    }
    *hash_alg = mbedtls_md_psa_alg_from_type((mbedtls_md_type_t) info->mac);
    return 1;
}

/* Gives the kernel the key of the direction `dir` (SX_TLS_RX or SX_TLS_TX) of
 * `ssl`, from the application traffic secret of that direction in
 * ssl->session->app_secrets, with the record sequence number `seq`. Gives 0
 * where the kernel takes the key. */
static int sx_ktls_set_key(mbedtls_ssl_context *ssl, int fd, int dir, const unsigned char *seq)
{
    int cipher;
    size_t key_len;
    psa_algorithm_t hash_alg;
    if (!sx_ktls_suite(ssl, &cipher, &key_len, &hash_alg)) {
        return -1;
    }
    mbedtls_ssl_key_set keys;
    if (mbedtls_ssl_tls13_make_traffic_keys(hash_alg,
                                            ssl->session->app_secrets.client_application_traffic_secret_N,
                                            ssl->session->app_secrets.server_application_traffic_secret_N,
                                            PSA_HASH_LENGTH(hash_alg), key_len, 12, &keys) != 0) {
        mbedtls_platform_zeroize(&keys, sizeof(keys));
        return -1;
    }
    int client = (ssl->conf->endpoint == MBEDTLS_SSL_IS_SERVER) == (dir == SX_TLS_RX);
    unsigned char info[64];
    size_t n = sx_ktls_crypto_info(info, cipher, client ? keys.client_write_key : keys.server_write_key,
                                   key_len, client ? keys.client_write_iv : keys.server_write_iv, seq);
    mbedtls_platform_zeroize(&keys, sizeof(keys));
    int ret = setsockopt(fd, SX_SOL_TLS, dir, info, (socklen_t) n);
    mbedtls_platform_zeroize(info, sizeof(info));
    return ret;
}

/* Moves the application traffic secret of the direction `dir` of `ssl` to its
 * next generation (RFC 8446, 7.2), and gives the kernel the key of that
 * secret with the record sequence number 0. Gives 0 where the kernel takes
 * the key. */
static int sx_ktls_rekey(mbedtls_ssl_context *ssl, int fd, int dir)
{
    int cipher;
    size_t key_len;
    psa_algorithm_t hash_alg;
    if (!sx_ktls_suite(ssl, &cipher, &key_len, &hash_alg)) {
        return -1;
    }
    int client = (ssl->conf->endpoint == MBEDTLS_SSL_IS_SERVER) == (dir == SX_TLS_RX);
    unsigned char *secret = client ? ssl->session->app_secrets.client_application_traffic_secret_N
                                   : ssl->session->app_secrets.server_application_traffic_secret_N;
    size_t len = PSA_HASH_LENGTH(hash_alg);
    unsigned char next[MBEDTLS_TLS1_3_MD_MAX_SIZE];
    if (mbedtls_ssl_tls13_hkdf_expand_label(hash_alg, secret, len,
                                            MBEDTLS_SSL_TLS1_3_LBL_WITH_LEN(traffic_upd),
                                            NULL, 0, next, len) != 0) {
        mbedtls_platform_zeroize(next, sizeof(next));
        return -1;
    }
    memcpy(secret, next, len);
    mbedtls_platform_zeroize(next, sizeof(next));
    static const unsigned char zero[8] = { 0 };
    return sx_ktls_set_key(ssl, fd, dir, zero);
}

/* Gives the kernel the record crypto of `ssl`, whose socket is `fd`: the
 * receiving direction first, then the sending one. Gives 0 where the kernel
 * takes neither (no tls module, TLS 1.2, a suite the kernel has no cipher
 * of, or input that mbedTLS read and did not give), 1 where it takes the
 * receiving direction alone, and 3 where it takes both. With 3, the session
 * frees its record buffers: only mbedtls_ssl_free,
 * mbedtls_ssl_get_alpn_protocol and the sx_mbedtls_ktls functions may take it
 * then. */
int sx_mbedtls_ssl_ktls_offload(mbedtls_ssl_context *ssl, int fd)
{
    if (ssl->tls_version != MBEDTLS_SSL_VERSION_TLS1_3 || ssl->session == NULL ||
        !mbedtls_ssl_is_handshake_over(ssl) || mbedtls_ssl_check_pending(ssl) != 0 ||
        ssl->out_left != 0) {
        return 0;
    }
    int cipher;
    size_t key_len;
    psa_algorithm_t hash_alg;
    if (!sx_ktls_suite(ssl, &cipher, &key_len, &hash_alg)) {
        return 0;
    }
    int taken = 0;
    if (setsockopt(fd, SX_SOL_TCP, SX_TCP_ULP, "tls", 3) == 0 &&
        sx_ktls_set_key(ssl, fd, SX_TLS_RX, ssl->in_ctr) == 0) {
        taken = 1;
        if (sx_ktls_set_key(ssl, fd, SX_TLS_TX, ssl->cur_out_ctr) == 0) {
            taken = 3;
        }
    }
    if (taken == 3) {
        if (ssl->in_buf != NULL) {
            mbedtls_zeroize_and_free(ssl->in_buf, ssl->in_buf_len);
        }
        if (ssl->out_buf != NULL) {
            mbedtls_zeroize_and_free(ssl->out_buf, ssl->out_buf_len);
        }
        ssl->in_buf = NULL;
        ssl->out_buf = NULL;
        ssl->in_buf_len = 0;
        ssl->out_buf_len = 0;
        ssl->in_hdr = ssl->in_ctr = ssl->in_len = ssl->in_iv = ssl->in_msg = NULL;
        ssl->out_hdr = ssl->out_ctr = ssl->out_len = ssl->out_iv = ssl->out_msg = NULL;
    }
    return taken;
}

/* Sends a record of the type `type` that holds the `len` bytes at `data` on
 * the kTLS socket `fd`. Gives the bytes sent, or -1 with errno. */
static ssize_t sx_ktls_send_record(int fd, unsigned char type, const unsigned char *data, size_t len,
                                   int flags)
{
    union {
        struct cmsghdr align;
        char buf[CMSG_SPACE(sizeof(unsigned char))];
    } ctl;
    struct iovec iov = { .iov_base = (void *) data, .iov_len = len };
    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    memset(&ctl, 0, sizeof(ctl));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = ctl.buf;
    msg.msg_controllen = sizeof(ctl.buf);
    struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
    cmsg->cmsg_level = SX_SOL_TLS;
    cmsg->cmsg_type = SX_TLS_SET_RECORD_TYPE;
    cmsg->cmsg_len = CMSG_LEN(sizeof(unsigned char));
    *CMSG_DATA(cmsg) = type;
    ssize_t n;
    do {
        n = sendmsg(fd, &msg, flags);
    } while (n < 0 && errno == EINTR);
    return n;
}

/* Sends a KeyUpdate on the kTLS socket `fd` of `ssl`, whose request_update is
 * `request` (1 asks the peer for a KeyUpdate of its own), and gives the kernel
 * the next sending key of `ssl`. Gives 0 when both are done, 2 where the
 * socket takes no bytes (nothing is sent then), and -1 where the send or the
 * new key fails. */
int sx_mbedtls_ktls_key_update(mbedtls_ssl_context *ssl, int fd, int request)
{
    unsigned char message[5] = { SX_TLS_HS_KEY_UPDATE, 0, 0, 1, request ? 1 : 0 };
    ssize_t n = sx_ktls_send_record(fd, MBEDTLS_SSL_MSG_HANDSHAKE, message, sizeof(message),
                                    MSG_NOSIGNAL | MSG_DONTWAIT);
    if (n < 0) {
        return (errno == EAGAIN || errno == EWOULDBLOCK) ? 2 : -1;
    }
    if (n != (ssize_t) sizeof(message)) {
        return -1;
    }
    return sx_ktls_rekey(ssl, fd, SX_TLS_TX) == 0 ? 0 : -1;
}

/* Reads the record of a type other than application data that a read of the
 * kTLS socket `fd` of `ssl` failed on with EIO. Gives:
 *   0 for a close_notify alert, or the end of the stream;
 *   1 for handshake messages that need no answer: a NewSessionTicket, which
 *     the session takes no action on, or a KeyUpdate that asks for no update,
 *     after which the kernel decrypts with the next key of the peer;
 *   2 where the read would block;
 *   3 for a KeyUpdate that asks for an update, after which the kernel decrypts
 *     with the next key of the peer: the session owes the peer a KeyUpdate
 *     (sx_mbedtls_ktls_key_update) before its next application data;
 *   -1 for any other record, a malformed message, a key the kernel refuses,
 *     or a failed read. */
int sx_mbedtls_ktls_control_record(mbedtls_ssl_context *ssl, int fd)
{
    /* A record holds up to 2^14 bytes of plaintext (RFC 8446, 5.1). */
    unsigned char data[16384];
    union {
        struct cmsghdr align;
        char buf[CMSG_SPACE(sizeof(unsigned char))];
    } ctl;
    struct iovec iov = { .iov_base = data, .iov_len = sizeof(data) };
    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    memset(&ctl, 0, sizeof(ctl));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = ctl.buf;
    msg.msg_controllen = sizeof(ctl.buf);
    ssize_t n;
    do {
        n = recvmsg(fd, &msg, 0);
    } while (n < 0 && errno == EINTR);
    if (n < 0) {
        return (errno == EAGAIN || errno == EWOULDBLOCK) ? 2 : -1;
    }
    struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
    if (n == 0 && cmsg == NULL) {
        return 0;
    }
    if (cmsg == NULL || cmsg->cmsg_len < CMSG_LEN(sizeof(unsigned char)) || cmsg->cmsg_level != SX_SOL_TLS ||
        cmsg->cmsg_type != SX_TLS_GET_RECORD_TYPE || (msg.msg_flags & MSG_CTRUNC) != 0 ||
        (msg.msg_flags & MSG_TRUNC) != 0) {
        return -1;
    }
    unsigned char type = *CMSG_DATA(cmsg);
    if (type == MBEDTLS_SSL_MSG_ALERT) {
        return (n == 2 && data[1] == MBEDTLS_SSL_ALERT_MSG_CLOSE_NOTIFY) ? 0 : -1;
    }
    if (type != MBEDTLS_SSL_MSG_HANDSHAKE || n == 0) {
        return -1;
    }
    /* A handshake message ends in the record that holds it: one that spans
     * records is malformed here. A KeyUpdate ends its record (RFC 8446, 5.1). */
    size_t at = 0;
    while (at < (size_t) n) {
        if ((size_t) n - at < 4) {
            return -1;
        }
        size_t len = ((size_t) data[at + 1] << 16) | ((size_t) data[at + 2] << 8) | data[at + 3];
        if ((size_t) n - at - 4 < len) {
            return -1;
        }
        unsigned char kind = data[at];
        at += 4 + len;
        if (kind == MBEDTLS_SSL_HS_NEW_SESSION_TICKET) {
            continue;
        }
        if (kind != SX_TLS_HS_KEY_UPDATE || len != 1 || at != (size_t) n) {
            return -1;
        }
        unsigned char request = data[at - 1];
        if (request > 1 || sx_ktls_rekey(ssl, fd, SX_TLS_RX) != 0) {
            return -1;
        }
        return request == 1 ? 3 : 1;
    }
    return 1;
}

/* Sends a close_notify alert on the kTLS socket `fd`; best effort. */
void sx_mbedtls_ktls_close_notify(int fd)
{
    unsigned char alert[2] = { MBEDTLS_SSL_ALERT_LEVEL_WARNING, MBEDTLS_SSL_ALERT_MSG_CLOSE_NOTIFY };
    (void) sx_ktls_send_record(fd, MBEDTLS_SSL_MSG_ALERT, alert, sizeof(alert), MSG_NOSIGNAL | MSG_DONTWAIT);
}

/* Writes the first `n` byte ranges at `parts` (each a pointer and a length,
 * the layout of struct iovec), at most SX_IOV_MAX of them, on the kTLS socket
 * `fd` as one sendmsg. Gives the bytes written, or -1 with errno. */
int64_t sx_mbedtls_ktls_writev(int fd, const struct iovec *parts, int n)
{
    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = (struct iovec *) parts;
    msg.msg_iovlen = (size_t) (n > SX_IOV_MAX ? SX_IOV_MAX : n);
    ssize_t r;
    do {
        r = sendmsg(fd, &msg, MSG_NOSIGNAL);
    } while (r < 0 && errno == EINTR);
    return (int64_t) r;
}

#else

int sx_mbedtls_ssl_ktls_offload(mbedtls_ssl_context *ssl, int fd)
{
    (void) ssl;
    (void) fd;
    return 0;
}

int sx_mbedtls_ktls_control_record(mbedtls_ssl_context *ssl, int fd)
{
    (void) ssl;
    (void) fd;
    return -1;
}

int sx_mbedtls_ktls_key_update(mbedtls_ssl_context *ssl, int fd, int request)
{
    (void) ssl;
    (void) fd;
    (void) request;
    return -1;
}

void sx_mbedtls_ktls_close_notify(int fd)
{
    (void) fd;
}

int64_t sx_mbedtls_ktls_writev(int fd, const void *parts, int n)
{
    (void) fd;
    (void) parts;
    (void) n;
    return -1;
}

#endif
