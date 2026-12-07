/* The QUIC and HTTP/3 endpoint of std/http/h3.sx, on ngtcp2, nghttp3 and
 * AWS-LC. A shard holds the connections of one worker: it routes each
 * datagram by its destination connection ID, keeps a min-heap of the
 * connection timers, queues each complete request, and writes the packets
 * of each connection in GSO batches. The sx side owns the socket, the
 * system calls and the handler. A shard is used from one thread only. */

#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <netinet/in.h>

#include <ngtcp2/ngtcp2.h>
#include <ngtcp2/ngtcp2_crypto.h>
#include <ngtcp2/ngtcp2_crypto_boringssl.h>
#include <nghttp3/nghttp3.h>

#include <openssl/err.h>
#include <openssl/rand.h>
#include <openssl/ssl.h>

int sx_awslc_ctx_use_pem(SSL_CTX *ctx, const uint8_t *cert, size_t cert_len, const uint8_t *key, size_t key_len);

#define SX_H3_SCIDLEN 16
/* A copied response body of at most this many bytes stays in the stream. */
#define SX_H3_SMALL 512
/* The spare streams of a shard, and the largest buffer that a spare stream
 * keeps. */
#define SX_H3_POOL 256
#define SX_H3_POOL_BUF 16384

/* The layout of an sx `string`. */
typedef struct sx_str {
    const uint8_t *ptr;
    int64_t len;
} sx_str;

/* The allocator of the sx side: `alloc` gives `n` bytes aligned to 16, or
 * null, and `free` takes them back. `release` ends the hold `token` of a
 * response body once the stream reads it no more. */
typedef struct sx_h3_mem {
    void *ud;
    void *(*alloc)(void *ud, size_t n);
    void (*free)(void *ud, void *p);
    void (*release)(void *ud, void *token);
} sx_h3_mem;

/* Each block holds its size in the 16 bytes before it, for realloc. */
#define SX_H3_HEAD 16

static void *h3_malloc(const sx_h3_mem *m, size_t n)
{
    uint8_t *p = m->alloc(m->ud, n + SX_H3_HEAD);
    if (p == NULL) {
        return NULL;
    }
    memcpy(p, &n, sizeof(n));
    return p + SX_H3_HEAD;
}

static void h3_free(const sx_h3_mem *m, void *p)
{
    if (p != NULL) {
        m->free(m->ud, (uint8_t *) p - SX_H3_HEAD);
    }
}

static void *h3_calloc(const sx_h3_mem *m, size_t nmemb, size_t size)
{
    if (size != 0 && nmemb > SIZE_MAX / size) {
        return NULL;
    }
    void *p = h3_malloc(m, nmemb * size);
    if (p != NULL) {
        memset(p, 0, nmemb * size);
    }
    return p;
}

static void *h3_realloc(const sx_h3_mem *m, void *p, size_t n)
{
    if (p == NULL) {
        return h3_malloc(m, n);
    }
    size_t old;
    memcpy(&old, (uint8_t *) p - SX_H3_HEAD, sizeof(old));
    void *q = h3_malloc(m, n);
    if (q == NULL) {
        return NULL;
    }
    memcpy(q, p, old < n ? old : n);
    h3_free(m, p);
    return q;
}

static void *q_malloc(size_t size, void *ud)
{
    return h3_malloc(ud, size);
}

static void q_free(void *ptr, void *ud)
{
    h3_free(ud, ptr);
}

static void *q_calloc(size_t nmemb, size_t size, void *ud)
{
    return h3_calloc(ud, nmemb, size);
}

static void *q_realloc(void *ptr, size_t size, void *ud)
{
    return h3_realloc(ud, ptr, size);
}

typedef struct sx_h3_ctx {
    SSL_CTX *ssl;
    uint8_t secret[32];
    /* Absent where connections have no idle timeout. */
    uint64_t idle_ns;
    int has_idle;
    int client;
    sx_h3_mem mem;
    ngtcp2_mem qmem;
    nghttp3_mem hmem;
} sx_h3_ctx;

typedef struct sx_h3_buf {
    uint8_t *p;
    size_t len;
    size_t cap;
} sx_h3_buf;

static int buf_put(const sx_h3_mem *m, sx_h3_buf *b, const uint8_t *src, size_t n)
{
    if (b->len + n > b->cap) {
        size_t cap = b->cap ? b->cap * 2 : 256;
        while (cap < b->len + n) {
            cap *= 2;
        }
        uint8_t *p = h3_realloc(m, b->p, cap);
        if (p == NULL) {
            return -1;
        }
        b->p = p;
        b->cap = cap;
    }
    if (n > 0) {
        memcpy(b->p + b->len, src, n);
    }
    b->len += n;
    return 0;
}

struct sx_h3_conn;

struct sx_h3_shard;

/* One field of a request: the offsets and lengths of its name and value in
 * the head of its stream. `sx_h3_shard_next` turns each offset into a
 * pointer in place, which gives the layout of two sx strings. */
typedef struct sx_h3_field {
    size_t name;
    size_t name_len;
    size_t value;
    size_t value_len;
} sx_h3_field;

/* One request stream. `head` holds the field names and values, `field`
 * their sx_h3_field entries. A stream whose head or body passes a limit
 * gets the status `reject` from the C side, and its handler does not run.
 * From `sx_h3_shard_next` to `sx_h3_respond` the sx side holds the stream
 * (`held`): a close of the stream or of its connection in that time only
 * unlinks it (`conn` becomes null), and `sx_h3_respond` frees it. The
 * response body is `resp`: a copy in `small` or one that the stream owns
 * where `resp_owned`, else memory that the sx side lends until the stream
 * is freed, under the hold `token` where it is not null. */
typedef struct sx_h3_stream {
    int64_t id;
    struct sx_h3_shard *shard;
    struct sx_h3_conn *conn;
    struct sx_h3_stream *prev, *next;
    struct sx_h3_stream *ready_next;
    int ready;
    int held;
    int32_t reject;
    sx_h3_buf head;
    sx_h3_buf field;
    sx_h3_buf body;
    size_t pseudo[4][2];
    int32_t status;
    const uint8_t *resp;
    size_t resp_len;
    int resp_owned;
    int resp_sent;
    void *token;
    uint8_t small[SX_H3_SMALL];
} sx_h3_stream;

/* A connection ID of the map: `next` links its bucket, `conn_next` the IDs
 * of its connection. */
typedef struct sx_h3_cid {
    uint8_t len;
    uint8_t data[NGTCP2_MAX_CIDLEN];
    struct sx_h3_conn *conn;
    struct sx_h3_cid *next;
    struct sx_h3_cid *conn_next;
} sx_h3_cid;

typedef struct sx_h3_conn {
    struct sx_h3_shard *shard;
    ngtcp2_conn *q;
    nghttp3_conn *h3;
    SSL *ssl;
    ngtcp2_crypto_conn_ref ref;
    ngtcp2_ccerr ccerr;
    ngtcp2_cid dcid0;
    struct sx_h3_conn *prev, *next;
    struct sx_h3_conn *dirty_next;
    int dirty;
    size_t heap_at;
    uint64_t heap_key;
    int closing;
    uint64_t close_at;
    uint8_t *close_pkt;
    size_t close_len;
    int send_close;
    sx_h3_stream *streams;
    sx_h3_cid *cids;
    /* client: the one request is out, and its response is complete */
    int requested;
    int done;
} sx_h3_conn;

typedef struct sx_h3_shard {
    sx_h3_ctx *ctx;
    struct sockaddr_storage local;
    socklen_t local_len;
    uint64_t ts;
    sx_h3_cid **buckets;
    size_t nbuckets;
    size_t ncids;
    sx_h3_conn *conns;
    size_t nconns;
    sx_h3_conn **heap;
    size_t heap_len, heap_cap;
    sx_h3_conn *dirty_head, *dirty_tail;
    sx_h3_stream *ready_head, *ready_tail;
    /* Absent where the connections have no bound. */
    int64_t max_conns;
    int has_max;
    /* The limits of a request: the bytes and the fields of its head, and
     * the bytes of its body. */
    size_t max_head;
    size_t max_fields;
    size_t max_body;
    sx_h3_stream *spare;
    size_t nspare;
} sx_h3_shard;

/* One batch of packets of one connection: `len` bytes in segments of
 * `gso` bytes (the last may be shorter), to `addr`. */
typedef struct sx_h3_out {
    struct sockaddr_storage addr;
    uint32_t addr_len;
    uint32_t ecn;
    int64_t gso;
} sx_h3_out;

/* A request that `sx_h3_shard_next` gives: the pseudo-header fields and
 * the other fields of its head, and its body. Each is borrowed from the
 * stream until `sx_h3_respond`. */
typedef struct sx_h3_req {
    sx_h3_stream *stream;
    sx_str method;
    sx_str path;
    sx_str authority;
    sx_str scheme;
    sx_str *fields;
    int64_t nfields;
    sx_str body;
} sx_h3_req;

