# `std/http` — running an HTTP server in production

`std/http` is a low-level HTTP/1.1 server: an event-loop core that multiplexes
the listener and every connection on one thread, with an optional handler thread
pool. It aims to survive malformed clients, slow clients, overload, and restarts
without each application rediscovering the same failure modes. It is **not** a
web framework. See [SECURITY.md](../SECURITY.md) for the security posture.

```sx
@import "modules/std.sx";
@import "modules/std/http.sx";

handler :: (req: *http.Request, resp: *http.Response, ctx: usize) {
    if req.path == "/healthz" { resp.body = "ok"; return; }
    resp.status = 404; resp.body = "not found";
}

main :: () -> i32 {
    s, e := http.Server.init(http.Config{ port = 8080 }, handler, 0);
    if e { return 1; }
    s.run();          // serve until s.stop()
    s.close();
    return 0;
}
```

`Server.run()` loops until `Server.stop()` is requested, then drains and returns;
`Server.close()` frees everything. `Server.tick(maxWaitMs)` runs one bounded
loop iteration — useful for driving the server and its clients in one thread
(see `library/modules/std/http/server.test.sx`).

---

## Concurrency model

This is the contract you are programming against. Get it wrong and you get data
races or use-after-free; get it right and the server is simple to reason about.

### One loop thread

The event loop — accept, read, request parsing, response writing, timeout
eviction, the `Stats` counters, and the `onEvent` hook — all run on a **single
thread**. Nothing in that path needs locking because nothing else touches it.

### Handler execution: inline, pool, or fibers

Three dispatch models, chosen by `Config`:

- **Inline** (default): handlers run on the loop thread, run-to-completion.
- **Pool** (`threadPoolCount > 0`): handlers run on worker threads; slow
  handlers stop stalling the loop; hard `handlerTimeoutMs` enforcement.
- **Fibers** (`Config.fibers`): handlers run as tasks of `context.io` ON
  the loop thread. A fiber handler may block-style `req.readBody` — the fiber
  suspends and the loop wakes it when body bytes arrive — so
  `streamRequestBody` works WITHOUT a pool, while everything stays
  single-threaded (no locks in handler code, no thread-safe-allocator
  requirement). COOPERATIVE: a compute-bound handler stalls the whole
  server exactly like inline mode (no preemption; `handlerTimeoutMs`
  stays advisory). Setup:

  ```sx
  ev : io.Evented = .{ threadLimit = 0 };
  ev.setup() catch { … };
  push .{ io = *ev } {
      cfg : http.Config = .{ …, streamRequestBody = true, fibers = true };
      srv, e := http.Server.init(cfg, handler, ctx);
      … srv.run(); srv.close();
  }
  ev.deinit();
  ```

  Each handler runs as a task of `context.io`, which runs `async` tasks on
  the thread that starts them (`io.Evented` in `.pinned`, its default). The
  loop of the server parks on its own descriptor while it waits, so the
  handler tasks run. `run` and `close` run under the same `context.io`.
  Fibers and a pool together are rejected (`HttpErr.Config`). A wait of a
  handler through `context.io` (`context.io.waitFd`, `io.sleep`, a client
  call) parks its task. `run` cancels the handler tasks that remain and
  returns once each returned. `resp.stream` producers follow
  the INLINE lifetime contract (the fiber's stack is gone when the producer is
  pulled — `ctx` must be caller-owned). Fiber handlers run on a **128 KB
  guard-paged stack** — keep large buffers on the heap or the per-request
  arena, not in locals (an overflow faults loudly, it never corrupts).
  There is no 503 shed in fiber mode: concurrency is bounded by
  `maxConn` (one fiber per occupied slot).

### Handler execution details: inline vs pool

- **Inline** (`threadPoolCount == 0`, the default): the handler runs **on the
  loop thread**, synchronously, during request dispatch. Fastest for quick
  handlers (no hand-off), but a slow handler stalls every other connection, and
  a hung handler hangs the whole server. There is **no hard handler timeout** in
  inline mode — the loop can't preempt itself. Use inline only for handlers you
  trust to return quickly.
- **Pool** (`threadPoolCount = N > 0`): each parsed request is dispatched to a
  worker thread. The loop keeps serving other connections while a handler runs;
  a per-request `handlerTimeoutMs` is enforced (a worker that overruns loses
  its connection — 504 to the client — while the server stays responsive). A
  full backlog sheds with **503** (backpressure) rather than growing unbounded.
  **Use pool mode for any handler that can be slow or is untrusted.**

A worker is a C-ABI thread entry that fabricates its own `Context` with its own
`GPA` (malloc-backed). So a handler in pool mode allocates through a per-worker
allocator and **never shares allocator state across threads**.

### Per-request lifetime — what is valid, what you may keep

- The `Request` views (`method`, `path`, headers, `body`) point **into the
  connection's read buffer** and are valid **only during the handler call**.
  Copy anything you need to retain beyond the handler return.
- The `Response` body and headers you set are serialized when the handler
  returns (or streamed — see below). After that the per-request scratch is
  reclaimed. Don't hand the framework a pointer into memory that dies before the
  response is sent.
- In inline mode the handler runs under a **per-request arena**: everything it
  allocates through the implicit context dies with the request. Response bytes
  survive because serialization copies them into the server's allocator.

### Allocator and thread-safety rules

- **The Server's constructing allocator must be thread-safe in pool mode**
  (`GPA`/malloc — never an `Arena`). The pool worker hand-off and the
  completion path touch it from multiple threads.
- **`GPA` is thread-safe** (malloc/free). **`Arena`
  allocates from any thread** when its parent is thread-safe. Its `reset` and
  `deinit` are not thread-safe. **Every other context-flowing allocator is not
  thread-safe** — never share one across threads.
