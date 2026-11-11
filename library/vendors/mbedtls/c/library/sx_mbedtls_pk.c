/*
 * sx-added: the PK accessors mbedTLS keeps as static inline functions, which
 * an `extern mbedtls` declaration cannot bind.
 */
#include "common.h"

#include "mbedtls/ecp.h"
#include "mbedtls/pk.h"

/* The curve of the EC key `pk` holds. `pk` can do MBEDTLS_PK_ECKEY. */
int sx_mbedtls_pk_ec_group(const mbedtls_pk_context *pk)
{
    return (int) mbedtls_ecp_keypair_get_group_id(mbedtls_pk_ec(*pk));
}
