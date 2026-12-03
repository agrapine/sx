# Compression, PNG, and ZIP

SX ships dependency-free implementations of raw DEFLATE, zlib, gzip, Brotli,
PNG encoding, and ZIP32/ZIP64 archives. Import `modules/std.sx` and use the
separate `deflate`, `zlib`, `gzip`, `brotli`, `png`, and `zip` scopes.
`compress` is only their shared contract layer; it is not another codec.

```sx
@import "modules/std.sx";

packed := try gzip.encode("hello");
defer context.allocator.deallocBytes(packed.ptr);

plain := try gzip.decode(packed, 1024);
defer context.allocator.deallocBytes(plain.ptr);
```

The implementation does not import a C codec or use a system compression
library. The one-shot calls and the `Compressor` and `Decompressor` of
DEFLATE, zlib, and gzip run on one whole-buffer engine. The streaming
`Encoder` and `Decoder` of these formats, ZIP, and `encode` with a strategy
other than `.default` run on a bounded-window engine.

## Shared contracts

DEFLATE, zlib, gzip, Brotli, and ZIP reuse `compress.Error` directly:

- `InvalidArgument` and `InvalidOptions` reject caller mistakes (a negative
  limit or size, a null sink function, an out-of-range or contradictory
  option) before any work happens;
- `InvalidData`, `UnexpectedEnd`, and `ChecksumMismatch` describe malformed
  ENCODED input — they are never raised for argument or option errors;
- `Unsupported` describes a format feature the codec can inspect but cannot
  process;
- `OutputLimit` and `TooLarge` enforce caller-selected and format limits;
- `NotFound`, `Finished`, and `Io` describe archive/lifecycle/I/O failures;
- `AllocationFailed` reports allocator failure.

`compress.Progress` reports how much of the caller's input and output windows
was consumed or initialized, followed by `needInput`, `needOutput`, or
`done`. `compress.StreamingEncoder` and `compress.StreamingDecoder` provide
the common bounded streaming behavior implemented by each concrete codec
state.

## Ownership and limits

`deflate`, `zlib`, `gzip`, and `brotli` take no allocator parameter: every
operation and state allocates from `context.allocator`, and a state keeps the allocator of its
`init`. Select another allocator with `push .{ allocator = a } { ... }`.
Allocating codec operations return storage owned by `context.allocator`.
Release `result.ptr` through that same allocator. An allocating operation
never uses a null string as its public failure result; allocation failure
uses the error channel.

Functions whose names end in `Into` initialize a prefix of caller-owned
storage and return a borrowed slice into that storage. Do not deallocate
that slice.

Decoding and extraction operations default to a 1 GiB output limit. Pass a
smaller application-specific limit for untrusted input. ZIP source/file opens
also take a metadata limit, which defaults to 64 MiB and bounds retained
central-directory, name, extra, and comment data. Streaming codec state owns
bounded working memory and must be released with `deinit`; repeated `deinit`
is safe. Initialized encoder, decoder, reader, writer, and entry-reader values
own or borrow state and must not be copied; pass pointers when sharing them.

## DEFLATE, zlib, and gzip

Each format exposes `Encoder`, `Decoder`, `encode`, `encodeInto`, `decode`,
`decodeInto`, and `bound`. Raw DEFLATE and zlib additionally expose prefix
decoding. Their ordinary `decode` and `decodeInto` operations reject trailing
bytes; the corresponding `decodePrefix` and `decodeIntoPrefix` operations
return both the decoded bytes and the compressed byte count when a stream is
embedded in a larger input.

`deflate.Options` selects a compression `level` from 0 through 10 and a
`deflate.Strategy`. `zlib.Options` and `gzip.Options` are the same type. The
default is level 6 with the default strategy. Invalid levels raise
`compress.Error.InvalidOptions`; there is no C-style `-1` default or numeric
flag word.

`zlib.checksum` is Adler-32 and `gzip.checksum` is CRC-32; both take and
return `u32` and accept an optional prior checksum for incremental updates.
`gzip.Header` describes gzip-only metadata such as filename, comment, extra
bytes, timestamp, operating-system identifier, text flag, and the optional
FHCRC header checksum (`headerChecksum`). Its
string fields are borrowed for an `encode` call; `Encoder.init` and `reset`
copy them into encoder-owned state before returning.