- Connection read buffers live across ticks and are **reused** connection-to-
  connection (a buffer pool); they're freed at `Server.close()`.
- Streamed-response scratch is a single bounded buffer reused per chunk and
  freed at stream end (or on abort).
- A content-encoded stream retains one 16 KiB source window plus the selected
  gzip/zlib codec state. Its memory does not grow with the representation.

### Scaling across cores: the SO_REUSEPORT multi-loop pattern

One event loop is one core. To use more, do NOT try to share a `Server`
across threads — run **one complete `Server` per thread**, all bound to the
same port with `Config.reusePort = true`:

```sx
// per worker thread:
cfg : http.Config = .{ port = 8080, reusePort = true };
srv, err := http.Server.init(cfg, handler, ctx);
if err { /* a refused SO_REUSEPORT or bind is a hard Bind fault */ return; }
srv.run();   // each instance owns its loop, slots, buffers, stats
```

- The **kernel** distributes incoming connections across the listeners —
  no shared accept lock, no cross-thread hand-off. On **linux** the
  4-tuple is hashed across listeners (even spread under load); **darwin**
  makes no distribution promise for TCP (it tends to favor recently-bound
  sockets) — fine for development, measure before relying on it in
  production there.
- Each instance is fully independent: its own event loop, connection
  slots, read/write buffers, Date cache, and `Stats`. Aggregate stats by
  summing `stats()` across instances; `stop()`/`close()` each instance
  from its own controller.
- Sharing is **opt-in and all-or-nothing**: every listener on the port
  must set `reusePort`; a plain bind against a shared port still fails
  with `Bind` (no accidental sharing), and a refused `SO_REUSEPORT`
  setsockopt is a hard `Bind` fault, never a silent solo bind.
- Handlers follow the same rules as always, per instance. If handlers
  share app state ACROSS instances, that state needs its own
  synchronization — the server gives you none across loops.

### Misuse cases to avoid

- Returning a pointer into the `Request`/read-buffer from a handler and using it
  later — the buffer is reused by the next request.
- Sharing an `Arena` (or any non-GPA allocator) across pool workers.
- Running a slow/untrusted handler inline — use pool mode.
- Assuming a hung pooled handler is reclaimed — it 504s the client but
  permanently consumes its one worker (no thread cancellation). Size the pool
  for your worst-case handler latency.

---

## Streaming

- **Response streaming** (`resp.stream(producer, ctx)`): emit a large body via
  `Transfer-Encoding: chunked` without buffering it whole. The producer is a
  resumable pull `(ctx, offset, dst, dstCap) -> count` (0 = end); the server
  pulls one bounded piece at a time, backpressure-aware. See
  `library/modules/std/http/server_streaming.test.sx`.
  - **Pool mode**: the producer is pumped **by the worker that ran the
    handler**, inside the request's scope — `ctx` may reference `req.*` views
    and per-request-arena allocations (they outlive every pull), and a slow
    producer never stalls the loop. The worker is **pinned for the stream's
    lifetime**, and that lifetime is controlled by the **client's read
    pace**: a client that keeps draining slowly keeps refreshing the
    stall-based delivery deadline and holds the worker for as long as it
    reads (a client that stops reading entirely is evicted at the fixed
    deadline). Size `threadPoolCount` for the number of concurrent
    streamed responses you are willing to serve; N slow readers pin N
    workers. A total-stream-duration bound is a possible future knob.
  - **Inline mode**: the producer runs on the loop thread after the handler
    returned — `ctx` must be caller-owned memory that outlives the response
    (never `req.*` views or arena allocations), and a slow producer stalls
    the loop (the inline contract).
- **Request bodies (accumulated, the default)**: a `Content-Length` or
  `Transfer-Encoding: chunked` body is decoded into `Request.body`, bounded by
  `Config.maxBody` with early **413** rejection. See
  `library/modules/std/http/wire.test.sx`.
- **Request-body streaming** (`Config.streamRequestBody`, **pool mode
  only**): every body-carrying request is dispatched at HEADERS-COMPLETE with
  `Request.body == ""`; the handler pulls the decoded body incrementally —

  ```sx
  n := req.readBody(@scratch[0], scratchCap);   // > 0 bytes; 0 end; -1 fault
  ```

  `readBody` BLOCKS the pool worker until the loop thread feeds more bytes
  through a bounded per-request channel (64 KB), so a body of any size streams
  through bounded memory. It also works on accumulated requests (serves
  `Request.body` through a cursor), so handler code can be mode-agnostic.
  Semantics to know:
  - **`maxBody` does not apply** to streamed requests — the reading handler
    is the bound. Refuse an oversized upload by responding (e.g. 413) without
    draining; the server then closes the connection after the response.
  - An **early response** (before `readBody` returned 0) always closes the
    connection — the unfinished inbound stream can never pipeline — and the
    response carries `Connection: close`.
  - `readBody` returning **-1** means the connection died (peer reset, bad
    chunk framing, eviction): respond-and-return; the response is discarded
    if the socket is already gone.
  - The delivery deadline (`timeoutRequestMs`) becomes a **stall** bound,
    refreshed on every piece of body progress; `handlerTimeoutMs` starts
    once the body completes.
  - Inline mode (`threadPoolCount == 0`) cannot stream (the reader would
    block the loop thread that feeds it) — `Server.init` raises
    `HttpErr.Config`.

  See `library/modules/std/http/server_streaming.test.sx`.

---

## WebSocket

`std/http/websocket.sx` (scope `websocket`, imported explicitly) speaks RFC
6455 text messages on both sides — no extensions, no binary frames.

A route handler makes its own checks and then calls `websocket.accept`. A
valid upgrade answers 101 with `Sec-WebSocket-Accept`; an invalid one answers
400, or 426 for a version other than 13; a handler that refuses answers an
ordinary response.

