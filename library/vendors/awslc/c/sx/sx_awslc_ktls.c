/*
 * sx-added: Linux kernel TLS (kTLS) for a TLS 1.3 session of AWS-LC once its
 * handshake is over. The kernel takes the record crypto of each direction
 * that it accepts the keys of, and the session reads and writes plaintext on
 * its socket in that direction. The traffic secrets of the two directions
 * stay in a struct sx_awslc_ktls that the caller owns, for KeyUpdate.
 */
#include <openssl/ssl.h>
#include <openssl/digest.h>
#include <openssl/hkdf.h>
#include <openssl/mem.h>

#include <stdint.h>
#include <string.h>

struct sx_awslc_ktls {
    int32_t cipher;
    int32_t key_len;
    int32_t secret_len;
    int32_t sha384;
    uint8_t rx[48];
    uint8_t tx[48];
};

/* KtlsKeys of awslc.sx holds this struct. */
_Static_assert(sizeof(struct sx_awslc_ktls) == 112, "struct sx_awslc_ktls is 112 bytes");

/* Erases the traffic secrets of `k`. */
void sx_awslc_ktls_clear(struct sx_awslc_ktls *k)
{
    OPENSSL_cleanse(k, sizeof(*k));
}

/* The sx side passes a []string as the iovec array of a writev: 64-bit Linux
 * alone has the layout of struct iovec that a string has. */
#if defined(__linux__) && defined(__LP64__)
#include <errno.h>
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
/* RFC 8446, 4 and 5.1 */
#define SX_TLS_HS_NEW_SESSION_TICKET 4
#define SX_TLS_HS_KEY_UPDATE 24
#define SX_TLS_RECORD_ALERT 21
#define SX_TLS_RECORD_HANDSHAKE 22
#define SX_TLS_ALERT_CLOSE_NOTIFY 0

/* HKDF-Expand-Label of RFC 8446, 7.1, with an empty context. */
static int sx_ktls_expand_label(const struct sx_awslc_ktls *k, const uint8_t *secret, const char *label,
                                uint8_t *out, size_t out_len)
{
    uint8_t info[2 + 1 + 6 + 16 + 1];
    size_t label_len = strlen(label);
    size_t at = 0;
    info[at++] = (uint8_t) (out_len >> 8);
    info[at++] = (uint8_t) out_len;
    info[at++] = (uint8_t) (6 + label_len);
    memcpy(info + at, "tls13 ", 6); at += 6;
    memcpy(info + at, label, label_len); at += label_len;
    info[at++] = 0;
    const EVP_MD *md = k->sha384 ? EVP_sha384() : EVP_sha256();
    return HKDF_expand(out, out_len, md, secret, (size_t) k->secret_len, info, at) == 1 ? 0 : -1;
}

/* Writes the tls12_crypto_info of the cipher of `k` (the struct of
 * linux/tls.h) into `out`, and gives its length. */
static size_t sx_ktls_crypto_info(uint8_t *out, const struct sx_awslc_ktls *k, const uint8_t *key,
                                  const uint8_t *iv, uint64_t seq)
{
    uint16_t version = SX_TLS_1_3_VERSION;
    uint16_t type = (uint16_t) k->cipher;
    uint8_t seq_be[8];
    for (int i = 0; i < 8; i++) {
        seq_be[i] = (uint8_t) (seq >> (56 - 8 * i));
    }
    size_t at = 0;
    memcpy(out + at, &version, 2); at += 2;
    memcpy(out + at, &type, 2); at += 2;
    if (k->cipher == SX_TLS_CIPHER_CHACHA20_POLY1305) {
        memcpy(out + at, iv, 12); at += 12;
        memcpy(out + at, key, (size_t) k->key_len); at += (size_t) k->key_len;
    } else {
        memcpy(out + at, iv + 4, 8); at += 8;
        memcpy(out + at, key, (size_t) k->key_len); at += (size_t) k->key_len;
        memcpy(out + at, iv, 4); at += 4;
    }
    memcpy(out + at, seq_be, 8); at += 8;
    return at;
}

/* Gives the kernel the key of the direction `dir` (SX_TLS_RX or SX_TLS_TX),
 * from the traffic secret of that direction in `k`, with the record sequence
 * number `seq`. Gives 0 where the kernel takes the key. */
static int sx_ktls_set_key(const struct sx_awslc_ktls *k, int fd, int dir, uint64_t seq)
{
    const uint8_t *secret = dir == SX_TLS_RX ? k->rx : k->tx;
    uint8_t key[32];
    uint8_t iv[12];
    uint8_t info[64];
    int ret = -1;
    if (sx_ktls_expand_label(k, secret, "key", key, (size_t) k->key_len) == 0 &&
        sx_ktls_expand_label(k, secret, "iv", iv, sizeof(iv)) == 0) {
        size_t n = sx_ktls_crypto_info(info, k, key, iv, seq);
        ret = setsockopt(fd, SX_SOL_TLS, dir, info, (socklen_t) n);
    }
    OPENSSL_cleanse(key, sizeof(key));
    OPENSSL_cleanse(iv, sizeof(iv));
    OPENSSL_cleanse(info, sizeof(info));
    return ret;
}