/* ── the context ─────────────────────────────────────────────────────── */

static int alpn_select(SSL *ssl, const uint8_t **out, uint8_t *outlen, const uint8_t *in, unsigned inlen, void *arg)
{
    (void) ssl;
    (void) arg;
    for (unsigned i = 0; i < inlen;) {
        unsigned n = in[i];
        if (i + 1 + n > inlen) {
            break;
        }
        if (n == 2 && memcmp(in + i + 1, "h3", 2) == 0) {
            *out = in + i + 1;
            *outlen = 2;
            return SSL_TLSEXT_ERR_OK;
        }
        i += 1 + n;
    }
    return SSL_TLSEXT_ERR_ALERT_FATAL;
}

static sx_h3_ctx *ctx_new(const sx_h3_mem *mem)
{
    sx_h3_ctx *ctx = h3_calloc(mem, 1, sizeof(*ctx));
    if (ctx == NULL) {
        return NULL;
    }
    ctx->mem = *mem;
    ctx->qmem = (ngtcp2_mem) { &ctx->mem, q_malloc, q_free, q_calloc, q_realloc };
    ctx->hmem = (nghttp3_mem) { &ctx->mem, q_malloc, q_free, q_calloc, q_realloc };
    return ctx;
}

static void ctx_del(sx_h3_ctx *ctx)
{
    sx_h3_mem mem = ctx->mem;
    h3_free(&mem, ctx);
}

/* Gives a server context with the PEM chain and key, from the allocator
 * `mem`, or null where one of them does not parse. A connection with no
 * packet for `*idle_ms` closes. Null gives no idle timeout. */
sx_h3_ctx *sx_h3_ctx_server(const sx_h3_mem *mem, const uint8_t *cert, size_t cert_len, const uint8_t *key, size_t key_len, const int64_t *idle_ms)
{
    sx_h3_ctx *ctx = ctx_new(mem);
    if (ctx == NULL) {
        return NULL;
    }
    ctx->ssl = SSL_CTX_new(TLS_server_method());
    if (ctx->ssl == NULL || ngtcp2_crypto_boringssl_configure_server_context(ctx->ssl) != 0 ||
        !SSL_CTX_set_min_proto_version(ctx->ssl, TLS1_3_VERSION) ||
        !SSL_CTX_set_max_proto_version(ctx->ssl, TLS1_3_VERSION) ||
        sx_awslc_ctx_use_pem(ctx->ssl, cert, cert_len, key, key_len) != 0) {
        if (ctx->ssl != NULL) {
            SSL_CTX_free(ctx->ssl);
        }
        ctx_del(ctx);
        ERR_clear_error();
        return NULL;
    }
    SSL_CTX_set_options(ctx->ssl, SSL_OP_CIPHER_SERVER_PREFERENCE);
    SSL_CTX_set_session_cache_mode(ctx->ssl, SSL_SESS_CACHE_OFF);
    SSL_CTX_set_alpn_select_cb(ctx->ssl, alpn_select, NULL);
    RAND_bytes(ctx->secret, sizeof(ctx->secret));
    if (idle_ms != NULL) {
        ctx->idle_ns = (uint64_t) *idle_ms * NGTCP2_MILLISECONDS;
        ctx->has_idle = 1;
    }
    return ctx;
}

/* Gives a client context, from the allocator `mem`, that offers h3 and
 * verifies no certificate. */
sx_h3_ctx *sx_h3_ctx_client(const sx_h3_mem *mem)
{
    sx_h3_ctx *ctx = ctx_new(mem);
    if (ctx == NULL) {
        return NULL;
    }
    ctx->ssl = SSL_CTX_new(TLS_client_method());
    if (ctx->ssl == NULL || ngtcp2_crypto_boringssl_configure_client_context(ctx->ssl) != 0) {
        if (ctx->ssl != NULL) {
            SSL_CTX_free(ctx->ssl);
        }
        ctx_del(ctx);
        return NULL;
    }
    SSL_CTX_set_verify(ctx->ssl, SSL_VERIFY_NONE, NULL);
    ctx->idle_ns = 10 * NGTCP2_SECONDS;
    ctx->has_idle = 1;
    ctx->client = 1;
    return ctx;
}

void sx_h3_ctx_free(sx_h3_ctx *ctx)
{
    SSL_CTX_free(ctx->ssl);
    ctx_del(ctx);
}

/* ── the shard: CID map, timer heap and queues ───────────────────────── */

static uint64_t cid_hash(const uint8_t *data, size_t len)
{
    uint64_t h = 1469598103934665603ull;
    for (size_t i = 0; i < len; i++) {
        h = (h ^ data[i]) * 1099511628211ull;
    }
    return h;
}

static sx_h3_conn *cid_find(sx_h3_shard *sh, const uint8_t *data, size_t len)
{
    sx_h3_cid *e = sh->buckets[cid_hash(data, len) & (sh->nbuckets - 1)];
    for (; e != NULL; e = e->next) {
        if (e->len == len && memcmp(e->data, data, len) == 0) {
            return e->conn;
        }
    }
    return NULL;
}

static int cid_add(sx_h3_shard *sh, const uint8_t *data, size_t len, sx_h3_conn *c)
{
    if (sh->ncids >= sh->nbuckets) {
        size_t n = sh->nbuckets * 2;
        sx_h3_cid **b = h3_calloc(&sh->ctx->mem, n, sizeof(*b));
        if (b == NULL) {
            return -1;
        }
        for (size_t i = 0; i < sh->nbuckets; i++) {
            sx_h3_cid *e = sh->buckets[i];
            while (e != NULL) {
                sx_h3_cid *next = e->next;
                size_t k = cid_hash(e->data, e->len) & (n - 1);
                e->next = b[k];
                b[k] = e;
                e = next;
            }
        }
        h3_free(&sh->ctx->mem, sh->buckets);
        sh->buckets = b;
        sh->nbuckets = n;
    }
    sx_h3_cid *e = h3_malloc(&sh->ctx->mem, sizeof(*e));
    if (e == NULL) {
        return -1;
    }
    e->len = (uint8_t) len;
    memcpy(e->data, data, len);
    e->conn = c;
    size_t k = cid_hash(data, len) & (sh->nbuckets - 1);
    e->next = sh->buckets[k];
    sh->buckets[k] = e;
    e->conn_next = c->cids;
    c->cids = e;
    sh->ncids++;
    return 0;
}

/* Takes `e` out of its bucket and frees it. */
static void cid_unlink(sx_h3_shard *sh, sx_h3_cid *e)
{
    sx_h3_cid **pp = &sh->buckets[cid_hash(e->data, e->len) & (sh->nbuckets - 1)];
    while (*pp != e) {
        pp = &(*pp)->next;
    }
    *pp = e->next;
    h3_free(&sh->ctx->mem, e);
    sh->ncids--;
}

static void cid_remove(sx_h3_conn *c, const uint8_t *data, size_t len)
{
    for (sx_h3_cid **pp = &c->cids; *pp != NULL; pp = &(*pp)->conn_next) {
        sx_h3_cid *e = *pp;
        if (e->len == len && memcmp(e->data, data, len) == 0) {
            *pp = e->conn_next;
            cid_unlink(c->shard, e);
            return;
        }
    }
}

static void cid_remove_conn(sx_h3_shard *sh, sx_h3_conn *c)
{
    while (c->cids != NULL) {
        sx_h3_cid *e = c->cids;
        c->cids = e->conn_next;
        cid_unlink(sh, e);
    }
}

static void heap_swap(sx_h3_shard *sh, size_t a, size_t b)
{
    sx_h3_conn *t = sh->heap[a];
    sh->heap[a] = sh->heap[b];
    sh->heap[b] = t;
    sh->heap[a]->heap_at = a;
    sh->heap[b]->heap_at = b;
}

static void heap_fix(sx_h3_shard *sh, size_t i)
{
    while (i > 0 && sh->heap[(i - 1) / 2]->heap_key > sh->heap[i]->heap_key) {
        heap_swap(sh, i, (i - 1) / 2);
        i = (i - 1) / 2;
    }
    for (;;) {
        size_t l = 2 * i + 1, r = l + 1, m = i;
        if (l < sh->heap_len && sh->heap[l]->heap_key < sh->heap[m]->heap_key) {
            m = l;
        }
        if (r < sh->heap_len && sh->heap[r]->heap_key < sh->heap[m]->heap_key) {
            m = r;
        }
        if (m == i) {
            return;
        }
        heap_swap(sh, i, m);
        i = m;
    }
}

static void heap_remove(sx_h3_shard *sh, sx_h3_conn *c)
{
    size_t i = c->heap_at;
    sh->heap_len--;
    if (i != sh->heap_len) {
        sh->heap[i] = sh->heap[sh->heap_len];
        sh->heap[i]->heap_at = i;
        heap_fix(sh, i);
    }
}