```sx
hWs :: (rc: *http.RouteCtx) {
    if http.findHeader(rc.req, "authorization") != "Bearer t" { rc.resp.status = 401; return; }
    websocket.accept(rc, .{ onOpen = onOpen, onText = onText, onClose = onClose, ctx = *state });
}
```

- Once the 101 is written the connection leaves the server and runs on a
  thread of its own: it holds no pool worker, and no handler, request or
  keep-alive deadline applies to it. `Server.stop` and `close` leave it
  alone, and a wss connection's TLS session keeps borrowing `Config.tls`:
  the acceptor outlives every upgraded connection until its `onClose`
  returns. The mechanism is `Response.upgrade`, open to any protocol switch:
  the server calls `Upgrade.take` with the socket, its TLS session and the
  bytes read past the request, or `Upgrade.drop` for a switch it lets go of
  before then — exactly one of the two.
- The callbacks run on that thread, one at a time, each receiving `ctx` as
  `*void`. `onText` gets whole messages — fragments reassembled, a message
  past `maxMessage` failing the connection with 1009. `onClose` gets the
  peer's close code, the code a protocol fault failed the connection with,
  or 1006 when it ended without a close frame.
- Every `accept` that answers 101 ends in exactly one `onClose`. A
  connection that never opens — the client left before the 101 drained, or
  its thread could not start — gets `onClose` with 1006 and no `onOpen`, on
  the server's thread that gave it up; that Conn's `sendText` and `close`
  return `Closed`.
- A `*websocket.Conn` is valid from `onOpen` until `onClose` returns.
  `sendText` and `close` are safe from any thread in that span and return
  `Closed` once the peer is gone — never SIGPIPE. Share a Conn across
  threads under a lock that `onClose` takes to drop it.
- Every `pingIntervalMs` the server pings; a ping still unanswered at the
  next interval ends the connection as 1006, through `onClose`.
- The Conn and its buffers come from the Server's allocator, which must be
  thread-safe and outlives every upgraded connection: they return to it on
  the connection's thread after `onClose` returns, which nothing reports, so
  once a connection has upgraded the allocator stays live for the rest of
  the process. The callbacks allocate through a GPA of their own thread.

The client is blocking and single-threaded:

```sx
ws, e := websocket.connect("wss://host/ws", "Authorization: Bearer t\r\n", opts);
ws.sendText("hi") catch {};
m, re := ws.recv(3000);        // the next text, or the peer's close
...
m.deinit();
ws.ping("p", 3000) catch {};   // awaits the pong
ws.close(1000) catch {};       // returns the client's storage
```

`opts` is an `http.ClientOpts`: `connectTimeoutMs` bounds the connect,
`ioTimeoutMs` each write and each read outside `recv` and `ping` (which take
their own timeouts), and `tls` dials wss://. `connect`'s optional fourth
argument, `maxMessage` (16 MiB by default, as on the server), bounds each
inbound message: a longer one fails the connection with 1009 and `recv` or
`ping` raises `TooLarge`. A non-101 answer is
`Error.Refused`. The client masks its frames, answers the server's pings
while it reads, and holds its storage — and each Message's — in the
`context.allocator` current at `connect`.

See `library/modules/std/http/websocket.test.sx`.

---

## Streamed responses and Server-Sent Events (client)

`http.Client.recvStreamOn(conn)` reads the head of a response and gives a
`ClientStream`. Its `next` gives the decoded body in parts as they come,
and null at the end of the body:

```sx
s := http.Client.recvStreamOn(*conn) catch |e| { … };
while true {
    part := s.next() catch |e| { … };
    bytes := part ?? break;     // a view, good until the next call
    …
}
s.deinit();
```

- A part is a view into a 16 KiB window of wire bytes, or of decoded bytes
  for a gzip or deflate body. The stream removes Content-Length, chunked
  and close-delimited framing as `recvOn` does, and raises the same
  `ClientErr`s.
- `next` reads the connection only when neither the wire window nor the
  decoder holds bytes of the body.
- The stream reads through a copy of the handles of `conn`. Once `next`
  gave null, `conn` carries the next request. A stream given up before its
  end leaves `conn` for `closeConn` only.
- `http.Client.fetchStream(method, url, extraHeaders, body, opts)` follows
  redirects as `fetch` does, and gives the final response as a
  `ClientStream` that owns its connection: `deinit` closes it.
- `recvOn` and `fetch` read through a `ClientStream`. For them,
  `ClientOpts.maxResponseBytes` bounds the head plus the decoded body. For a
  stream, it bounds the head.

## A request body in parts (client)

The body of a request is an `http.ClientBody`: `.none`, `.bytes{text}`,
which goes in one write with the head, or `.parts{*p}`. An
`http.ClientParts` is a body that the client reads from a `Reader` and
sends in parts. Each part is the bytes that one read puts in the buffer of
the reader, so the length of that buffer sets the part size:

```sx
f := try fs.openFile(path, .read);
defer f.close();
total := try f.length();
buf := mem.alloc(context.allocator, u8, 65536);
defer mem.free(context.allocator, buf);
r := f.reader(buf);
onPart := |sent: i64|_{ total } -> bool {
    print("{}%\n", sent * 100 / total);
    true                         // false stops the request
};
parts : http.ClientParts = .{ source = *r.interface, length = total, progress = *onPart };
res := try http.Client.fetch("PUT", url, "", .parts{*parts}, .{ ioTimeoutMs = 30000 });
```

- A body with a `length` goes with that Content-Length, and the client
  reads no more of the source. A body with no `length` goes in the chunked
  transfer coding, to the end of the source.
- After each part, the client calls `progress` with `sent`, the bytes of
  the body written. False stops the request: the call raises
  `ClientErr.Stopped`. A source that fails, or that ends before `length`,
  raises `ClientErr.Source`.
