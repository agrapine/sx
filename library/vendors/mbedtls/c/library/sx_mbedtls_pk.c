/*
 * sx-added: the PK operations that use what mbedTLS keeps as static inline
 * functions, which an `extern mbedtls` declaration cannot bind.
 */
#include "common.h"

#include "mbedtls/ecp.h"
#include "mbedtls/pk.h"
#include "mbedtls/rsa.h"

/* The curve of the EC key `pk` holds. `pk` can do MBEDTLS_PK_ECKEY. */
int sx_mbedtls_pk_ec_group(const mbedtls_pk_context *pk)
{
    return (int) mbedtls_ecp_keypair_get_group_id(mbedtls_pk_ec(*pk));
}

/*
 * Make `dst`, which mbedtls_pk_init set up, an RSA key with the parameters of
 * the RSA key `src` and a blinding state of its own. It reads only N, P, Q, D
 * and E of `src`, which a private-key operation of `src` does not change.
 */
int sx_mbedtls_pk_rsa_copy(mbedtls_pk_context *dst, const mbedtls_pk_context *src)
{
    mbedtls_mpi N, P, Q, D, E;
    int ret;

    mbedtls_mpi_init(&N);
    mbedtls_mpi_init(&P);
    mbedtls_mpi_init(&Q);
    mbedtls_mpi_init(&D);
    mbedtls_mpi_init(&E);
    ret = mbedtls_rsa_export(mbedtls_pk_rsa(*src), &N, &P, &Q, &D, &E);
    if (ret == 0) {
        ret = mbedtls_pk_setup(dst, mbedtls_pk_info_from_type(MBEDTLS_PK_RSA));
    }
    if (ret == 0) {
        ret = mbedtls_rsa_import(mbedtls_pk_rsa(*dst), &N, &P, &Q, &D, &E);
    }
    if (ret == 0) {
        ret = mbedtls_rsa_complete(mbedtls_pk_rsa(*dst));
    }
    mbedtls_mpi_free(&N);
    mbedtls_mpi_free(&P);
    mbedtls_mpi_free(&Q);
    mbedtls_mpi_free(&D);
    mbedtls_mpi_free(&E);
    return ret;
}