static void conn_timer(sx_h3_conn *c)
{
    c->heap_key = c->closing ? c->close_at : ngtcp2_conn_get_expiry(c->q);
    heap_fix(c->shard, c->heap_at);
}

static void mark_dirty(sx_h3_conn *c)
{
    if (c->dirty) {
        return;
    }
    sx_h3_shard *sh = c->shard;
    c->dirty = 1;
    c->dirty_next = NULL;
    if (sh->dirty_tail != NULL) {
        sh->dirty_tail->dirty_next = c;
    } else {
        sh->dirty_head = c;
    }
    sh->dirty_tail = c;
}

static void unready(sx_h3_shard *sh, sx_h3_stream *s)
{
    sx_h3_stream **pp = &sh->ready_head;
    sx_h3_stream *prev = NULL;
    for (; *pp != NULL; prev = *pp, pp = &(*pp)->ready_next) {
        if (*pp == s) {
            *pp = s->ready_next;
            if (sh->ready_tail == s) {
                sh->ready_tail = prev;
            }
            s->ready = 0;
            return;
        }
    }
}

static void buf_trim(const sx_h3_mem *m, sx_h3_buf *b)
{
    b->len = 0;
    if (b->cap > SX_H3_POOL_BUF) {
        h3_free(m, b->p);
        b->p = NULL;
        b->cap = 0;
    }
}

static void stream_drop(const sx_h3_mem *m, sx_h3_stream *s)
{
    h3_free(m, s->head.p);
    h3_free(m, s->field.p);
    h3_free(m, s->body.p);
    h3_free(m, s);
}

/* Ends the hold of the response body of `s`, and gives `s` to the spare
 * streams of its shard, or frees it where the shard has enough. */
static void stream_del(sx_h3_stream *s)
{
    sx_h3_shard *sh = s->shard;
    const sx_h3_mem *m = &sh->ctx->mem;
    if (s->resp_owned) {
        h3_free(m, (void *) s->resp);
    }
    if (s->token != NULL) {
        m->release(m->ud, s->token);
    }
    if (sh->nspare >= SX_H3_POOL) {
        stream_drop(m, s);
        return;
    }
    buf_trim(m, &s->head);
    buf_trim(m, &s->field);
    buf_trim(m, &s->body);
    s->next = sh->spare;
    sh->spare = s;
    sh->nspare++;
}

/* A stream of `c` with empty buffers, from the spare streams where one
 * waits. */
static sx_h3_stream *stream_new(sx_h3_conn *c, int64_t id)
{
    sx_h3_shard *sh = c->shard;
    sx_h3_stream *s = sh->spare;
    sx_h3_buf head = { 0 }, field = { 0 }, body = { 0 };
    if (s != NULL) {
        sh->spare = s->next;
        sh->nspare--;
        head = s->head;
        field = s->field;
        body = s->body;
    } else {
        s = h3_malloc(&sh->ctx->mem, sizeof(*s));
        if (s == NULL) {
            return NULL;
        }
    }
    memset(s, 0, offsetof(sx_h3_stream, small));
    s->head = head;
    s->field = field;
    s->body = body;
    s->id = id;
    s->shard = sh;
    s->conn = c;
    return s;
}

/* Takes `s` out of its connection, and frees it where the sx side does
 * not hold it. */
static void stream_free(sx_h3_stream *s)
{
    sx_h3_conn *c = s->conn;
    if (s->ready) {
        unready(c->shard, s);
    }
    if (s->prev != NULL) {
        s->prev->next = s->next;
    } else {
        c->streams = s->next;
    }
    if (s->next != NULL) {
        s->next->prev = s->prev;
    }
    s->conn = NULL;
    s->prev = NULL;
    s->next = NULL;
    if (!s->held) {
        stream_del(s);
    }
}

static void conn_free(sx_h3_conn *c)
{
    sx_h3_shard *sh = c->shard;
    while (c->streams != NULL) {
        stream_free(c->streams);
    }
    if (c->dirty) {
        sx_h3_conn **pp = &sh->dirty_head;
        sx_h3_conn *prev = NULL;
        for (; *pp != NULL; prev = *pp, pp = &(*pp)->dirty_next) {
            if (*pp == c) {
                *pp = c->dirty_next;
                if (sh->dirty_tail == c) {
                    sh->dirty_tail = prev;
                }
                break;
            }
        }
    }
    heap_remove(sh, c);
    cid_remove_conn(sh, c);
    if (c->prev != NULL) {
        c->prev->next = c->next;
    } else {
        sh->conns = c->next;
    }
    if (c->next != NULL) {
        c->next->prev = c->prev;
    }
    sh->nconns--;
    if (c->h3 != NULL) {
        nghttp3_conn_del(c->h3);
    }
    if (c->q != NULL) {
        ngtcp2_conn_del(c->q);
    }
    if (c->ssl != NULL) {
        SSL_free(c->ssl);
    }
    h3_free(&sh->ctx->mem, c->close_pkt);
    h3_free(&sh->ctx->mem, c);
}

/* Gives a shard whose packets come in on `local`. `*max_conns` bounds its
 * connections: a new one past it is dropped. Null gives no bound. A request
 * whose head holds more than `max_head` bytes or `max_fields` fields gets a
 * 431, and one whose body holds more than `max_body` bytes a 413. Null
 * where `local_len` passes the size of a socket address. */
sx_h3_shard *sx_h3_shard_new(sx_h3_ctx *ctx, const struct sockaddr *local, uint32_t local_len, const int64_t *max_conns, int64_t max_head, int64_t max_fields, int64_t max_body)
{
    if (local_len > sizeof(struct sockaddr_storage)) {
        return NULL;
    }
    sx_h3_shard *sh = h3_calloc(&ctx->mem, 1, sizeof(*sh));
    if (sh == NULL) {
        return NULL;
    }
    sh->ctx = ctx;
    memcpy(&sh->local, local, local_len);
    sh->local_len = local_len;
    sh->max_head = (size_t) max_head;
    sh->max_fields = (size_t) max_fields;
    sh->max_body = (size_t) max_body;
    sh->nbuckets = 64;
    sh->buckets = h3_calloc(&ctx->mem, sh->nbuckets, sizeof(*sh->buckets));
    if (max_conns != NULL) {
        sh->max_conns = *max_conns;
        sh->has_max = 1;
    }
    if (sh->buckets == NULL) {
        h3_free(&ctx->mem, sh);
        return NULL;
    }
    return sh;
}

void sx_h3_shard_free(sx_h3_shard *sh)
{
    while (sh->conns != NULL) {
        conn_free(sh->conns);
    }
    while (sh->spare != NULL) {
        sx_h3_stream *s = sh->spare;
        sh->spare = s->next;
        stream_drop(&sh->ctx->mem, s);
    }
    h3_free(&sh->ctx->mem, sh->buckets);
    h3_free(&sh->ctx->mem, sh->heap);
    h3_free(&sh->ctx->mem, sh);
}

int64_t sx_h3_shard_conns(sx_h3_shard *sh)
{
    return (int64_t) sh->nconns;
}

/* ── ngtcp2 callbacks ────────────────────────────────────────────────── */

static ngtcp2_conn *get_conn(ngtcp2_crypto_conn_ref *ref)
{
    return ((sx_h3_conn *) ref->user_data)->q;
}

static void rand_cb(uint8_t *dest, size_t destlen, const ngtcp2_rand_ctx *rand_ctx)
{
    (void) rand_ctx;
    RAND_bytes(dest, destlen);
}

static void h3_rand(uint8_t *dest, size_t destlen)
{
    RAND_bytes(dest, destlen);
}

static int get_new_connection_id(ngtcp2_conn *q, ngtcp2_cid *cid, uint8_t *token, size_t cidlen, void *user_data)
{
    (void) q;
    sx_h3_conn *c = user_data;
    if (RAND_bytes(cid->data, cidlen) != 1) {
        return NGTCP2_ERR_CALLBACK_FAILURE;
    }
    cid->datalen = cidlen;
    if (ngtcp2_crypto_generate_stateless_reset_token(token, c->shard->ctx->secret, sizeof(c->shard->ctx->secret), cid) != 0) {
        return NGTCP2_ERR_CALLBACK_FAILURE;
    }
    if (cid_add(c->shard, cid->data, cid->datalen, c) != 0) {
        return NGTCP2_ERR_CALLBACK_FAILURE;
    }
    return 0;
}

static int remove_connection_id(ngtcp2_conn *q, const ngtcp2_cid *cid, void *user_data)
{
    (void) q;
    sx_h3_conn *c = user_data;
    cid_remove(c, cid->data, cid->datalen);
    return 0;
}

static void app_error(sx_h3_conn *c, int rv)
{
    ngtcp2_ccerr_set_application_error(&c->ccerr, nghttp3_err_infer_quic_app_error_code(rv), NULL, 0);
}