- `ClientOpts.ioTimeoutMs` bounds each wait for the connection to take a
  part, so a body on which no byte moves for that time fails with
  `ClientErr.Send`.
- After a raise, the connection can carry part of a request: `fetch` and
  `ClientPool` close it, and a caller of `sendOn` closes its own.
- A 307 or 308 after a body in parts comes back to the caller, because its
  source was read. `ClientPool` sends a request again on a new connection
  only when no byte of its body went out.

See `examples/http/an-http-client-sends-a-request-body-in-parts-and-reports-each-part.sx`.

`std/http/sse.sx` is a client of a `text/event-stream`, with the semantics
of the EventSource of the WHATWG HTML standard:

```sx
es := sse.open("https://host/events", "Authorization: Bearer t\r\n", opts);
while true {
    part := es.next() catch |e| { … break; };   // Refused, Url, Header, Canceled
    match part {
        case .open: { … }                       // a connection opened
        case .message: |m| { … }                // m.type, m.data, m.lastEventId
        case .lost: |e| { … }                   // null: the stream ended
    }
}
es.close();
```

- The first `next` connects. Each request sends `Accept: text/event-stream`
  and `Cache-Control: no-cache`, and `Last-Event-ID` once an event set one.
  A header line of the caller that names one of these is `Error.Header`.
- A status other than 200, or a Content-Type other than
  `text/event-stream`, closes the client and raises `Error.Refused` with the
  status. A later `next` raises `Error.Closed`.
- A connection that ends, or that cannot be made, gives `.lost`. The next
  `next` waits `retryMs` (3000 at `open`, set by a `retry` field) through
  `context.io`, then connects again. The last event ID carries over to the
  new connection. Call `close` instead to stop.
- The stream is read line by line: CR, LF and CRLF end a line, a leading
  BOM and comment lines are skipped, `data` lines are joined by LF, and an
  `id` that holds NUL is ignored. A blank line dispatches the event, unless
  it has no data. An event that the stream ends before its blank line is
  not given. Invalid UTF-8 is not replaced.
- An Event's strings are good until the next call on the client.
  `ClientOpts.maxResponseBytes` bounds the event that the client parses:
  past it, the connection is `.lost` with `ClientErr.TooLarge`.

See `library/modules/std/http/client.test.sx` and
`library/modules/std/http/sse.test.sx`.

---

## HTTP/2

With `Config.fibers` set, `http.Server` serves HTTP/2 (RFC 9113) on a
connection that agrees on `h2` through ALPN, or that opens with the cleartext
preface of HTTP/2 (prior knowledge). Every other connection is HTTP/1.x.
Over TLS, offer both protocols:

```sx
ts.setAlpn(.["h2", "http/1.1"]);
cfg : http.Config = .{ …, tls = *ts, fibers = true, streamRequestBody = true };
```

An HTTP/2 connection leaves the loop's own read and write watches. A task of
its own is the one writer of the connection: it reads and writes the socket
through `context.io`, encodes HPACK and keeps the flow control. The handler
of each stream runs as a task of its own, on the thread of the connection. A
handler that returns hands its response to the task of the connection, which
writes the responses of the handlers that returned in one batch. The frames,
HPACK and flow control are those of the client in `std/http/h2.sx`. The handler is the same
`(req, resp, ctx)` handler as for HTTP/1.x. `req.version` is `"HTTP/2"`.
`req.headers` holds the regular fields of the request with lowercase names,
and `req.headersRaw` is empty. `findHeader` and `countHeader` read either.

A handler reads the body in parts and writes the response in parts while it
runs:

```sx
handler :: (req: *http.Request, resp: *http.Response, ctx: usize) {
    buf : [8192]u8 = ---;
    while true {
        n := req.read(buf[..]) catch { return; };   // parks until bytes come
        if n == 0 { break; }
        resp.write(buf[0 .. n]) catch { return; };  // parks on a full window
    }
    resp.addTrailer("x-count", "1");
}
```

- `req.read` gives the next bytes of the body, and 0 at its end. It parks the
  fiber until bytes come, and hands the window of the stream back to the peer
  as the handler takes the bytes. With `streamRequestBody` false, the server
  reads the whole body, to `maxBody`, before the handler runs, and
  `req.body` holds it.
- `resp.write` gives the bytes to the task of the connection, which sends the
  head first, then the bytes in DATA frames that keep to the windows of the
  stream and of the connection. It parks the fiber while 256 KiB of the bytes
  of the stream wait for a window or for the socket. After the handler
  returns, the server sends `resp.body`, then the trailers of
  `resp.addTrailer`, and ends the stream.
  Over HTTP/1.x, `resp.write` adds the bytes to `resp.body`, and the server
  sends no trailers.
- Each handler's fiber starts with a cancel flag. A RST_STREAM from the peer
  sets it and wakes the fiber. The next `req.read` or `resp.write` raises
  `BodyErr.Canceled`, and so does a wait through `context.io` (a sleep, a
  socket, a client call). `BodyErr.Closed` is a connection that broke.
- `req.setDeadline(at)` bounds the later `req.read` and `resp.write` of the
  stream by the moment `at` of `time.monoNs`. A read or a write at or after
  it raises `BodyErr.Deadline`, and one that parks wakes at `at` to raise
  it. `req.setDeadline(null)` takes the bound away, so that the rest of the
  response goes out after the handler.
- `req.check()` raises what the next `req.read` raises before it takes a
  byte: `BodyErr.Canceled`, `BodyErr.Closed` or `BodyErr.Deadline`. A
  handler that keeps bytes of the body in a buffer of its own calls it
  before it uses them. Over HTTP/1.x it raises none.