/* Moves the traffic secret of the direction `dir` of `k` to its next
 * generation (RFC 8446, 7.2), and gives the kernel the key of that secret
 * with the record sequence number 0. Gives 0 where the kernel takes the key. */
static int sx_ktls_rekey(struct sx_awslc_ktls *k, int fd, int dir)
{
    uint8_t *secret = dir == SX_TLS_RX ? k->rx : k->tx;
    uint8_t next[48];
    int ok = sx_ktls_expand_label(k, secret, "traffic upd", next, (size_t) k->secret_len) == 0;
    if (ok) {
        memcpy(secret, next, (size_t) k->secret_len);
    }
    OPENSSL_cleanse(next, sizeof(next));
    return ok ? sx_ktls_set_key(k, fd, dir, 0) : -1;
}

/* Gives the kernel the record crypto of `ssl`, whose socket is `fd`: the
 * receiving direction first, then the sending one, and keeps the traffic
 * secrets of both directions in `k`. Gives 0 where the kernel takes neither
 * (no tls module, TLS 1.2, a suite the kernel has no cipher of, or input
 * that `ssl` read and did not give), 1 where it takes the receiving
 * direction alone, and 3 where it takes both. With 3, the session needs
 * `ssl` no more. `k` keeps only the secrets of the directions taken. */
int sx_awslc_ktls_offload(SSL *ssl, int fd, struct sx_awslc_ktls *k)
{
    if (SSL_version(ssl) != TLS1_3_VERSION || SSL_in_init(ssl) || SSL_has_pending(ssl)) {
        return 0;
    }
    const SSL_CIPHER *suite = SSL_get_current_cipher(ssl);
    if (suite == NULL) {
        return 0;
    }
    memset(k, 0, sizeof(*k));
    switch (SSL_CIPHER_get_protocol_id(suite)) {
        case 0x1301: k->cipher = SX_TLS_CIPHER_AES_GCM_128; k->key_len = 16; k->secret_len = 32; break;
        case 0x1302: k->cipher = SX_TLS_CIPHER_AES_GCM_256; k->key_len = 32; k->secret_len = 48; k->sha384 = 1; break;
        case 0x1303: k->cipher = SX_TLS_CIPHER_CHACHA20_POLY1305; k->key_len = 32; k->secret_len = 32; break;
        default: return 0;
    }
    size_t rx_len = sizeof(k->rx);
    size_t tx_len = sizeof(k->tx);
    if (!SSL_get_read_traffic_secret(ssl, k->rx, &rx_len) || !SSL_get_write_traffic_secret(ssl, k->tx, &tx_len) ||
        rx_len != (size_t) k->secret_len || tx_len != (size_t) k->secret_len) {
        OPENSSL_cleanse(k, sizeof(*k));
        return 0;
    }
    int taken = 0;
    if (setsockopt(fd, SX_SOL_TCP, SX_TCP_ULP, "tls", 3) == 0 &&
        sx_ktls_set_key(k, fd, SX_TLS_RX, SSL_get_read_sequence(ssl)) == 0) {
        taken = 1;
        if (sx_ktls_set_key(k, fd, SX_TLS_TX, SSL_get_write_sequence(ssl)) == 0) {
            taken = 3;
        }
    }
    if (taken == 0) {
        OPENSSL_cleanse(k, sizeof(*k));
    } else if (taken == 1) {
        OPENSSL_cleanse(k->tx, sizeof(k->tx));
    }
    return taken;
}

/* Sends a record of the type `type` that holds the `len` bytes at `data` on
 * the kTLS socket `fd`. Gives the bytes sent, or -1 with errno. */