static int h3_setup(sx_h3_conn *c);

static int recv_stream_data(ngtcp2_conn *q, uint32_t flags, int64_t stream_id, uint64_t offset, const uint8_t *data, size_t datalen, void *user_data, void *stream_user_data)
{
    (void) offset;
    (void) stream_user_data;
    sx_h3_conn *c = user_data;
    if (h3_setup(c) != 0) {
        return NGTCP2_ERR_CALLBACK_FAILURE;
    }
    nghttp3_ssize n = nghttp3_conn_read_stream2(c->h3, stream_id, data, datalen, (flags & NGTCP2_STREAM_DATA_FLAG_FIN) != 0, c->shard->ts);
    if (n < 0) {
        app_error(c, (int) n);
        return NGTCP2_ERR_CALLBACK_FAILURE;
    }
    ngtcp2_conn_extend_max_stream_offset(q, stream_id, (uint64_t) n);
    ngtcp2_conn_extend_max_offset(q, (uint64_t) n);
    return 0;
}

static int acked_stream_data_offset(ngtcp2_conn *q, int64_t stream_id, uint64_t offset, uint64_t datalen, void *user_data, void *stream_user_data)
{
    (void) q;
    (void) offset;
    (void) stream_user_data;
    sx_h3_conn *c = user_data;
    if (c->h3 == NULL) {
        return 0;
    }
    int rv = nghttp3_conn_add_ack_offset(c->h3, stream_id, datalen);
    if (rv != 0) {
        app_error(c, rv);
        return NGTCP2_ERR_CALLBACK_FAILURE;
    }
    return 0;
}

static int stream_close(ngtcp2_conn *q, uint32_t flags, int64_t stream_id, uint64_t app_error_code, void *user_data, void *stream_user_data)
{
    (void) stream_user_data;
    sx_h3_conn *c = user_data;
    if (!(flags & NGTCP2_STREAM_CLOSE_FLAG_APP_ERROR_CODE_SET)) {
        app_error_code = NGHTTP3_H3_NO_ERROR;
    }
    if (c->h3 != NULL) {
        int rv = nghttp3_conn_close_stream(c->h3, stream_id, app_error_code);
        if (rv != 0 && rv != NGHTTP3_ERR_STREAM_NOT_FOUND) {
            app_error(c, rv);
            return NGTCP2_ERR_CALLBACK_FAILURE;
        }
    }
    if (!c->shard->ctx->client && ngtcp2_is_bidi_stream(stream_id)) {
        ngtcp2_conn_extend_max_streams_bidi(q, 1);
    }
    return 0;
}

static int stream_reset(ngtcp2_conn *q, int64_t stream_id, uint64_t final_size, uint64_t app_error_code, void *user_data, void *stream_user_data)
{
    (void) q;
    (void) final_size;
    (void) app_error_code;
    (void) stream_user_data;
    sx_h3_conn *c = user_data;
    if (c->h3 != NULL) {
        int rv = nghttp3_conn_shutdown_stream_read(c->h3, stream_id);
        if (rv != 0) {
            app_error(c, rv);
            return NGTCP2_ERR_CALLBACK_FAILURE;
        }
    }
    return 0;
}

/* This endpoint reads the stream no more: ngtcp2 calls it for a local
 * STOP_SENDING. */
static int stream_stop_sending(ngtcp2_conn *q, int64_t stream_id, uint64_t app_error_code, void *user_data, void *stream_user_data)
{
    return stream_reset(q, stream_id, 0, app_error_code, user_data, stream_user_data);
}

/* The peer sent STOP_SENDING: nghttp3 writes the stream no more. ngtcp2
 * resets the send side itself once this returns (RFC 9000, section 3.5). */
static int recv_stop_sending(ngtcp2_conn *q, int64_t stream_id, uint64_t app_error_code, void *user_data, void *stream_user_data)
{
    (void) q;
    (void) app_error_code;
    (void) stream_user_data;
    sx_h3_conn *c = user_data;
    if (c->h3 != NULL) {
        nghttp3_conn_shutdown_stream_write(c->h3, stream_id);
    }
    return 0;
}

static int extend_max_remote_streams_bidi(ngtcp2_conn *q, uint64_t max_streams, void *user_data)
{
    (void) q;
    sx_h3_conn *c = user_data;
    if (c->h3 != NULL) {
        nghttp3_conn_set_max_client_streams_bidi(c->h3, max_streams);
    }
    return 0;
}

static int extend_max_stream_data(ngtcp2_conn *q, int64_t stream_id, uint64_t max_data, void *user_data, void *stream_user_data)
{
    (void) q;
    (void) max_data;
    (void) stream_user_data;
    sx_h3_conn *c = user_data;
    if (c->h3 != NULL) {
        int rv = nghttp3_conn_unblock_stream(c->h3, stream_id);
        if (rv != 0) {
            app_error(c, rv);
            return NGTCP2_ERR_CALLBACK_FAILURE;
        }
    }
    return 0;
}

static int handshake_completed(ngtcp2_conn *q, void *user_data)
{
    (void) q;
    return h3_setup(user_data) == 0 ? 0 : NGTCP2_ERR_CALLBACK_FAILURE;
}

/* ── nghttp3 callbacks ───────────────────────────────────────────────── */

static int h3_stream_close(nghttp3_conn *h3, int64_t stream_id, uint64_t app_error_code, void *conn_user_data, void *stream_user_data)
{
    (void) h3;
    (void) stream_id;
    (void) app_error_code;
    sx_h3_conn *c = conn_user_data;
    /* A client keeps its response until the shard is freed. */
    if (stream_user_data != NULL && !c->shard->ctx->client) {
        stream_free(stream_user_data);
    }
    return 0;
}

static int h3_consume(sx_h3_conn *c, int64_t stream_id, size_t n)
{
    ngtcp2_conn_extend_max_stream_offset(c->q, stream_id, n);
    ngtcp2_conn_extend_max_offset(c->q, n);
    return 0;
}

static int h3_recv_data(nghttp3_conn *h3, int64_t stream_id, const uint8_t *data, size_t datalen, void *conn_user_data, void *stream_user_data)
{
    (void) h3;
    sx_h3_stream *s = stream_user_data;
    if (s == NULL) {
        return NGHTTP3_ERR_CALLBACK_FAILURE;
    }
    sx_h3_conn *c = conn_user_data;
    if (s->reject == 0 && !c->shard->ctx->client && datalen > c->shard->max_body - s->body.len) {
        s->reject = 413;
    }
    if (s->reject == 0 && buf_put(&c->shard->ctx->mem, &s->body, data, datalen) != 0) {
        return NGHTTP3_ERR_CALLBACK_FAILURE;
    }
    return h3_consume(c, stream_id, datalen);
}

static int h3_deferred_consume(nghttp3_conn *h3, int64_t stream_id, size_t consumed, void *conn_user_data, void *stream_user_data)
{
    (void) h3;
    (void) stream_user_data;
    return h3_consume(conn_user_data, stream_id, consumed);
}

static int h3_begin_headers(nghttp3_conn *h3, int64_t stream_id, void *conn_user_data, void *stream_user_data)
{
    sx_h3_conn *c = conn_user_data;
    if (stream_user_data != NULL) {
        return 0;
    }
    sx_h3_stream *s = stream_new(c, stream_id);
    if (s == NULL) {
        return NGHTTP3_ERR_CALLBACK_FAILURE;
    }
    s->next = c->streams;
    if (c->streams != NULL) {
        c->streams->prev = s;
    }
    c->streams = s;
    nghttp3_conn_set_stream_user_data(h3, stream_id, s);
    return 0;
}

/* Keeps the value `v` of the pseudo-header field `slot` (method, path,
 * authority, scheme) in the head of `s`. */
static int pseudo_put(sx_h3_stream *s, int slot, nghttp3_vec v)
{
    size_t vo = s->head.len;
    if (buf_put(&s->shard->ctx->mem, &s->head, v.base, v.len) != 0) {
        return NGHTTP3_ERR_CALLBACK_FAILURE;
    }
    s->pseudo[slot][0] = vo;
    s->pseudo[slot][1] = v.len;
    return 0;
}

