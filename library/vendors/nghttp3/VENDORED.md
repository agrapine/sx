# vendors/nghttp3 — vendored nghttp3

- **Upstream:** https://github.com/ngtcp2/nghttp3
- **Tag:** `v1.19.0` (release tarball `nghttp3-1.19.0.tar.xz`)
- **License:** MIT (see `LICENSE`, copied verbatim from upstream `COPYING`).
  The sfparse of its tree is MIT too (`c/lib/sfparse/COPYING`).

## Layout

```
nghttp3.sx                     # the @import c unit
c/lib/*.c, c/lib/*.h           # the HTTP/3 and QPACK library
c/lib/includes/nghttp3/*.h     # its public headers (version.h as the tarball generates it)
c/lib/sfparse/                 # the structured field parser that the library includes
c/**/sx_nghttp3_anchor.h       # sx-added: empty, adds its directory to the include path
```

## The unit (nghttp3.sx)

`h3` compiles the library and sfparse with `-std=gnu11`. The defines replace
the `config.h` of the upstream build: `HAVE_ARPA_INET_H`,
`HAVE_NETINET_IN_H` and `HAVE_UNISTD_H`. `vendors/ngtcp2/ngtcp2.sx` imports
this module: the QUIC endpoint of std/http/h3.sx calls the library.

## Source changes

None. The tree holds the files of the tarball that the unit compiles.

## Updating

1. Unpack the release tarball.
2. Copy `lib/*.c`, `lib/*.h`, `lib/includes/nghttp3/{nghttp3.h,version.h}`
   and `lib/sfparse/{sfparse.c,sfparse.h,COPYING}`.
3. List the `.c` files in `nghttp3.sx`.
4. Run `sx test library/modules/std/http/h3.test.sx`.