A streaming state operates only on the windows supplied to each call:

```sx
encoder := try deflate.Encoder.init(.{ level = 6 });
defer encoder.deinit();

inputAt := 0;
outputAt := 0;
while true {
    input := "";
    if inputAt < source.len { input = source[inputAt..]; }
    output := destination[outputAt..];
    progress := try encoder.flush(input, output, .finish);
    inputAt += progress.consumed;
    outputAt += progress.produced;
    if progress.status == .done { break; }
    if progress.status == .needOutput and outputAt == destination.len {
        raise .OutputLimit;
    }
}
compressed := destination[..outputAt];
```

Use `.none` while more independent input windows are expected. Raw DEFLATE
and zlib also accept `.sync` and `.full`; `.finish` ends the stream. A state
that has reached `done` is terminal until `reset`.

## Reusable contexts

`deflate`, `zlib`, `gzip`, and `brotli` each expose a `Compressor` and a
`Decompressor` for a hot path that encodes or decodes whole buffers, such as
an HTTP response. Each holds one state from `context.allocator`. The tables
of a `Compressor` grow to the largest input it took, so a warm
`compressInto` or `decompressInto` call allocates nothing and clears no
table: a hash table entry from an earlier call reads as empty.

```sx
compressor := try gzip.Compressor.init(.{ level = 6 });
defer compressor.deinit();
decompressor := try gzip.Decompressor.init(1 << 20);
defer decompressor.deinit();

packed := try compressor.compressInto(body, wbuf);
plain := try decompressor.decompressInto(packed, rbuf);
```

`compressInto` raises `OutputLimit` when `dst` is too small; `bound` gives a
size that is always large enough. `decompressInto` raises `OutputLimit` past
`dst` or the `maxOutput` of `init`, and `InvalidData` for bytes after the
stream. The gzip `Decompressor` decodes a stream of one member or of several
in a row. `reset` changes the level or the limit and keeps the tables.

## Brotli

`brotli` is RFC 7932. `brotli.Options` takes a `quality` from 0 through 11
(default 4) and a window `lgwin` from 10 through 24 (default 22). It has
the same `encode`, `encodeInto`, `decode`, `decodeInto`, `bound`,
`Compressor`, `Decompressor`, `Encoder`, and `Decoder` as the DEFLATE
formats. The decoder supports the
static dictionary and its transforms. The encoder uses the last-distance
ring of the format, and from quality 5 it models literals by the class of
the previous byte. A Brotli `Compressor` searches the part of its hash table
that the input of the call fills, so a small input after a large one keeps
a table that fits the cache. A warm `compressInto` or `decompressInto` call
allocates nothing.

The Brotli `Encoder` writes a meta-block for each 64 KiB of input (at most
the window), whose matches reach back into the 64 KiB before it, and ends
the stream in `finish`. Its memory is fixed by `init`. The `Decoder` decodes
its input as it comes, in steps as small as one literal, and gives out the
bytes of a meta-block before the meta-block ends. It stages at most 64 KiB
of input, and keeps the window that the stream declares and the bytes of
one meta-block; it does not keep the stream. It raises `OutputLimit` past its
`maxOutput`, `InvalidData` for bytes after the stream, and `UnexpectedEnd`
in `finish` for a stream cut short. `reset` on either starts a new stream
and keeps the buffers.

## PNG

`png.encode` writes 8-bit grayscale, grayscale-alpha, RGB, or RGBA PNG data.
The input pixels are borrowed for the call and the returned PNG is owned by
the chosen allocator.

```sx
image : png.Image = .{
    pixels = rgba,
    width = 64,
    height = 64,
    format = .rgba,
};
bytes := try png.encode(image, .{ level = 6 });
defer context.allocator.deallocBytes(bytes.ptr);
```