static int h3_recv_header(nghttp3_conn *h3, int64_t stream_id, int32_t token, nghttp3_rcbuf *name, nghttp3_rcbuf *value, uint8_t flags, void *conn_user_data, void *stream_user_data)
{
    (void) h3;
    (void) stream_id;
    (void) flags;
    sx_h3_conn *c = conn_user_data;
    sx_h3_stream *s = stream_user_data;
    if (s == NULL) {
        return 0;
    }
    nghttp3_vec n = nghttp3_rcbuf_get_buf(name);
    nghttp3_vec v = nghttp3_rcbuf_get_buf(value);
    if (c->shard->ctx->client && token == NGHTTP3_QPACK_TOKEN__STATUS) {
        int32_t st = 0;
        for (size_t i = 0; i < v.len; i++) {
            st = st * 10 + (v.base[i] - '0');
        }
        s->status = st;
        return 0;
    }
    sx_h3_shard *sh = c->shard;
    if (s->reject != 0) {
        return 0;
    }
    size_t nf = s->field.len / sizeof(sx_h3_field);
    if (n.len + v.len > sh->max_head - s->head.len || nf >= sh->max_fields) {
        s->reject = 431;
        return 0;
    }
    switch (token) {
    case NGHTTP3_QPACK_TOKEN__METHOD:
        return pseudo_put(s, 0, v);
    case NGHTTP3_QPACK_TOKEN__PATH:
        return pseudo_put(s, 1, v);
    case NGHTTP3_QPACK_TOKEN__AUTHORITY:
        return pseudo_put(s, 2, v);
    case NGHTTP3_QPACK_TOKEN__SCHEME:
        return pseudo_put(s, 3, v);
    }
    const sx_h3_mem *m = &sh->ctx->mem;
    sx_h3_field f = { s->head.len, n.len, s->head.len + n.len, v.len };
    if (buf_put(m, &s->head, n.base, n.len) != 0 || buf_put(m, &s->head, v.base, v.len) != 0) {
        return NGHTTP3_ERR_CALLBACK_FAILURE;
    }
    return buf_put(m, &s->field, (const uint8_t *) &f, sizeof(f)) == 0 ? 0 : NGHTTP3_ERR_CALLBACK_FAILURE;
}

/* Resets both sides of the stream `id` of `c` with an internal error. */
static void stream_abort(sx_h3_conn *c, int64_t id)
{
    ngtcp2_conn_shutdown_stream(c->q, 0, id, NGHTTP3_H3_INTERNAL_ERROR);
    mark_dirty(c);
}

/* Answers the request of `s` with its status `reject` and no body. */
static void stream_refuse(sx_h3_conn *c, sx_h3_stream *s)
{
    char st[3] = { (char) ('0' + s->reject / 100), (char) ('0' + s->reject / 10 % 10), (char) ('0' + s->reject % 10) };
    nghttp3_nv nv[2] = {
        { (const uint8_t *) ":status", (const uint8_t *) st, 7, 3, NGHTTP3_NV_FLAG_NONE },
        { (const uint8_t *) "content-length", (const uint8_t *) "0", 14, 1, NGHTTP3_NV_FLAG_NONE },
    };
    if (nghttp3_conn_submit_response(c->h3, s->id, nv, 2, NULL) != 0) {
        stream_abort(c, s->id);
        return;
    }
    mark_dirty(c);
}

static int h3_end_stream(nghttp3_conn *h3, int64_t stream_id, void *conn_user_data, void *stream_user_data)
{
    (void) h3;
    (void) stream_id;
    sx_h3_conn *c = conn_user_data;
    sx_h3_stream *s = stream_user_data;
    if (s == NULL) {
        return 0;
    }
    if (c->shard->ctx->client) {
        c->done = 1;
        return 0;
    }
    sx_h3_shard *sh = c->shard;
    if (s->reject != 0) {
        stream_refuse(c, s);
        return 0;
    }
    s->ready = 1;
    s->ready_next = NULL;
    if (sh->ready_tail != NULL) {
        sh->ready_tail->ready_next = s;
    } else {
        sh->ready_head = s;
    }
    sh->ready_tail = s;
    return 0;
}

static int h3_stop_sending(nghttp3_conn *h3, int64_t stream_id, uint64_t app_error_code, void *conn_user_data, void *stream_user_data)
{
    (void) h3;
    (void) stream_user_data;
    sx_h3_conn *c = conn_user_data;
    return ngtcp2_conn_shutdown_stream_read(c->q, 0, stream_id, app_error_code) == 0 ? 0 : NGHTTP3_ERR_CALLBACK_FAILURE;
}

static int h3_reset_stream(nghttp3_conn *h3, int64_t stream_id, uint64_t app_error_code, void *conn_user_data, void *stream_user_data)
{
    (void) h3;
    (void) stream_user_data;
    sx_h3_conn *c = conn_user_data;
    return ngtcp2_conn_shutdown_stream_write(c->q, 0, stream_id, app_error_code) == 0 ? 0 : NGHTTP3_ERR_CALLBACK_FAILURE;
}

static int h3_setup(sx_h3_conn *c)
{
    if (c->h3 != NULL) {
        return 0;
    }
    if (ngtcp2_conn_get_streams_uni_left(c->q) < 3) {
        return -1;
    }
    nghttp3_callbacks cb = {
        .stream_close = h3_stream_close,
        .recv_data = h3_recv_data,
        .deferred_consume = h3_deferred_consume,
        .begin_headers = h3_begin_headers,
        .recv_header = h3_recv_header,
        .stop_sending = h3_stop_sending,
        .end_stream = h3_end_stream,
        .reset_stream = h3_reset_stream,
        .rand = h3_rand,
    };
    nghttp3_settings settings;
    nghttp3_settings_default(&settings);
    settings.qpack_max_dtable_capacity = 0;
    settings.qpack_blocked_streams = 0;
    if (!c->shard->ctx->client) {
        settings.max_field_section_size = c->shard->max_head;
    }
    const nghttp3_mem *hmem = &c->shard->ctx->hmem;
    int rv = c->shard->ctx->client ? nghttp3_conn_client_new(&c->h3, &cb, &settings, hmem, c)
                                   : nghttp3_conn_server_new(&c->h3, &cb, &settings, hmem, c);
    if (rv != 0) {
        return -1;
    }
    if (!c->shard->ctx->client) {
        const ngtcp2_transport_params *lp = ngtcp2_conn_get_local_transport_params(c->q);
        nghttp3_conn_set_max_client_streams_bidi(c->h3, lp->initial_max_streams_bidi);
    }
    int64_t ctrl, enc, dec;
    if (ngtcp2_conn_open_uni_stream(c->q, &ctrl, NULL) != 0 || nghttp3_conn_bind_control_stream(c->h3, ctrl) != 0 ||
        ngtcp2_conn_open_uni_stream(c->q, &enc, NULL) != 0 || ngtcp2_conn_open_uni_stream(c->q, &dec, NULL) != 0 ||
        nghttp3_conn_bind_qpack_streams(c->h3, enc, dec) != 0) {
        return -1;
    }
    return 0;
}

static const ngtcp2_callbacks server_callbacks = {
    .recv_client_initial = ngtcp2_crypto_recv_client_initial_cb,
    .recv_crypto_data = ngtcp2_crypto_recv_crypto_data_cb,
    .handshake_completed = handshake_completed,
    .encrypt = ngtcp2_crypto_encrypt_cb,
    .decrypt = ngtcp2_crypto_decrypt_cb,
    .hp_mask = ngtcp2_crypto_hp_mask_cb,
    .recv_stream_data = recv_stream_data,
    .acked_stream_data_offset = acked_stream_data_offset,
    .stream_close = stream_close,
    .rand = rand_cb,
    .get_new_connection_id = get_new_connection_id,
    .remove_connection_id = remove_connection_id,
    .update_key = ngtcp2_crypto_update_key_cb,
    .stream_reset = stream_reset,
    .extend_max_remote_streams_bidi = extend_max_remote_streams_bidi,
    .extend_max_stream_data = extend_max_stream_data,
    .delete_crypto_aead_ctx = ngtcp2_crypto_delete_crypto_aead_ctx_cb,
    .delete_crypto_cipher_ctx = ngtcp2_crypto_delete_crypto_cipher_ctx_cb,
    .get_path_challenge_data = ngtcp2_crypto_get_path_challenge_data_cb,
    .stream_stop_sending = stream_stop_sending,
    .version_negotiation = ngtcp2_crypto_version_negotiation_cb,
    .recv_stop_sending = recv_stop_sending,
};

static const ngtcp2_callbacks client_callbacks = {
    .client_initial = ngtcp2_crypto_client_initial_cb,
    .recv_crypto_data = ngtcp2_crypto_recv_crypto_data_cb,
    .handshake_completed = handshake_completed,
    .encrypt = ngtcp2_crypto_encrypt_cb,
    .decrypt = ngtcp2_crypto_decrypt_cb,
    .hp_mask = ngtcp2_crypto_hp_mask_cb,
    .recv_stream_data = recv_stream_data,
    .acked_stream_data_offset = acked_stream_data_offset,
    .stream_close = stream_close,
    .recv_retry = ngtcp2_crypto_recv_retry_cb,
    .rand = rand_cb,
    .get_new_connection_id = get_new_connection_id,
    .remove_connection_id = remove_connection_id,
    .update_key = ngtcp2_crypto_update_key_cb,
    .stream_reset = stream_reset,
    .extend_max_stream_data = extend_max_stream_data,
    .delete_crypto_aead_ctx = ngtcp2_crypto_delete_crypto_aead_ctx_cb,
    .delete_crypto_cipher_ctx = ngtcp2_crypto_delete_crypto_cipher_ctx_cb,
    .get_path_challenge_data = ngtcp2_crypto_get_path_challenge_data_cb,
    .stream_stop_sending = stream_stop_sending,
    .version_negotiation = ngtcp2_crypto_version_negotiation_cb,
    .recv_stop_sending = recv_stop_sending,
};

