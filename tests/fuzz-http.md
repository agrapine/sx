# Fuzzing std.http

The HTTP/1.1 request parser (`Server.tryServeOne` in
`library/modules/std/http/server.sx` and `decodeChunked` in
`library/modules/std/http/wire.sx`) must NEVER crash, panic, abort, hang,
double-free, or leak on hostile input. It may only ever respond (400/413/431/501/504/…) or
cleanly close the connection.

## In-suite smoke (runs on every `sx test library/modules/std`)

`fuzzSmoke` in `library/modules/std/http/wire.test.sx` is a **bounded,
deterministic, in-process** fuzz smoke. A seeded xorshift PRNG mutates a set of
valid + known-nasty request templates and feeds each (in random-sized split
sends) to one live server driven single-thread via `Server.tick`. It asserts,
per iteration:

- **no crash / panic / hang** — a hang is caught by a bounded wall-clock
  tick budget per request,
- **plausible-response-or-clean-close** — any reply must start
  `HTTP/1.1 ` + a 3-digit status; otherwise the connection must close,
- **liveness** — a clean GET is interleaved through the noise and must
  still round-trip `200 OK`,
- **net-zero leak** — the test runner enforces net-zero allocations; one server
  is reused across all iterations, so a per-request leak accumulates and fails
  the test.

It is **deterministic** (fixed `SEED`, no time/`Math.random`) and **bounded**
(`ITERATIONS = 400`).

Run it directly:

```sh
./zig-out/bin/sx test --filter "fuzzSmoke::" library/modules/std/http/wire.test.sx
```

## Longer fuzz, outside the suite

Raise `ITERATIONS` in `fuzzSmoke` (`library/modules/std/http/wire.test.sx`)
and/or run it repeatedly with different `SEED` values. Each `SEED` is a fresh
deterministic stream; a crash is reproducible by pinning the failing `SEED` +
iteration index.

**If any fuzz run finds a crash / hang / leak, that is a REAL parser
bug.** The failing `SEED` + iteration + the exact triggering bytes are
the repro. Fix the parser — never weaken the assertions.
