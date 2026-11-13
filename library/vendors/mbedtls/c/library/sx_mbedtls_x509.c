/*
 * sx-added: what a certificate verify callback reads of the chain and the
 * session it is called for. The sx bindings hold both as opaque storage, and
 * mbedTLS keeps the hostname accessor static inline.
 */
#include "common.h"

#include "mbedtls/ssl.h"
#include "mbedtls/x509_crt.h"

/* The DER encoding of `crt`, `*len` bytes that `crt` owns. */
const unsigned char *sx_mbedtls_x509_crt_der(const mbedtls_x509_crt *crt, size_t *len)
{
    *len = crt->raw.len;
    return crt->raw.p;
}

/* The certificate after `crt` in its chain, NULL at the chain's end. */
const mbedtls_x509_crt *sx_mbedtls_x509_crt_next(const mbedtls_x509_crt *crt)
{
    return crt->next;
}

/* The name mbedtls_ssl_set_hostname gave `ssl`, NULL when it gave none. */
const char *sx_mbedtls_ssl_hostname(mbedtls_ssl_context *ssl)
{
    return mbedtls_ssl_get_hostname(ssl);
}