/* ── connections ─────────────────────────────────────────────────────── */

static sx_h3_conn *conn_alloc(sx_h3_shard *sh)
{
    sx_h3_conn *c = h3_calloc(&sh->ctx->mem, 1, sizeof(*c));
    if (c == NULL) {
        return NULL;
    }
    if (sh->heap_len == sh->heap_cap) {
        size_t cap = sh->heap_cap ? sh->heap_cap * 2 : 64;
        sx_h3_conn **h = h3_realloc(&sh->ctx->mem, sh->heap, cap * sizeof(*h));
        if (h == NULL) {
            h3_free(&sh->ctx->mem, c);
            return NULL;
        }
        sh->heap = h;
        sh->heap_cap = cap;
    }
    c->shard = sh;
    c->ref.get_conn = get_conn;
    c->ref.user_data = c;
    ngtcp2_ccerr_default(&c->ccerr);
    c->next = sh->conns;
    if (sh->conns != NULL) {
        sh->conns->prev = c;
    }
    sh->conns = c;
    sh->nconns++;
    c->heap_at = sh->heap_len;
    c->heap_key = UINT64_MAX;
    sh->heap[sh->heap_len++] = c;
    return c;
}

static void settings_of(ngtcp2_settings *settings, ngtcp2_transport_params *params, sx_h3_ctx *ctx, uint64_t ts)
{
    ngtcp2_settings_default(settings);
    settings->initial_ts = ts;
    settings->max_tx_udp_payload_size = 1452;
    settings->cc_algo = NGTCP2_CC_ALGO_CUBIC;
    ngtcp2_transport_params_default(params);
    params->initial_max_stream_data_bidi_local = 256 * 1024;
    params->initial_max_stream_data_bidi_remote = 256 * 1024;
    params->initial_max_stream_data_uni = 256 * 1024;
    params->initial_max_data = 16 * 1024 * 1024;
    params->initial_max_streams_bidi = ctx->client ? 0 : 256;
    params->initial_max_streams_uni = 3;
    if (ctx->has_idle) {
        params->max_idle_timeout = ctx->idle_ns;
    }
    params->active_connection_id_limit = 7;
}

static sx_h3_conn *accept_conn(sx_h3_shard *sh, const uint8_t *data, size_t len, const ngtcp2_path *path, const ngtcp2_pkt_hd *hd)
{
    if (sh->has_max && (int64_t) sh->nconns >= sh->max_conns) {
        return NULL;
    }
    sx_h3_conn *c = conn_alloc(sh);
    if (c == NULL) {
        return NULL;
    }
    (void) data;
    (void) len;
    ngtcp2_cid scid;
    scid.datalen = SX_H3_SCIDLEN;
    RAND_bytes(scid.data, scid.datalen);
    ngtcp2_settings settings;
    ngtcp2_transport_params params;
    settings_of(&settings, &params, sh->ctx, sh->ts);
    params.original_dcid = hd->dcid;
    params.original_dcid_present = 1;
    params.stateless_reset_token_present = 1;
    if (ngtcp2_crypto_generate_stateless_reset_token(params.stateless_reset_token, sh->ctx->secret, sizeof(sh->ctx->secret), &scid) != 0 ||
        ngtcp2_conn_server_new(&c->q, &hd->scid, &scid, path, hd->version, &server_callbacks, &settings, &params, &sh->ctx->qmem, c) != 0) {
        conn_free(c);
        return NULL;
    }
    c->ssl = SSL_new(sh->ctx->ssl);
    if (c->ssl == NULL) {
        conn_free(c);
        return NULL;
    }
    SSL_set_app_data(c->ssl, &c->ref);
    SSL_set_accept_state(c->ssl);
    SSL_set_shed_handshake_config(c->ssl, 1);
    ngtcp2_conn_set_tls_native_handle(c->q, c->ssl);
    c->dcid0 = hd->dcid;
    if (cid_add(sh, scid.data, scid.datalen, c) != 0 || cid_add(sh, hd->dcid.data, hd->dcid.datalen, c) != 0) {
        conn_free(c);
        return NULL;
    }
    return c;
}

static void start_close(sx_h3_conn *c, uint64_t ts)
{
    c->closing = 1;
    c->close_at = ts + 3 * ngtcp2_conn_get_pto(c->q);
    conn_timer(c);
}

/* Writes the CONNECTION_CLOSE of `c` once, and resends it for each later
 * packet of the peer until the closing period ends. */
static void close_conn(sx_h3_conn *c, int liberr, uint64_t ts)
{
    if (c->closing) {
        return;
    }
    if (liberr == NGTCP2_ERR_DROP_CONN || liberr == NGTCP2_ERR_IDLE_CLOSE || ngtcp2_conn_in_draining_period(c->q)) {
        start_close(c, ts);
        c->close_at = ts;
        conn_timer(c);
        return;
    }
    if (liberr == NGTCP2_ERR_DRAINING) {
        start_close(c, ts);
        return;
    }
    if (c->ccerr.type == NGTCP2_CCERR_TYPE_TRANSPORT && c->ccerr.error_code == 0 && liberr != 0) {
        if (liberr == NGTCP2_ERR_CRYPTO) {
            ngtcp2_ccerr_set_tls_alert(&c->ccerr, ngtcp2_conn_get_tls_alert(c->q), NULL, 0);
        } else {
            ngtcp2_ccerr_set_liberr(&c->ccerr, liberr, NULL, 0);
        }
    }
    uint8_t buf[1500];
    ngtcp2_path_storage ps;
    ngtcp2_path_storage_zero(&ps);
    ngtcp2_pkt_info pi;
    ngtcp2_ssize n = ngtcp2_conn_write_connection_close(c->q, &ps.path, &pi, buf, sizeof(buf), &c->ccerr, ts);
    start_close(c, ts);
    if (n > 0) {
        c->close_pkt = h3_malloc(&c->shard->ctx->mem, (size_t) n);
        if (c->close_pkt != NULL) {
            memcpy(c->close_pkt, buf, (size_t) n);
            c->close_len = (size_t) n;
            c->send_close = 1;
            mark_dirty(c);
        }
    }
}

static void conn_read(sx_h3_conn *c, const ngtcp2_path *path, const uint8_t *data, size_t len, uint32_t ecn, uint64_t ts)
{
    if (c->closing) {
        if (c->close_pkt != NULL) {
            c->send_close = 1;
            mark_dirty(c);
        }
        return;
    }
    ngtcp2_pkt_info pi = { .ecn = (uint8_t) ecn };
    int rv = ngtcp2_conn_read_pkt(c->q, path, &pi, data, len, ts);
    if (rv != 0) {
        close_conn(c, rv, ts);
        return;
    }
    mark_dirty(c);
    conn_timer(c);
}

/* Takes one datagram from `remote`, at the monotonic time `ts` in
 * nanoseconds. */
void sx_h3_shard_recv(sx_h3_shard *sh, const uint8_t *data, int64_t len, const struct sockaddr *remote, uint32_t remote_len, uint32_t ecn, uint64_t ts)
{
    sh->ts = ts;
    ngtcp2_version_cid vc;
    int rv = ngtcp2_pkt_decode_version_cid(&vc, data, (size_t) len, SX_H3_SCIDLEN);
    if (rv != 0) {
        return;
    }
    ngtcp2_path path = {
        .local = { .addr = (ngtcp2_sockaddr *) &sh->local, .addrlen = sh->local_len },
        .remote = { .addr = (ngtcp2_sockaddr *) remote, .addrlen = remote_len },
    };
    sx_h3_conn *c = cid_find(sh, vc.dcid, vc.dcidlen);
    if (c == NULL) {
        if (sh->ctx->client) {
            return;
        }
        ngtcp2_pkt_hd hd;
        if (ngtcp2_accept(&hd, data, (size_t) len) != 0) {
            return;
        }
        c = accept_conn(sh, data, (size_t) len, &path, &hd);
        if (c == NULL) {
            return;
        }
    }
    conn_read(c, &path, data, (size_t) len, ecn, ts);
}

/* The `len` bytes at `off` of the head `h`. A head with no bytes yet has
 * no buffer, and an empty field of it is the empty string. */
static sx_str str_at(const uint8_t *h, size_t off, size_t len)
{
    if (len == 0) {
        return (sx_str) { NULL, 0 };
    }
    return (sx_str) { h + off, (int64_t) len };
}