- A handler runs as a `concurrent` task of the `context.io` of the server,
  so it can call another service and wait for it while the other streams
  go on. It never runs inline on the thread of its connection: a stream
  whose handler gets no task gets RST_STREAM REFUSED_STREAM. A RST_STREAM
  of the peer cancels the task of the handler of the stream.

The server announces `SETTINGS_MAX_CONCURRENT_STREAMS` from `h2MaxStreams`
(default 100). A stream past it gets RST_STREAM REFUSED_STREAM and no fiber,
so `h2MaxStreams` bounds the fibers that one peer can cause. The connection
takes the frame after a RST_STREAM once the canceled handler returned, so
that a new stream finds the place of the reset one free.

An HTTP/2 connection has its own timeouts. `timeoutKeepaliveMs` and
`requestCount` do not apply to it. A connection with no open stream ends,
with GOAWAY, after `h2IdleTimeoutMs` (default 300000; 0 keeps it). A
connection whose queued frames make no progress for `h2WriteTimeoutMs`
(default 30000) ends. `Server.stop` sends GOAWAY to each HTTP/2 connection,
which ends once its last stream ends, within `shutdownTimeoutMs`.

`tests/h2_server_interop.sh` runs the HTTP/2 client of Go's `net/http`
against the server, over cleartext and TLS: many streams on one connection,
bodies of megabytes both ways, flow control, and a reset stream. See also
`library/modules/std/http/h2_server.test.sx`.

---

## Negotiated response compression

Response compression is off by default. Enable it explicitly:

```sx
cfg : http.Config = .{
    compressResponses = true,
    compressMinSize = 1024,
    compressLevel = 6,
};
```

For complete compressible media types (`text/*`, `application/json`,
`application/javascript`, `application/xml`, and `image/svg+xml`), the server
parses every `Accept-Encoding` field and selects the highest-quality supported
representation: gzip, RFC 9110 `deflate` (zlib framing), or identity. Wildcards,
duplicate entries, qvalues, and an explicit identity refusal are handled
independently. A policy or size-floor exit may use identity only when identity
is acceptable; otherwise the response is 406. Streams are encoded
incrementally because their final size is not known when the head is sent.
Inline, pool, and fiber modes retain bounded codec state and yield between
cooperative encoder steps.

Eligible responses carry `Vary: Accept-Encoding` even when this request chose
identity. A handler-provided `Content-Encoding` stack is preserved byte for
byte and never encoded again, but receives 406 unless the request accepts every
coding in the stack. These responses are intentionally left unchanged:

- `resp.disableCompression()` was called;
- a request has `Range`, the response is 206/416, or any response field is
  `Content-Range` (transforming a selected range would invalidate offsets);
- any `Cache-Control` field includes `no-transform`;
- a strong ETag or representation/content digest describes the identity bytes;
- status 204/304, an ineligible media type, or a fixed body below the floor.

`Response.extraHeaders` must not contain `Content-Length` or
`Transfer-Encoding`; framing belongs to the server. A handler that supplies
either gets an atomic 500 response before any conflicting head is written.
For streamed bodies, producer return values are `>0` data, `0` clean EOF, and
negative source failure. A failure closes the connection without a terminating
zero chunk, and that connection is never reused.

Compression can expose secret-dependent length through BREACH-style attacks
when a response mixes secrets with attacker-controlled reflected input. Keep
the feature disabled globally unless the application has assessed that risk,
and call `resp.disableCompression()` for affected responses.

The blocking client advertises `Accept-Encoding: gzip, deflate` by default,
except when the request already contains `Accept-Encoding` or contains
`Range`. It decodes either coding while reading fixed, close-delimited, or
chunked bodies. HEAD responses and 1xx/204/304 framing are resolved before
Content-Length or Transfer-Encoding, and informational responses are consumed
until the final response. The encoded input window is 16 KiB and decoded output
is bounded by `ClientOpts.maxResponseBytes`. After transparent decoding,
`ClientResponse.decodedFrom` is the optional typed value
`http.ContentCoding.gzip` or `.deflate`; null means no transform. Stale
`Content-Encoding` plus encoded `Content-Length` fields are removed from
`headersRaw`, and `body.len` is the authoritative decoded size. Coded 206/416
or any `Content-Range` response is returned unchanged.

Set `ClientOpts.acceptCompression = false` to neither advertise nor
transparently decode. If the caller manually sends an `Accept-Encoding` in that
mode, arbitrary unknown, repeated, or stacked coding fields and the coded body
remain intact, allowing explicit codec use. With decoding enabled, exactly one
supported coding is required. Malformed framing/coding lists, unsupported
codings, truncated streams, and checksum failures return `ClientErr.Recv`;
insufficient decoded capacity returns `ClientErr.TooLarge`.

See `library/modules/std/http/encoding.test.sx` and
`examples/http/1730-http-content-encoding-internals-hidden.sx` for
fixed/streamed coding, negotiation and range policy, framing matrices, mode
parity, failure propagation, allocation unwind, and visibility checks.

---

## Protocol conformance policy (RFC 9110/9112)

Deliberate, load-bearing choices — each is locked by a regression example and
changing any of them is a behavior break:

- **Strict CRLF only — bare LF is not a line terminator.** The parser
  recognizes headers ending in `\r\n\r\n` and chunk framing delimited by
  `\r\n`; a bare `\n` never terminates a request line, header line, or chunk.
  RFC 9112 §2.2 *allows* a recipient to accept bare LF, but the two-peer
  disagreement that leniency creates is a classic request-smuggling vector
  (a lenient front sees two requests where a strict back sees one), so this
  server stays strict: a request using bare LF simply never completes and is
  evicted at the request deadline (408 once partial). This is the same
  posture as the WS-before-colon and duplicate-CL rejections.