A zero stride means tightly packed rows. Positive strides describe top-down
storage and negative strides describe bottom-up storage. Dimensions, stride,
pixel coverage, and format limits are validated before encoding. PNG-specific
validation uses `png.Error` so callers can distinguish image-layout errors
from compression failure.

## ZIP ownership and I/O

`zip.open` and `zip.openEmbedded` borrow their input archive bytes. Those
bytes must outlive the `zip.Reader`. Entries and their name/comment/extra
views borrow the reader. `extract` and `extractCompressed` return owned
storage; `Into` variants return borrowed caller-buffer prefixes.

For bounded random-access input, implement `zip.contracts.Source`:

```sx
ArchiveSource :: struct { bytes: string; }

impl zip.contracts.Source for ArchiveSource {
    size :: (self: *ArchiveSource) -> i64 { self.bytes.len }

    readAt :: (self: *ArchiveSource, offset: i64, output: string) ->
        (string, !compress.Error) {
        if offset < 0 or offset > self.bytes.len { raise .InvalidData; }
        take := self.bytes.len - offset;
        if take > output.len { take = output.len; }
        i := 0;
        while i < take { output[i] = self.bytes[offset + i]; i += 1; }
        output[..take]
    }
}
```

`size` is authoritative. `readAt` must return an initialized prefix of the
supplied output window, may return a partial prefix, and returns an empty
prefix at end of input. The returned slice must point at that window rather
than unrelated storage. The source object must outlive a reader opened with
`zip.openSource`.

`zip.contracts.Sink.write` either accepts the supplied bytes or raises an
error. A sink writer is poisoned after an error because already-emitted archive
bytes cannot be rolled back.

`Reader.stream`, `streamName`, and `streamCompressed` return a bounded,
seekable `zip.EntryReader`. It borrows the archive reader. `read` returns an
initialized borrowed prefix; read again after the last non-empty chunk to get
the empty end marker and complete checksum validation, or call the explicit
`finish()` — it validates stream completion plus the entry checksum, raising
when the stream was abandoned early or corrupt, and is idempotent after the
terminal read. Seeking backwards replays decompression without materializing
the whole entry.

```sx
archive := try zip.openSource(xx source, .{ maxMetadata = 8 * 1024 * 1024 });
defer archive.deinit();

entry := try archive.streamName("assets/data.bin", 16 * 1024 * 1024);
defer entry.deinit();

buffer : [16384]u8 = ---;
while true {
    part := try entry.read(buffer[..]);
    if part.len == 0 { break; }
    try consume(part);
}
```

`zip.Writer.init` accumulates an owned memory archive; after `finish`, `take`
transfers that ownership to the caller. `initSink` emits incrementally,
`initFile` writes a path, `fromReader` preserves existing local records
without recompression, and `appendFile` updates an existing archive. Every
factory takes a typed options struct from `zip.contracts` (`WriterOptions`,
`FileWriterOptions`, `FromReaderOptions`, `AppendOptions`; readers take
`OpenOptions` / `OpenFileOptions`, whose null `size` means "to the end of the
file") — no positional booleans or zero sentinels. `close()` is the fallible
finalization: it flushes and closes the underlying file or target and raises
`Io` when that fails; memory writers `take()` first. `deinit` stays the
infallible cleanup and is a no-op after `close`.

Entry options select store or DEFLATE, level, deterministic metadata,
separate local/central extras, data descriptors, UTF-8 naming, attributes,
and timestamps without exposing miniz flag words. Archive-wide entry alignment
is configured separately with `Writer.setAlignment`. ZIP64 may be forced and
is selected automatically when ZIP32 limits are exceeded. Raw compressed entry
streaming and `Writer.addFrom` support lossless archive transfer.

ZIP can inspect encrypted entries, unknown methods, and unsafe paths, but it
does not decrypt archives. Multi-disk archives, encryption, and writing or
decoding methods other than store and DEFLATE are unsupported. `safePath` is
inspection metadata only; applications must still choose and enforce their
own extraction root.

## Representation boundary

Construct codec state only through the documented `init`, `open`, and writer
factory operations. Public wrapper `state` fields are implementation details
and are not part of the supported stdlib contract.