static ssize_t sx_ktls_send_record(int fd, uint8_t type, const uint8_t *data, size_t len, int flags)
{
    union {
        struct cmsghdr align;
        char buf[CMSG_SPACE(sizeof(uint8_t))];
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
    cmsg->cmsg_len = CMSG_LEN(sizeof(uint8_t));
    *CMSG_DATA(cmsg) = type;
    ssize_t n;
    do {
        n = sendmsg(fd, &msg, flags);
    } while (n < 0 && errno == EINTR);
    return n;
}

/* Sends a KeyUpdate on the kTLS socket `fd`, whose request_update is
 * `request` (1 asks the peer for a KeyUpdate of its own), and gives the kernel
 * the next sending key of `k`. Gives 0 when both are done, 2 where the socket
 * takes no bytes (nothing is sent then), and -1 where the send or the new key
 * fails. */
int sx_awslc_ktls_key_update(struct sx_awslc_ktls *k, int fd, int request)
{
    uint8_t message[5] = { SX_TLS_HS_KEY_UPDATE, 0, 0, 1, request ? 1 : 0 };
    ssize_t n = sx_ktls_send_record(fd, SX_TLS_RECORD_HANDSHAKE, message, sizeof(message),
                                    MSG_NOSIGNAL | MSG_DONTWAIT);
    if (n < 0) {
        return (errno == EAGAIN || errno == EWOULDBLOCK) ? 2 : -1;
    }
    if (n != (ssize_t) sizeof(message)) {
        return -1;
    }
    return sx_ktls_rekey(k, fd, SX_TLS_TX) == 0 ? 0 : -1;
}

/* Reads the record of a type other than application data that a read of the
 * kTLS socket `fd` failed on with EIO. Gives:
 *   0 for a close_notify alert, or the end of the stream;
 *   1 for handshake messages that need no answer: a NewSessionTicket, which
 *     the session takes no action on, or a KeyUpdate that asks for no update,
 *     after which the kernel decrypts with the next key of the peer;
 *   2 where the read would block;
 *   3 for a KeyUpdate that asks for an update, after which the kernel decrypts
 *     with the next key of the peer: the session owes the peer a KeyUpdate
 *     (sx_awslc_ktls_key_update) before its next application data;
 *   -1 for any other record, a malformed message, a key the kernel refuses,
 *     or a failed read. */
int sx_awslc_ktls_control_record(struct sx_awslc_ktls *k, int fd)
{
    /* A record holds up to 2^14 bytes of plaintext (RFC 8446, 5.1). */
    uint8_t data[16384];
    union {
        struct cmsghdr align;
        char buf[CMSG_SPACE(sizeof(uint8_t))];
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
    if (cmsg == NULL || cmsg->cmsg_len < CMSG_LEN(sizeof(uint8_t)) || cmsg->cmsg_level != SX_SOL_TLS ||
        cmsg->cmsg_type != SX_TLS_GET_RECORD_TYPE || (msg.msg_flags & MSG_CTRUNC) != 0 ||
        (msg.msg_flags & MSG_TRUNC) != 0) {
        return -1;
    }
    uint8_t type = *CMSG_DATA(cmsg);
    if (type == SX_TLS_RECORD_ALERT) {
        return (n == 2 && data[1] == SX_TLS_ALERT_CLOSE_NOTIFY) ? 0 : -1;
    }
    if (type != SX_TLS_RECORD_HANDSHAKE || n == 0) {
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
        uint8_t kind = data[at];
        at += 4 + len;
        if (kind == SX_TLS_HS_NEW_SESSION_TICKET) {
            continue;
        }
        if (kind != SX_TLS_HS_KEY_UPDATE || len != 1 || at != (size_t) n) {
            return -1;
        }
        uint8_t request = data[at - 1];
        if (request > 1 || sx_ktls_rekey(k, fd, SX_TLS_RX) != 0) {
            return -1;
        }
        return request == 1 ? 3 : 1;
    }
    return 1;
}

/* Sends a close_notify alert on the kTLS socket `fd`; best effort. */
void sx_awslc_ktls_close_notify(int fd)
{
    uint8_t alert[2] = { 1, SX_TLS_ALERT_CLOSE_NOTIFY };
    (void) sx_ktls_send_record(fd, SX_TLS_RECORD_ALERT, alert, sizeof(alert), MSG_NOSIGNAL | MSG_DONTWAIT);
}

/* Writes the first `n` byte ranges at `parts` (each a pointer and a length,
 * the layout of struct iovec), at most SX_IOV_MAX of them, on the kTLS socket
 * `fd` as one sendmsg. Gives the bytes written, or -1 with errno. */
int64_t sx_awslc_ktls_writev(int fd, const struct iovec *parts, int n)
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

int sx_awslc_ktls_offload(SSL *ssl, int fd, struct sx_awslc_ktls *k)
{
    (void) ssl;
    (void) fd;
    (void) k;
    return 0;
}

int sx_awslc_ktls_control_record(struct sx_awslc_ktls *k, int fd)
{
    (void) k;
    (void) fd;
    return -1;
}

int sx_awslc_ktls_key_update(struct sx_awslc_ktls *k, int fd, int request)
{
    (void) k;
    (void) fd;
    (void) request;
    return -1;
}

void sx_awslc_ktls_close_notify(int fd)
{
    (void) fd;
}

int64_t sx_awslc_ktls_writev(int fd, const void *parts, int n)
{
    (void) fd;
    (void) parts;
    (void) n;
    return -1;
}

#endif