- **Trailers are consumed and DISCARDED.** After a chunked body's zero chunk,
  trailer lines are scanned to the terminating empty line and ignored — they
  are never merged into `Request.headersRaw` (`findHeader` cannot see
  them), so a trailer can never smuggle a header past the pre-body guards
  (RFC 9112 §7.1.2 allows dropping trailers; the disallowed-field merge
  hazard is the reason).
- **Request-target forms** (RFC 9112 §3.2): origin-form routes as-is;
  absolute-form is accepted with the authority exposed on
  `Request.authority` and the embedded path routed; `OPTIONS *` is accepted;
  asterisk-form with any other method → 400; authority-form (and CONNECT in
  any form) → 501/400 — no tunneling.
- **Path canonicalization** (RFC 3986): the routable path is percent-decoded
  and dot-segment-normalized before routing (`%2e%2e` cannot smuggle a
  `..`); the query string is never decoded at this layer. Rejected with
  **400**: malformed escapes, decoded control bytes (`%00`, `%0D%0A`),
  `%2F` (a decoded `/` would change segmentation — the encoded-slash
  bypass), `%3F`, and `..` climbing above the root.
- **Host** (RFC 9112 §3.2): exactly one `Host` required on HTTP/1.1
  (missing or duplicated → 400); HTTP/1.0 exempt.
- **`Expect: 100-continue`**: a 1.1 request with a declared, not-yet-arrived
  body gets one interim `100 Continue`; up-front rejects send the final
  status directly; any other expectation → 417.
- **Automatic HEAD**: handlers run as for GET; the response keeps the GET's
  headers (including `Content-Length`) with no body bytes; the `Router`
  dispatches HEAD to GET routes when no HEAD route exists. `204`/`304`
  never carry a body (204 omits `Content-Length` entirely).
- **`Date`** on every response (cached per second); optional `Server:` via
  `Config.serverName`.
- **`Connection`** is parsed as a comma-separated token list (`close, TE`
  reads as close); if both `close` and `keep-alive` appear, close wins.

---

## Deployment

### Listener addresses (IPv6, bind address, Unix sockets)

The listener is configured entirely from `Config`:

- **`port`** — `0` binds a port the kernel chooses; `init` records the
  bound port in the server's `cfg.port`.
- **`bindAddr`** — a NUMERIC address literal; the family follows it.
  `""` (default) binds IPv4 `INADDR_ANY`; `"127.0.0.1"` restricts to v4
  loopback; `"::"` makes an IPv6 listener that ALSO serves v4 by default
  (see `ipv6Only`); `"::1"` is v6 loopback only. A value that parses as
  neither family is `HttpErr.Bind` — never a fallback bind. Hostnames are
  not resolved here (a bind address is infrastructure, not DNS); use
  `socket.resolve` yourself if you must.
- **`ipv6Only`** — every v6 listener sets `IPV6_V6ONLY` explicitly from
  this (default `false` = deterministic dual-stack, v4 connections arrive
  as mapped addresses), never the OS's sysctl-dependent default.
- **`unixPath`** — non-empty makes an AF_UNIX listener on that path
  (`port`, `bindAddr`, `reusePort` do not apply; combining with
  `bindAddr`/`reusePort` is `HttpErr.Config`). **The path belongs to the
  server, exclusively**: whatever file is there is unlinked before bind
  (a regular file included), and `close()`/`stop()` remove it — so never
  point two servers at the same path (they unlink each other's live
  socket), and never point it at a file you value. Typical use: a local
  reverse proxy (`proxy_pass http://unix:/run/app.sock:` in nginx) with
  no TCP port exposed at all.
- A v4-mapped literal (`"::ffff:127.0.0.1"`) makes an AF_INET6 listener
  that plain v4 clients reach (OS mapping semantics); with
  `ipv6Only = true` it fails loudly at bind.
- Client-side, `std/socket` grew the matching primitives: a generic
  `Addr` with `parseAddr` (numeric), `addrUnix`, and `resolve`
  (getaddrinfo — the DNS-capable one), plus `connectTo`/`bindTo`/
  `addrFamily`. End-to-end example:
  `library/modules/std/http/server.test.sx` (`bindAddrs`).

### Native TLS (HTTPS)

Serve HTTPS in-process — no reverse proxy required — by handing `Config.tls` an
mbedTLS-backed acceptor. Only a program that imports the provider compiles the
crypto; plaintext servers link none of it.

```sx
@import "modules/std/http.sx";
tls  :: @import "modules/std/http/tls_mbedtls.sx";

main :: () -> i32 {
    server : tls.TlsServer = .{};
    server.setupFiles("cert.pem", "key.pem", context.allocator) catch |err| {
        print("TLS setup failed: {}\n", err); return 1;
    };
    cfg : http.Config = .{ port = 443 };
    cfg.tls = xx @server;                       // null (the default) = plaintext
    srv, e := http.Server.init(cfg, handler, 0);
    if e { return 1; }
    srv.run();
    server.deinit();
    0
}
```

- The provider (`std/http/tls_mbedtls.sx`) implements the `TlsConn` / `TlsAcceptor`
  seam over vendored mbedTLS v3.6.6 (TLS 1.2 + 1.3). A connection is negotiated
  through a `CONN_TLS_HANDSHAKE` state before its first request; a per-session
  setup failure drops the connection — **it is never served in the clear**.
- `setupFiles(cert, key, alloc)` loads a PEM cert chain + private key from disk;
  `setup(certPem, keyPem, alloc)` takes the bytes directly. Both set the
  server up in place, since its config points into it. A bad cert/key raises
  a `TlsErr` naming the step that failed (`Read`, `Lock`, `Seed`, `Cert`,
  `Key`, `Config`) with nothing left to `deinit`, and the server accepts **no**
  TLS, never plaintext.
