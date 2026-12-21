# vendors/opus — libopus for sx programs

- Version: **1.5.2** (`package_version` in the release tarball)
- Source: <https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz>
- Tarball sha256: `65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1`
- License: BSD-3-Clause (`LICENSE`, upstream's `COPYING`)
- Files kept: the sources upstream's `celt_sources.mk`, `silk_sources.mk`
  and `opus_sources.mk` list for a floating-point build (`CELT_SOURCES`,
  `SILK_SOURCES`, `SILK_SOURCES_FLOAT`, `OPUS_SOURCES`,
  `OPUS_SOURCES_FLOAT`), with the headers of `include/`, `celt/`, `silk/`,
  `silk/float/` and `src/`. Not vendored: `dnn/` (deep PLC, DRED, OSCE),
  the fixed-point SILK sources, the x86/ARM/MIPS intrinsics, the tests and
  the demo programs.

`@import "vendors/opus/opus.sx"` gives any sx program libopus through the
`opus` scope, with no system libopus. The bindings declare the library as
a named `@import c` unit with the build's defines (`OPUS_BUILD`,
`VAR_ARRAYS`, `HAVE_LRINT`, `HAVE_LRINTF`, `-O2`); sx compiles it through
its content-addressed object cache, so it builds once per machine.
On Linux, the module adds `-lm` to the link.
Without upstream's `config.h`, `opus_get_version_string()` answers
`libopus unknown`; this file pins the version.

The four `sx_opus_anchor.h` files are sx's own and empty: an `@include`
of each puts its directory (`c/include`, `c/celt`, `c/silk`,
`c/silk/float`) on the compile's `-I` path, where the sources look for
each other's headers.

## Bound surface

The decoder: `opus_decoder_*` and `opus_multistream_decoder_*`
(`get_size` and `init` over caller storage, or `create` and `destroy`,
`decode_float`, and `ctl`, which is variadic), `opus_decode`,
`opus_packet_get_nb_samples` and `opus_strerror`. The single-stream
encoder: `opus_encoder_create`, `encode_float`, `ctl` and `destroy`. The
multistream encoder, repacketizer and projection API are compiled, as
upstream links them, but not bound.

`modules/std/audio.sx` decodes Ogg Opus files with the multistream decoder
of this binding (`audio.opus.decode`), after `modules/std/audio/ogg.sx`
reads their pages and headers. `modules/std/audio.test.sx` pins a decode in
the stdlib tests. `modules/std/audio/opus.test.sx` checks the pure-sx
decoder of `modules/std/audio/opus.sx` against this binding, and
`modules/std/audio/opus_encoder.test.sx` its encoder.

To upgrade: replace the files under `c/` from a newer release tarball
(the same source lists), update this file and the `@source` lines in
`opus.sx`, and rebuild; the object cache keys on the source bytes.
