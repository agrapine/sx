# vendors/awslc — vendored AWS-LC

- **Upstream:** https://github.com/aws/aws-lc
- **Tag:** `v5.15.0`
- **License:** Apache-2.0 and ISC (see `LICENSE` and `NOTICE`, copied verbatim from upstream).

## Layout

```
awslc.sx                       # the @import c units and the sx bindings
c/include/openssl/*.h          # public headers
c/crypto/, c/ssl/              # libcrypto (C) and libssl (C++) sources and internal headers
c/third_party/                 # fiat, jitterentropy and s2n-bignum sources that libcrypto uses
c/generated-src/<platform>/    # perlasm output of linux-x86_64, linux-aarch64, mac-x86_64, ios-aarch64
c/generated-src/err_data.c
c/sx_asm/<arch>/*.S            # sx-added: each includes one assembly source under an arch guard
c/**/sx_awslc_anchor.h         # sx-added: empty, adds its directory to the include path
c/sx/sx_awslc_ssl.c            # sx-added: the context setup and session steps of std/http/tls/awslc.sx
c/sx/sx_awslc_ktls.c           # sx-added: Linux kernel TLS after a TLS 1.3 handshake, with KeyUpdate
```

The tree holds only the files that the compiled sources include, for the four
targets above.

## The units (awslc.sx)

- `crypto`: the C sources of libcrypto, with the assembly of x86-64 and
  aarch64. Each generated assembly file has a guard for its architecture
  and object format, so the units list the sources of every platform. The
  s2n-bignum, ML-KEM, ML-DSA and HRSS assembly has no guard of its own, so
  each such file is listed through its wrapper in `c/sx_asm/<arch>/`.
  `-Wa,--noexecstack` marks the stack of each object not executable, as
  some s2n-bignum files have no `.note.GNU-stack` section.
- `jitterentropy`: compiled at `-O0`, as upstream requires.
- `ssl`: the C++ sources of libssl, with `-fno-exceptions -fno-rtti` and
  `_GLIBCXX_NO_ASSERTIONS` (libstdc++ 15 asserts in an unoptimized build,
  through a function of its runtime library). It uses no C++ runtime
  library. A build that takes its libc headers from the bundled zig (a
  `--self-contained` or a cross build) gives it the libc++ headers of that
  zig, and any other build gives it the C++ headers of the host.

The defines are those of the upstream CMake build for a Release build, with
two left out: `_XOPEN_SOURCE=700` (needed by upstream only under a strict
`-std=c11`; the units compile with `-std=gnu11`) and `HAVE_LINUX_RANDOM_H`
(it gives no feature that the units use).

## Source changes (`sx:` in the upstream sources)

- `c/ssl/tls13_server.cc`: with `SSL_OP_CIPHER_SERVER_PREFERENCE`, the order
  of the server's TLS 1.3 suite list picks the suite, among those that the
  client offers. Upstream takes the client's order in TLS 1.3.
- `c/third_party/jitterentropy/jitterentropy-library/jitterentropy-base-user.h`:
  no `#include <CoreServices/CoreServices.h>` on darwin. The file uses none
  of it, and a macOS build with no SDK (`--self-contained`) does not have it.

## Updating

1. Configure upstream with CMake for linux-x86_64 and linux-aarch64, with
   `-DCMAKE_EXPORT_COMPILE_COMMANDS=ON -DBUILD_TESTING=OFF -DBUILD_TOOL=OFF
   -DDISABLE_GO=ON -DDISABLE_PERL=ON`.
2. Take the source list of `compile_commands.json` of each configuration.
   A source in both lists is common. An assembly source in one list only is
   of that architecture. Map a generated assembly path of the build
   directory to `generated-src/<platform>/` and add the file of the Apple
   platform of the same architecture.
3. Copy the sources, then keep only the files that `clang -MM` lists for
   each source on the four targets.
4. Write the wrappers and refresh the `@source` lists of awslc.sx.
5. Apply the source changes above again.
