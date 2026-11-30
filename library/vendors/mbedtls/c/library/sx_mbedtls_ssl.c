/*
 * sx-added: the SSL accessors of the certificate callback of a server (its
 * registration and the pointers that it reads), which mbedTLS keeps as static
 * inline functions.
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

/* The pointer of the config `conf` that the callbacks of its contexts read. */
void sx_mbedtls_ssl_conf_set_user_data_p(mbedtls_ssl_config *conf, void *p)
{
    mbedtls_ssl_conf_set_user_data_p(conf, p);
}

/* The pointer of the config of `ssl`. mbedtls_ssl_conf_get_user_data_p only
 * reads the config that it takes as not const. */
void *sx_mbedtls_ssl_get_conf_user_data_p(const mbedtls_ssl_context *ssl)
{
    return mbedtls_ssl_conf_get_user_data_p((mbedtls_ssl_config *) mbedtls_ssl_context_get_config(ssl));
}
