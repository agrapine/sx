/*
 * sx-added: the SSL accessors of the certificate callback of a server (its
 * registration and the pointers that it reads), which mbedTLS keeps as static
 * inline functions, and a probe of the handshake state of a context.
 */
#include "common.h"

#include "mbedtls/ssl.h"
#include "mbedtls/ssl_ticket.h"
#include "ssl_misc.h"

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

/* 1 while `ssl` holds the state of a handshake, 0 when it holds none. */
int sx_mbedtls_ssl_handshake_held(const mbedtls_ssl_context *ssl)
{
    return ssl->handshake != NULL;
}

/* 1 when the TLS 1.3 handshake that the client `ssl` finished took a PSK key
 * exchange, as the resumption of a ticket's session does, 0 when not. */
int sx_mbedtls_ssl_tls13_client_resumed(const mbedtls_ssl_context *ssl)
{
    return ssl->handshake != NULL &&
           (ssl->handshake->key_exchange_mode &
            MBEDTLS_SSL_TLS1_3_KEY_EXCHANGE_MODE_PSK_ALL) != 0;
}

/* The opaque blobs of mbedtls.sx hold these contexts. */
_Static_assert(sizeof(mbedtls_ssl_context) <= 60 * 8, "mbedtls.SslContext is too small");
_Static_assert(sizeof(mbedtls_ssl_config) <= 48 * 8, "mbedtls.SslConfig is too small");
_Static_assert(sizeof(mbedtls_ssl_ticket_context) <= 46 * 8, "mbedtls.SslTicket is too small");
_Static_assert(sizeof(mbedtls_ssl_session) <= 66 * 8, "mbedtls.SslSession is too small");
