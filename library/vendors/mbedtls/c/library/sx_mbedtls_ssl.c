/*
 * sx-added: the SSL accessors that the certificate callback of a server uses,
 * which mbedTLS keeps as static inline functions.
 */
#include "common.h"

#include "mbedtls/ssl.h"

/* Make `f_cert_cb` the certificate callback of the server config `conf`. */
void sx_mbedtls_ssl_conf_cert_cb(mbedtls_ssl_config *conf, mbedtls_ssl_hs_cb_t f_cert_cb)
{
    mbedtls_ssl_conf_cert_cb(conf, f_cert_cb);
}

/* The pointer of `ssl` that its callbacks read. */
void sx_mbedtls_ssl_set_user_data_p(mbedtls_ssl_context *ssl, void *p)
{
    mbedtls_ssl_set_user_data_p(ssl, p);
}

void *sx_mbedtls_ssl_get_user_data_p(mbedtls_ssl_context *ssl)
{
    return mbedtls_ssl_get_user_data_p(ssl);
}