/* Gives the next complete request, or 0 where none waits. */
int sx_h3_shard_next(sx_h3_shard *sh, sx_h3_req *out)
{
    sx_h3_stream *s = sh->ready_head;
    if (s == NULL) {
        return 0;
    }
    sh->ready_head = s->ready_next;
    if (sh->ready_head == NULL) {
        sh->ready_tail = NULL;
    }
    s->ready = 0;
    s->held = 1;
    const uint8_t *h = s->head.p;
    out->stream = s;
    out->method = str_at(h, s->pseudo[0][0], s->pseudo[0][1]);
    out->path = str_at(h, s->pseudo[1][0], s->pseudo[1][1]);
    out->authority = str_at(h, s->pseudo[2][0], s->pseudo[2][1]);
    out->scheme = str_at(h, s->pseudo[3][0], s->pseudo[3][1]);
    /* Each sx_h3_field becomes a (name, value) pair of sx strings in
     * place. */
    size_t nf = s->field.len / sizeof(sx_h3_field);
    sx_h3_field *fe = (sx_h3_field *) s->field.p;
    sx_str *f = (sx_str *) s->field.p;
    for (size_t i = 0; i < nf; i++) {
        sx_h3_field e = fe[i];
        f[2 * i] = str_at(h, e.name, e.name_len);
        f[2 * i + 1] = str_at(h, e.value, e.value_len);
    }
    out->fields = f;
    out->nfields = (int64_t) nf;
    out->body = (sx_str) { s->body.p, (int64_t) s->body.len };
    return 1;
}

static nghttp3_ssize read_body(nghttp3_conn *h3, int64_t stream_id, nghttp3_vec *vec, size_t veccnt, uint32_t *pflags, void *conn_user_data, void *stream_user_data)
{
    (void) h3;
    (void) stream_id;
    (void) veccnt;
    (void) conn_user_data;
    sx_h3_stream *s = stream_user_data;
    *pflags |= NGHTTP3_DATA_FLAG_EOF;
    if (s->resp_sent) {
        return 0;
    }
    s->resp_sent = 1;
    vec[0].base = (uint8_t *) s->resp;
    vec[0].len = s->resp_len;
    return 1;
}

static const nghttp3_data_reader body_reader = { .read_data = read_body };

/* Answers the request of `s` with `status` (100 to 599), the fields
 * `fields` (name, value pairs, names in lower case) and, where `with_body`
 * is set, the `body_len` bytes at `body`: a copy where `copy` is set, else
 * the bytes that the sx side lends until the stream is freed. `token`,
 * where it is not null, is the hold of those bytes, which `release` of the
 * allocator ends when the stream is freed. The sx side holds `s` no more.
 * Gives 1, or 0 where the stream closed while the sx side held it, or
 * cannot take the response: the stream is then reset. */
int sx_h3_respond(sx_h3_stream *s, int32_t status, const sx_str *fields, int64_t nfields, const uint8_t *body, int64_t body_len, int32_t with_body, int32_t copy, void *token)
{
    const sx_h3_mem *m = &s->shard->ctx->mem;
    s->held = 0;
    s->token = token;
    sx_h3_conn *c = s->conn;
    if (c == NULL) {
        stream_del(s);
        return 0;
    }
    char st[3] = { (char) ('0' + status / 100), (char) ('0' + status / 10 % 10), (char) ('0' + status % 10) };
    nghttp3_nv stack[32];
    nghttp3_nv *nv = stack;
    size_t n = (size_t) nfields + 1;
    if (n > 32) {
        nv = h3_malloc(m, n * sizeof(*nv));
        if (nv == NULL) {
            stream_abort(c, s->id);
            return 0;
        }
    }
    nv[0] = (nghttp3_nv) { (const uint8_t *) ":status", (const uint8_t *) st, 7, 3, NGHTTP3_NV_FLAG_NONE };
    for (int64_t i = 0; i < nfields; i++) {
        nv[i + 1] = (nghttp3_nv) { fields[2 * i].ptr, fields[2 * i + 1].ptr, (size_t) fields[2 * i].len, (size_t) fields[2 * i + 1].len, NGHTTP3_NV_FLAG_NONE };
    }
    const nghttp3_data_reader *dr = NULL;
    if (with_body && body_len > 0) {
        if (!copy) {
            s->resp = body;
        } else if ((size_t) body_len <= sizeof(s->small)) {
            memcpy(s->small, body, (size_t) body_len);
            s->resp = s->small;
        } else {
            uint8_t *p = h3_malloc(m, (size_t) body_len);
            if (p == NULL) {
                if (nv != stack) {
                    h3_free(m, nv);
                }
                stream_abort(c, s->id);
                return 0;
            }
            memcpy(p, body, (size_t) body_len);
            s->resp = p;
            s->resp_owned = 1;
        }
        s->resp_len = (size_t) body_len;
        dr = &body_reader;
    }
    int rv = nghttp3_conn_submit_response(c->h3, s->id, nv, n, dr);
    if (nv != stack) {
        h3_free(m, nv);
    }
    if (rv != 0) {
        stream_abort(c, s->id);
        return 0;
    }
    mark_dirty(c);
    return 1;
}

static ngtcp2_ssize write_pkt(ngtcp2_conn *q, ngtcp2_path *path, ngtcp2_pkt_info *pi, uint8_t *dest, size_t destlen, ngtcp2_tstamp ts, void *user_data)
{
    sx_h3_conn *c = user_data;
    for (;;) {
        int64_t stream_id = -1;
        int fin = 0;
        nghttp3_vec vec[16];
        nghttp3_ssize sveccnt = 0;
        if (c->h3 != NULL && ngtcp2_conn_get_max_data_left(q)) {
            sveccnt = nghttp3_conn_writev_stream(c->h3, &stream_id, &fin, vec, 16);
            if (sveccnt < 0) {
                app_error(c, (int) sveccnt);
                return NGTCP2_ERR_CALLBACK_FAILURE;
            }
        }
        ngtcp2_ssize ndatalen;
        uint32_t flags = NGTCP2_WRITE_STREAM_FLAG_MORE;
        if (fin) {
            flags |= NGTCP2_WRITE_STREAM_FLAG_FIN;
        }
        ngtcp2_ssize nwrite = ngtcp2_conn_writev_stream(q, path, pi, dest, destlen, &ndatalen, flags, stream_id, (const ngtcp2_vec *) vec, (size_t) sveccnt, ts);
        if (nwrite < 0) {
            switch (nwrite) {
            case NGTCP2_ERR_STREAM_DATA_BLOCKED:
                nghttp3_conn_block_stream(c->h3, stream_id);
                continue;
            case NGTCP2_ERR_STREAM_SHUT_WR:
                nghttp3_conn_shutdown_stream_write(c->h3, stream_id);
                continue;
            case NGTCP2_ERR_WRITE_MORE:
                if (nghttp3_conn_add_write_offset(c->h3, stream_id, (uint64_t) ndatalen) != 0) {
                    return NGTCP2_ERR_CALLBACK_FAILURE;
                }
                continue;
            }
            return nwrite;
        }
        if (ndatalen >= 0 && nghttp3_conn_add_write_offset(c->h3, stream_id, (uint64_t) ndatalen) != 0) {
            return NGTCP2_ERR_CALLBACK_FAILURE;
        }
        return nwrite;
    }
}

/* Writes the next batch of packets into the `cap` bytes at `buf`, and gives
 * its length, or 0 where no connection has packets to send. */
int64_t sx_h3_shard_flush(sx_h3_shard *sh, uint8_t *buf, int64_t cap, sx_h3_out *out, uint64_t ts)
{
    sh->ts = ts;
    while (sh->dirty_head != NULL) {
        sx_h3_conn *c = sh->dirty_head;
        if (c->closing) {
            sh->dirty_head = c->dirty_next;
            if (sh->dirty_head == NULL) {
                sh->dirty_tail = NULL;
            }
            c->dirty = 0;
            if (c->send_close && c->close_pkt != NULL && (int64_t) c->close_len <= cap) {
                c->send_close = 0;
                const ngtcp2_path *p = ngtcp2_conn_get_path(c->q);
                memcpy(&out->addr, p->remote.addr, p->remote.addrlen);
                out->addr_len = p->remote.addrlen;
                out->ecn = 0;
                out->gso = (int64_t) c->close_len;
                memcpy(buf, c->close_pkt, c->close_len);
                return (int64_t) c->close_len;
            }
            continue;
        }
        ngtcp2_path_storage ps;
        ngtcp2_path_storage_zero(&ps);
        ngtcp2_pkt_info pi = { 0 };
        size_t gso = 0;
        ngtcp2_ssize n = ngtcp2_conn_write_aggregate_pkt(c->q, &ps.path, &pi, buf, (size_t) cap, &gso, write_pkt, ts);
        if (n < 0) {
            sh->dirty_head = c->dirty_next;
            if (sh->dirty_head == NULL) {
                sh->dirty_tail = NULL;
            }
            c->dirty = 0;
            close_conn(c, (int) n, ts);
            continue;
        }
        conn_timer(c);
        if (n == 0) {
            sh->dirty_head = c->dirty_next;
            if (sh->dirty_head == NULL) {
                sh->dirty_tail = NULL;
            }
            c->dirty = 0;
            continue;
        }
        memcpy(&out->addr, ps.path.remote.addr, ps.path.remote.addrlen);
        out->addr_len = ps.path.remote.addrlen;
        out->ecn = pi.ecn;
        out->gso = (int64_t) gso;
        if (c->dirty_next != NULL) {
            sh->dirty_head = c->dirty_next;
            c->dirty_next = NULL;
            sh->dirty_tail->dirty_next = c;
            sh->dirty_tail = c;
        }
        return (int64_t) n;
    }
    return 0;
}