- The minimum version defaults to TLS 1.2 (preferring 1.3). The crypto is
  vendored + cross-compiled (no system mbedTLS); a `--self-contained` build
  links it statically into the binary — no per-target archive to ship.
- **ALPN**: `server.setAlpn(protos)` advertises protocols in preference order
  (e.g. `.["http/1.1"]`). A client whose ALPN offer has no overlap is refused
  at the handshake; a client that sends no ALPN extension still connects.
- **Several loops**: the loops of the SO_REUSEPORT pattern may share one
  `TlsServer`. mbedTLS locks an RSA key for the whole of each private-key
  operation. Thus a call of a session's `handshake` that selects an RSA
  identity gives the handshake a copy of its key that no other call holds until
  this call returns. A private-key operation of the handshake runs at the same
  time as those of other handshakes when it runs in the call that gave its
  copy, as the signature of a TLS 1.3 or ECDHE handshake does unless that call
  stops before it. In a later call, such as the decryption of a TLS 1.2 RSA key
  exchange, another call can hold the copy, and the lock of the copy then makes
  the operations of the two calls run one after the other.
- **SNI / multi-cert**: `server.addSniCertFiles(name, cert, key)` (or
  `addSniCert` for bytes) serves an extra identity when the client's SNI
  names `name` (exact, case-insensitive). No match falls back to the `setup`
  cert — unknown/IP connections get the default identity, never a refusal.
- **Client-cert auth (mTLS)**: `server.requireClientCertFiles(ca)` makes
  every handshake require a client certificate verifying against the CA chain
  (a self-signed client cert can BE the anchor). A cert-less or untrusted
  client fails the handshake and is dropped — never served.
- DATA-phase cross-direction TLS wants (a read needing writability, a write
  needing readability — renegotiation/ticket-shaped flows) are tracked on the
  connection and retried on the correct readiness; they neither stall to the
  deadline nor spin the loop.
- TLS just terminates the transport: the handler, routing, streaming, keep-alive,
  and all limits work identically over the encrypted connection. End-to-end
  tests: `library/modules/std/http/tls.test.sx` (basics, ALPN + SNI + mTLS,
  cross-direction wants at the seam).

Native TLS and a terminating reverse proxy are **both** supported — pick one.

### Reverse proxy (alternative)

Run behind nginx / Caddy / HAProxy / a cloud LB for any internet-facing service.
The proxy terminates **TLS** (or terminate it in-process — see *Native TLS*
above) and adds defense-in-depth.

nginx sketch:

```nginx
upstream sx_app { server 127.0.0.1:8080; keepalive 32; }
server {
    listen 443 ssl http2;
    serverName example.com;
    ssl_certificate     /etc/ssl/example.crt;
    ssl_certificate_key /etc/ssl/example.key;
    location / {
        proxy_pass http://sx_app;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_read_timeout 30s;
        client_max_body_size 10m;        # mirror Config.maxBody
    }
}
```

- **Client IP / scheme**: read `X-Forwarded-For` / `X-Forwarded-Proto` from the
  request headers (the proxy sets them; the server does not).
- **Size / timeouts**: set the proxy's `client_max_body_size` and read/keepalive
  timeouts to match the server's `maxBody`, `timeoutRequestMs`,
  `timeoutKeepaliveMs`.

### Health check

Add a cheap route and point the proxy / orchestrator at it:

```sx
if req.path == "/healthz" { resp.body = "ok"; return; }   // 200
```

### Graceful shutdown (systemd / orchestrators)

`Server.stop()` is safe to call from a signal relay or another thread (it wakes
the loop). `run()` then stops accepting, closes idle keep-alives, drains
in-flight requests up to `shutdownTimeoutMs`, and returns; the caller calls
`close()`. Wire your `SIGTERM` handler to `stop()` so deploys drain cleanly.

```ini
# /etc/systemd/system/sx-app.service
[Unit]
Description=sx http app
After=network.target

[Service]
ExecStart=/usr/local/bin/sx-app
Restart=on-failure
# Let in-flight requests drain (>= shutdownTimeoutMs):
TimeoutStopSec=10
# Hardening:
DynamicUser=yes
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes

[Install]
WantedBy=multi-user.target
```

### Docker

Build a static Linux binary (`--self-contained` links musl) and ship it in a
minimal image — no runtime libc needed:

```sh
sx build --target aarch64-linux --self-contained -o sx-app app.sx   # or x86_64-linux
```

```dockerfile
FROM scratch
COPY sx-app /sx-app
EXPOSE 8080
ENTRYPOINT ["/sx-app"]
```

(Use `FROM alpine` instead of `scratch` if you want a shell / CA certs.)

### Build / linking notes

- **Static** (`--self-contained`): musl-linked, portable across Linux distros,
  ideal for containers. **Dynamic** (default on the host): links the system
  libc.
- **Cross-compile**: `sx build --target <triple>` (e.g. `x86_64-linux`,
  `aarch64-linux`). See [readme.md](../readme.md) for the cross-compilation
  details.
- **TLS**: native TLS is vendored (mbedTLS, compiled via `@import c`), so a
  `--self-contained` build links the crypto statically with no per-target
  archive to ship. See *Native TLS (HTTPS)* above; or terminate TLS at a proxy.

### Observability

Install `Config.onEvent` to log faults (it's called from the loop thread with
the event kind + slot + a status/detail; no format is forced) and poll
`Server.stats()` for counters — accepted/closed/active connections, requests
served, 4xx/5xx, timeouts, 503 sheds, bytes in/out, pool queue depth. Watch the
rejected/timeout/5xx counters for abuse or saturation.

### Tuning knobs (`Config`)

