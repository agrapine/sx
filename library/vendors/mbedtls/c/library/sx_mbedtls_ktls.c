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

#if defined(__linux__)
#include <errno.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>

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

/* Gives the kernel the record crypto of `ssl`, whose socket is `fd`: the
 * receiving direction first, then the sending one. Gives 0 where the kernel
 * takes neither (no tls module, TLS 1.2, a suite the kernel has no cipher
 * of, or input that mbedTLS read and did not give), 1 where it takes the
 * receiving direction alone, and 3 where it takes both. With 3, the session
 * frees its record buffers: only mbedtls_ssl_free and
 * mbedtls_ssl_get_alpn_protocol may take it then. */
int sx_mbedtls_ssl_ktls_offload(mbedtls_ssl_context *ssl, int fd)
{
    if (ssl->tls_version != MBEDTLS_SSL_VERSION_TLS1_3 || ssl->session == NULL ||
        !mbedtls_ssl_is_handshake_over(ssl) || mbedtls_ssl_check_pending(ssl) != 0 ||
        ssl->out_left != 0) {
        return 0;
    }
    const mbedtls_ssl_ciphersuite_t *info = mbedtls_ssl_ciphersuite_from_id(ssl->session->ciphersuite);
    if (info == NULL) {
        return 0;
    }
    int cipher;
    size_t key_len;
    switch ((mbedtls_cipher_type_t) info->cipher) {
        case MBEDTLS_CIPHER_AES_128_GCM: cipher = SX_TLS_CIPHER_AES_GCM_128; key_len = 16; break;
        case MBEDTLS_CIPHER_AES_256_GCM: cipher = SX_TLS_CIPHER_AES_GCM_256; key_len = 32; break;
        case MBEDTLS_CIPHER_CHACHA20_POLY1305: cipher = SX_TLS_CIPHER_CHACHA20_POLY1305; key_len = 32; break;
        default: return 0;
    }
    psa_algorithm_t hash_alg = mbedtls_md_psa_alg_from_type((mbedtls_md_type_t) info->mac);
    mbedtls_ssl_key_set keys;
    if (mbedtls_ssl_tls13_make_traffic_keys(hash_alg,
                                            ssl->session->app_secrets.client_application_traffic_secret_N,
                                            ssl->session->app_secrets.server_application_traffic_secret_N,
                                            PSA_HASH_LENGTH(hash_alg), key_len, 12, &keys) != 0) {
        return 0;
    }
    int server = ssl->conf->endpoint == MBEDTLS_SSL_IS_SERVER;
    unsigned char tx[64], rx[64];
    size_t n = sx_ktls_crypto_info(tx, cipher, server ? keys.server_write_key : keys.client_write_key,
                                   key_len, server ? keys.server_write_iv : keys.client_write_iv,
                                   ssl->cur_out_ctr);
    sx_ktls_crypto_info(rx, cipher, server ? keys.client_write_key : keys.server_write_key,
                        key_len, server ? keys.client_write_iv : keys.server_write_iv, ssl->in_ctr);
    mbedtls_platform_zeroize(&keys, sizeof(keys));
    int taken = 0;
    if (setsockopt(fd, SX_SOL_TCP, SX_TCP_ULP, "tls", 3) == 0 &&
        setsockopt(fd, SX_SOL_TLS, SX_TLS_RX, rx, (socklen_t) n) == 0) {
        taken = 1;
        if (setsockopt(fd, SX_SOL_TLS, SX_TLS_TX, tx, (socklen_t) n) == 0) {
            taken = 3;
        }
    }
    mbedtls_platform_zeroize(tx, sizeof(tx));
    mbedtls_platform_zeroize(rx, sizeof(rx));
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

/* Reads the record of a type other than application data that a read of the
 * kTLS socket `fd` failed on with EIO. Gives 0 for a close_notify alert, 1 for
 * a NewSessionTicket that the session takes no action on, 2 where the read
 * would block, and -1 for any other record: another alert, a KeyUpdate that
 * the kernel cannot follow without new keys, or a failed read. */
int sx_mbedtls_ktls_control_record(int fd)
{
    unsigned char data[4096];
    char ctl[CMSG_SPACE(sizeof(unsigned char))];
    struct iovec iov = { .iov_base = data, .iov_len = sizeof(data) };
    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = ctl;
    msg.msg_controllen = sizeof(ctl);
    ssize_t n;
    do {
        n = recvmsg(fd, &msg, 0);
    } while (n < 0 && errno == EINTR);
    if (n < 0) {
        return (errno == EAGAIN || errno == EWOULDBLOCK) ? 2 : -1;
    }
    struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
    if (cmsg == NULL || cmsg->cmsg_level != SX_SOL_TLS || cmsg->cmsg_type != SX_TLS_GET_RECORD_TYPE) {
        return -1;
    }
    unsigned char type = *CMSG_DATA(cmsg);
    if (type == MBEDTLS_SSL_MSG_ALERT && n == 2 && data[1] == MBEDTLS_SSL_ALERT_MSG_CLOSE_NOTIFY) {
        return 0;
    }
    if (type == MBEDTLS_SSL_MSG_HANDSHAKE && n >= 1 && data[0] == MBEDTLS_SSL_HS_NEW_SESSION_TICKET) {
        return 1;
    }
    return -1;
}

/* Sends a close_notify alert on the kTLS socket `fd`; best effort. */
void sx_mbedtls_ktls_close_notify(int fd)
{
    unsigned char alert[2] = { MBEDTLS_SSL_ALERT_LEVEL_WARNING, MBEDTLS_SSL_ALERT_MSG_CLOSE_NOTIFY };
    char ctl[CMSG_SPACE(sizeof(unsigned char))];
    struct iovec iov = { .iov_base = alert, .iov_len = sizeof(alert) };
    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    memset(ctl, 0, sizeof(ctl));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = ctl;
    msg.msg_controllen = sizeof(ctl);
    struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
    cmsg->cmsg_level = SX_SOL_TLS;
    cmsg->cmsg_type = SX_TLS_SET_RECORD_TYPE;
    cmsg->cmsg_len = CMSG_LEN(sizeof(unsigned char));
    *CMSG_DATA(cmsg) = MBEDTLS_SSL_MSG_ALERT;
    (void) sendmsg(fd, &msg, MSG_NOSIGNAL | MSG_DONTWAIT);
}

/* Writes the `n` byte ranges at `parts` (each a pointer and a length, the
 * layout of struct iovec) on the kTLS socket `fd` as one sendmsg. Gives the
 * bytes written, or -1 with errno. */
long sx_mbedtls_ktls_writev(int fd, const struct iovec *parts, int n)
{
    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = (struct iovec *) parts;
    msg.msg_iovlen = (size_t) n;
    ssize_t r;
    do {
        r = sendmsg(fd, &msg, MSG_NOSIGNAL);
    } while (r < 0 && errno == EINTR);
    return (long) r;
}

#else

int sx_mbedtls_ssl_ktls_offload(mbedtls_ssl_context *ssl, int fd)
{
    (void) ssl;
    (void) fd;
    return 0;
}

int sx_mbedtls_ktls_control_record(int fd)
{
    (void) fd;
    return -1;
}

void sx_mbedtls_ktls_close_notify(int fd)
{
    (void) fd;
}

long sx_mbedtls_ktls_writev(int fd, const void *parts, int n)
{
    (void) fd;
    (void) parts;
    (void) n;
    return -1;
}

#endif
