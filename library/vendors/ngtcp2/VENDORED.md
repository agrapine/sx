# vendors/ngtcp2 — vendored ngtcp2

- **Upstream:** https://github.com/ngtcp2/ngtcp2
- **Tag:** `v1.26.0` (release tarball `ngtcp2-1.26.0.tar.xz`)
- **License:** MIT (see `LICENSE`, copied verbatim from upstream `COPYING`).

## Layout

```
ngtcp2.sx                      # the @import c unit and the sx bindings of c/sx/sx_h3.c
c/lib/*.c, c/lib/*.h           # the QUIC library
c/lib/includes/ngtcp2/*.h      # its public headers (version.h as the tarball generates it)
c/crypto/shared.c, shared.h    # the crypto layer that each TLS backend shares
c/crypto/boringssl/boringssl.c # the BoringSSL backend, which builds on AWS-LC (OPENSSL_IS_AWSLC)
c/crypto/includes/ngtcp2/      # ngtcp2_crypto.h and ngtcp2_crypto_boringssl.h
c/**/sx_ngtcp2_anchor.h        # sx-added: empty, adds its directory to the include path
c/sx/sx_h3.c                   # sx-added: the QUIC and HTTP/3 endpoint of std/http/h3.sx
```

## The unit (ngtcp2.sx)

`quic` compiles the library, the BoringSSL crypto backend and `c/sx/sx_h3.c`
with `-std=gnu11`. It takes the headers of the vendored AWS-LC
(`vendors/awslc`) and nghttp3 (`vendors/nghttp3`), and imports both modules,
so that their units link. The defines replace the `config.h` of the upstream
build: `HAVE_ARPA_INET_H`, `HAVE_NETINET_IN_H` and `HAVE_UNISTD_H`. Without
`HAVE_DECL_BE64TOH` the library swaps 64-bit values with its own macro.

## Source changes

None. The tree holds the files of the tarball that the unit compiles.

## Updating

1. Unpack the release tarball.
2. Copy `lib/*.c`, `lib/*.h`, `lib/includes/ngtcp2/{ngtcp2.h,version.h}`,
   `crypto/{shared.c,shared.h}`, `crypto/boringssl/boringssl.c` and
   `crypto/includes/ngtcp2/{ngtcp2_crypto.h,ngtcp2_crypto_boringssl.h}`.
3. List the `lib/*.c` files in `ngtcp2.sx`.
4. Run `sx test library/modules/std/http/h3.test.sx`.