/* Gives 1 and the earliest timer of the connections in `at`, or 0 where
 * no connection has a timer (ngtcp2 gives UINT64_MAX for none). */
int sx_h3_shard_expiry(sx_h3_shard *sh, uint64_t *at)
{
    if (sh->heap_len == 0 || sh->heap[0]->heap_key == UINT64_MAX) {
        return 0;
    }
    *at = sh->heap[0]->heap_key;
    return 1;
}

/* Runs each timer due at `ts`: a connection past its closing period or
 * idle timeout is freed. */
void sx_h3_shard_expire(sx_h3_shard *sh, uint64_t ts)
{
    sh->ts = ts;
    while (sh->heap_len > 0 && sh->heap[0]->heap_key <= ts) {
        sx_h3_conn *c = sh->heap[0];
        if (c->closing) {
            conn_free(c);
            continue;
        }
        int rv = ngtcp2_conn_handle_expiry(c->q, ts);
        if (rv != 0) {
            close_conn(c, rv, ts);
            if (c->closing && c->close_at <= ts) {
                conn_free(c);
            }
            continue;
        }
        mark_dirty(c);
        conn_timer(c);
        if (c->heap_key <= ts) {
            /* The timer stays due until the next write: write first. */
            break;
        }
    }
}

/* ── the client, for loopback tests ──────────────────────────────────── */

/* Opens a connection from `local` to `remote` on a client shard, and gives
 * 0, or -1 where it cannot. */
int sx_h3_client_connect(sx_h3_shard *sh, const struct sockaddr *remote, uint32_t remote_len, const uint8_t *host, uint64_t ts)
{
    sh->ts = ts;
    sx_h3_conn *c = conn_alloc(sh);
    if (c == NULL) {
        return -1;
    }
    ngtcp2_cid dcid, scid;
    dcid.datalen = 18;
    scid.datalen = SX_H3_SCIDLEN;
    RAND_bytes(dcid.data, dcid.datalen);
    RAND_bytes(scid.data, scid.datalen);
    ngtcp2_settings settings;
    ngtcp2_transport_params params;
    settings_of(&settings, &params, sh->ctx, ts);
    params.initial_max_stream_data_bidi_local = 4 * 1024 * 1024;
    ngtcp2_path path = {
        .local = { .addr = (ngtcp2_sockaddr *) &sh->local, .addrlen = sh->local_len },
        .remote = { .addr = (ngtcp2_sockaddr *) remote, .addrlen = remote_len },
    };
    if (ngtcp2_conn_client_new(&c->q, &dcid, &scid, &path, NGTCP2_PROTO_VER_V1, &client_callbacks, &settings, &params, &sh->ctx->qmem, c) != 0) {
        conn_free(c);
        return -1;
    }
    c->ssl = SSL_new(sh->ctx->ssl);
    if (c->ssl == NULL) {
        conn_free(c);
        return -1;
    }
    static const uint8_t alpn[] = { 2, 'h', '3' };
    SSL_set_app_data(c->ssl, &c->ref);
    SSL_set_connect_state(c->ssl);
    SSL_set_alpn_protos(c->ssl, alpn, sizeof(alpn));
    SSL_set_tlsext_host_name(c->ssl, (const char *) host);
    ngtcp2_conn_set_tls_native_handle(c->q, c->ssl);
    if (cid_add(sh, scid.data, scid.datalen, c) != 0) {
        conn_free(c);
        return -1;
    }
    mark_dirty(c);
    conn_timer(c);
    return 0;
}

/* Sends a request for `path` on the client's connection where it has none
 * yet, once its handshake is done, with the `nfields` (name, value) pairs
 * of `fields` and the `body_len` bytes at `body`, which the caller keeps
 * until the response. Gives 1 when the request is out. */
int sx_h3_client_request(sx_h3_shard *sh, const sx_str *method, const sx_str *path, const sx_str *authority, const sx_str *fields, int64_t nfields, const sx_str *body)
{
    sx_h3_conn *c = sh->conns;
    if (c == NULL || c->h3 == NULL || c->closing) {
        return 0;
    }
    if (c->requested) {
        return 1;
    }
    if (nfields > 12) {
        return 0;
    }
    int64_t sid;
    if (ngtcp2_conn_open_bidi_stream(c->q, &sid, NULL) != 0) {
        return 0;
    }
    nghttp3_nv nv[16] = {
        { (const uint8_t *) ":method", method->ptr, 7, (size_t) method->len, NGHTTP3_NV_FLAG_NONE },
        { (const uint8_t *) ":scheme", (const uint8_t *) "https", 7, 5, NGHTTP3_NV_FLAG_NONE },
        { (const uint8_t *) ":authority", authority->ptr, 10, (size_t) authority->len, NGHTTP3_NV_FLAG_NONE },
        { (const uint8_t *) ":path", path->ptr, 5, (size_t) path->len, NGHTTP3_NV_FLAG_NONE },
    };
    for (int64_t i = 0; i < nfields; i++) {
        nv[4 + i] = (nghttp3_nv) { fields[2 * i].ptr, fields[2 * i + 1].ptr, (size_t) fields[2 * i].len, (size_t) fields[2 * i + 1].len, NGHTTP3_NV_FLAG_NONE };
    }
    if (h3_begin_headers(c->h3, sid, c, NULL) != 0) {
        return 0;
    }
    sx_h3_stream *s = c->streams;
    const nghttp3_data_reader *dr = NULL;
    if (body->len > 0) {
        s->resp = body->ptr;
        s->resp_len = (size_t) body->len;
        dr = &body_reader;
    }
    if (nghttp3_conn_submit_request(c->h3, sid, nv, (size_t) (4 + nfields), dr, s) != 0) {
        return 0;
    }
    c->requested = 1;
    mark_dirty(c);
    return 1;
}

/* Gives 1 with the status of the response once its head came in, else 0. */
int sx_h3_client_status(sx_h3_shard *sh, int32_t *status)
{
    sx_h3_conn *c = sh->conns;
    if (c == NULL || c->streams == NULL || c->streams->status == 0) {
        return 0;
    }
    *status = c->streams->status;
    return 1;
}

/* Gives the count of the fields of the response named `name`, with the
 * value of the first in `value`. */
int64_t sx_h3_client_field(sx_h3_shard *sh, const sx_str *name, sx_str *value)
{
    sx_h3_conn *c = sh->conns;
    if (c == NULL || c->streams == NULL) {
        return 0;
    }
    sx_h3_stream *s = c->streams;
    size_t nf = s->field.len / sizeof(sx_h3_field);
    const sx_h3_field *fe = (const sx_h3_field *) s->field.p;
    int64_t count = 0;
    for (size_t i = 0; i < nf; i++) {
        if (fe[i].name_len == (size_t) name->len && memcmp(s->head.p + fe[i].name, name->ptr, fe[i].name_len) == 0) {
            if (count == 0) {
                *value = (sx_str) { s->head.p + fe[i].value, (int64_t) fe[i].value_len };
            }
            count++;
        }
    }
    return count;
}

/* Sends STOP_SENDING for the request of the client's connection: the
 * client reads its response no more. */
void sx_h3_client_stop(sx_h3_shard *sh)
{
    sx_h3_conn *c = sh->conns;
    if (c == NULL || c->streams == NULL) {
        return;
    }
    ngtcp2_conn_shutdown_stream_read(c->q, 0, c->streams->id, NGHTTP3_H3_REQUEST_CANCELLED);
    mark_dirty(c);
}

/* Gives 1 with the status and the body of the response once it is
 * complete, else 0. The body is borrowed until the shard is freed. */
int sx_h3_client_response(sx_h3_shard *sh, int32_t *status, sx_str *body)
{
    sx_h3_conn *c = sh->conns;
    if (c == NULL || !c->done || c->streams == NULL) {
        return 0;
    }
    *status = c->streams->status;
    *body = (sx_str) { c->streams->body.p, (int64_t) c->streams->body.len };
    return 1;
}