| field | purpose |
|-------|---------|
| `port`, `backlog`, `maxConn` | listener + connection ceiling (excess → shed) |
| `readBufCap`, `maxBody` | hard raw ceiling / max decoded request body (→ 413) |
| `maxHeaders`, `maxHeaderLine` | header-count / line-size caps (→ 431) |
| `timeoutRequestMs`, `timeoutKeepaliveMs` | slow-client eviction |
| `requestCount` | requests per connection, then close |
| `threadPoolCount`, `threadPoolBacklog` | pool size / queue (full → 503) |
| `handlerTimeoutMs` | per-request deadline (hard in pool mode) |
| `shutdownTimeoutMs` | graceful-drain bound |
| `onEvent`, `onEventCtx` | observability hook |
| `compressResponses`, `compressMinSize`, `compressLevel` | negotiated gzip/deflate policy (off by default) |
| `h2MaxStreams`, `h2IdleTimeoutMs`, `h2WriteTimeoutMs` | HTTP/2 stream limit and timeouts (needs `fibers`) |

---

## Stability

Every feature below has test coverage (`library/modules/std/http/*.test.sx`) run on each build,
subprocess-isolated, on macOS and validated end-to-end on aarch64-Linux.

**Supported (stable API):**

- `Server.init` / `run` / `tick` / `stop` / `close`; `Config`; the
  `(*Request, *Response, usize)` handler convention.
- HTTP/1.1 request parsing with the hardening guards (smuggling, overflow,
  resource caps), keep-alive + pipelining, inline and pooled handlers.
- Response: fixed body (`Content-Length`) and chunked streaming
  (`resp.stream`); bounded negotiated gzip/deflate; the `setStatus` /
  `setContentType` / `addHeader` / `disableCompression` helpers.
- Request bodies: `Content-Length` and inbound chunked decode, bounded by
  `maxBody`.
- Graceful shutdown (`stop`), the `Stats` counters + `onEvent` hook, and the
  per-request handler timeout (hard in pool mode).
- `http.Router`: method+path routing, path params, query/urlencoded-form
  parsing, JSON request/response helpers (over `std/json`).
- WebSocket (`std/http/websocket.sx`): the server upgrade inside a route
  handler and the ws:// / wss:// client, text messages only; protocol
  switches in general through `Response.upgrade`.
- Underlying `std/socket`, `std/event`, `std/thread`, `std/mem` — the stable
  subset this server stands on; per-OS-correct on macOS + Linux.

**Stable subset (cont.):**

- **Native TLS (HTTPS)** — `Config.tls` over vendored mbedTLS (TLS 1.2 + 1.3),
  with ALPN, SNI / multi-cert, and client-cert auth (mTLS); see *Native TLS
  (HTTPS)* above. An explicit min-version pin is future work (needs a small C
  shim — the mbedTLS setter is `static inline`).
- **Blocking HTTP/1.1 client** (`http.Client`) — sessions
  (`open`/`openAddr`/`sendOn`/`recvOn`/`closeConn` under `ClientOpts`):
  resolver or `Addr` dialing (unix included), connect + per-op I/O
  timeouts, HTTPS through the `TlsDialer` seam
  (`tls_mbedtls.TlsClientConfig` — `setup(.system)` verifies the chain
  and the hostname against the authorities the platform trusts: the
  Security framework on iOS and macOS, the distribution's CA bundle on
  Linux, the system store on Android, and `TlsErr.Store` on any other
  target; `setup(.ca{pem})` verifies against an explicit trust anchor
  and the hostname, the loudly-named `setup(.insecure)` verifies
  nothing; TLS 1.3 session tickets handled), chunked transfer decoding
  plus bounded transparent gzip/deflate content decoding, and truncated
  responses surfaced as errors — never a padded body. A `ClientRequest` (method, path, host, extraHeaders, body)
  is what `send`/`sendOn`/`request` write. Each `ClientResponse` holds its
  bytes in storage from the `context.allocator` current at the read, until
  its `deinit`; `ClientOpts.maxResponseBytes` bounds them.
  `recvStreamOn` and `fetchStream` give a `ClientStream` that reads the body
  in parts, and `std/http/sse.sx` is a Server-Sent Events client on it.
  `ClientOpts.acceptCompression=false` retains the coded representation
  instead.
  `Client.fetch(method, url, extraHeaders, body, …)` adds URL parsing,
  caller header lines on every hop (validated; `Authorization` and
  `Cookie` go only to the first URL's origin) and redirect following
  (301/302/303 → GET, 307/308 preserve, capped by
  `ClientOpts.maxRedirects`; https targets require a configured dialer);
  `ClientPool` adds single-threaded keep-alive reuse with a one-shot
  fresh-dial retry for the stale-keep-alive race.
- **Blocking HTTP/2 client** (`http.H2Conn`) — one TLS connection to one
  origin that agreed on `h2` through ALPN (`TlsClientConfig.setup(trust,
  alpn = .["h2"])` offers it; `TlsConn.alpn()` answers what the handshake
  agreed on), carrying one request at a time: HPACK heads with Huffman
  strings and the dynamic table, CONTINUATION, padding, SETTINGS and PING
  answered, flow control in both directions, and `H2Err.Closed` for a
  request a GOAWAY or REFUSED_STREAM left out, which can go again on a new
  connection. Every DATA frame it reads counts against the connection's
  window, which it hands back once half is used. End-to-end tests:
  `library/modules/std/http/h2.test.sx`.

**Not covered:**

- **Inline handler timeout** — cooperative only; no hard preemption (use pool
  mode).
- **multipart/form-data** — out of scope in `http.Router` (urlencoded only).
- **Long-running fuzz / load / stress harnesses** — a bounded fuzz *smoke* runs
  in the corpus; exhaustive fuzzing and load testing belong in CI (see
  `tests/`), not the per-build suite.

Treat anything not listed under "Supported" as subject to change.
