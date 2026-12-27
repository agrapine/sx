# `std/http` — running an HTTP server in production

`std/http` is a low-level HTTP/1.1 and HTTP/2 server on `context.io`: on the
loop of each worker of an `io.Evented`, or with a task for each connection on
any other `Io`. It aims to survive malformed clients, slow clients, overload, and restarts
without each application rediscovering the same failure modes. It is **not** a
web framework. See [SECURITY.md](../SECURITY.md) for the security posture.

```sx
@import "modules/std.sx";
@import "modules/std/http.sx";

handler :: (req: *http.Request, resp: *http.Response) {
    if req.path == "/healthz" { resp.body = "ok"; return; }
    resp.status = 404; resp.body = "not found";
}

main :: () -> i32 {
    s, e := http.Server.init(http.Config{ port = 8080 }, handler);
    if e { return 1; }
    s.run();          // serve until s.stop()
    s.close();
    return 0;
}
```

The handler of `Server.init` is one of these:

- A function or a lambda with no captures: `http.Server.init(cfg, handler)`.
- A pointer to an `http.Router` (`*router`), to a struct with
  `impl (*http.Request, *http.Response) -> void`, or to a lambda that
  captures. The server borrows it: the referent must outlive the server.
- A lambda that captures, or a struct value with that `impl`. `init` copies
  it into memory of `context.allocator`, and `close` frees that copy. Where
  no memory is left, `init` raises `HttpErr.Memory`.
  The handlers of all workers share that one copy: a handler that changes
  its state synchronizes the change.
- An `http.Handler` (`Closure(*Request, *Response) -> void`). The server
  does not free its env.

```sx
app : App = .{ … };
srv, e := http.Server.init(cfg, |req: *http.Request, resp: *http.Response|_{ app = *app } serve(app, req, resp));
```

`Server.run()` serves until `Server.stop()` is requested, then drains and
returns. `Server.close()` frees everything. A program that serves and runs
clients on one thread runs `Server.run()` as a task of `context.io` (see
`library/modules/std/http/server.test.sx`).

---

## Concurrency model

This is the contract you are programming against. Get it wrong and you get data
races or use-after-free. Get it right and the server is simple to reason about.

### Two tiers

`Server.run()` looks for the scheduler core of `context.io` once:

- **On a worker loop** (`io.Evented`, `io.Uring`, `io.Epoll` or `io.Kqueue`
  in `.pinned` mode, the default): the server watches its listener and its
  connections on the loop of the worker that calls `run`. Accept, read,
  parse, response writing, timeout eviction, the `Stats` counters and the
  `onEvent` hook run on that worker. A handler runs on the reactor fiber of
  the worker, under a request arena. A handler that parks (`io.sleep`, a
  client call, `req.readBody` with no bytes, any wait through
  `context.io`) goes on as a fiber of its own, and the worker serves the
  other connections meanwhile. Past `handlerTimeoutMs` such a handler's
  connection gets a 504 (an HTTP/2 stream gets a 504, or RST_STREAM CANCEL
  after its head), and its parked wait returns `Canceled`. An HTTP/1.1
  handler that sent its head with `resp.flush()` has no handler deadline
  (see [Streaming](#streaming)). A handler
  that computes without parking stalls its worker: there is no preemption.
  Each other worker of the core serves a shard of its own. With `reusePort`
  on TCP, each shard has its own listener of the port. Else the worker of
  `run` accepts each connection and gives it to the shards in turn, and the
  connection stays on the worker of its shard.
- **On a task of each connection** (`io.Threaded`, `io.Dispatch`, a
  `.stealing` `io.Evented`, any other `Io`): the server accepts with
  `netAccept` and serves each connection as a `concurrent` task with
  blocking-style code. `handlerTimeoutMs` is advisory there
  (`Request.deadlineMs`).

```sx
ev : io.Evented = .{};
ev.setup() catch { … };
push .{ io = *ev } {
    cfg : http.Config = .{ port = 8080, reusePort = true, streamRequestBody = true };
    srv, e := http.Server.init(cfg, handler);
    … srv.run(); srv.close();
}
ev.deinit();
```

`run` and `close` run under the same `context.io`. A handler that went on as
a fiber runs on a **guard-paged stack** of the `Io` — keep large buffers on
the heap or the per-request arena, not in locals (an overflow faults loudly,
it never corrupts). `run` cancels the handler tasks that remain and returns
once each returned.

### Per-request lifetime — what is valid, what you may keep

- The `Request` views (`method`, `path`, headers, `body`) point **into the
  connection's read buffer** and are valid **only during the handler call**.
  Copy anything you need to retain beyond the handler return.
- The `Response` body and headers you set are serialized when the handler
  returns (or streamed — see below). After that the per-request scratch is
  reclaimed. Don't hand the framework a pointer into memory that dies before the
  response is sent.
- The handler runs under a **per-request arena**: everything it allocates
  through the implicit context dies with the request. On a worker loop, a
  response body of 4 KiB or more that the write buffer of the connection
  cannot hold goes to the socket from its own memory, after the head in the
  write buffer: one `sendmsg` of the two, or one `TlsConn.writev`. A body in
  the request arena keeps the arena until the send ends, and a body that
  views the request bytes (an echo of `req.body`) keeps the read buffer.
  Another body, and a body of a handler that parked, are copied into the
  write buffer of the connection.

### Allocator and thread-safety rules

- **The Server's constructing allocator must be thread-safe** where more
  than one thread serves (`reusePort` shards, a task of each connection
  under `io.Threaded`): `mem.kAllocator`/malloc — never an `Arena`.
- **`mem.kAllocator` is thread-safe** (malloc/free). **`Arena`
  allocates from any thread** when its parent is thread-safe. Its `reset` and
  `deinit` are not thread-safe. **Every other context-flowing allocator is not
  thread-safe** — never share one across threads.
- On a worker loop, a connection rents its read buffer and its write buffer
  from a pool of its worker at the first read and the first response of a
  request. It gives them back when it waits for its next request, so an idle
  keep-alive connection holds neither. A buffer that grew past the pool size
  stays with its connection. The pools are freed at `Server.close()`.
- On io_uring, a plaintext request that one receive gives whole is parsed and
  served from the buffer of the worker's buffer ring that the kernel filled:
  no read buffer and no copy. Bytes left after the dispatch move to a read
  buffer of the pool, and the ring buffer goes back to the kernel. A handler
  that parks keeps the ring buffer's memory until it returns: a spare buffer
  of the shard takes its place in the ring, so the ring keeps all its buffers.
- On io_uring with no TLS, where each shard has its own listener and the
  kernel runs READV_FIXED (Linux 6.15), the accept makes each connection a
  direct descriptor: a slot of the file table of the
  worker's ring, which the file table of the process does not hold. The
  receives, the sends, the shutdown of an error close and the close name the
  slot. A connection that goes to HTTP/2 or to an `Upgrade.take` gets a
  descriptor of the process first (FIXED_FD_INSTALL). A resident upgrade
  keeps its direct descriptor and its receive. The servers on one
  worker share its table, of up to 65536 slots under the descriptor limit of
  the process, and an accept that finds it full waits as at that limit. An
  older kernel frees the file of a closed direct descriptor only once each
  earlier request on a direct descriptor ended, and its connections keep
  descriptors of the process.
- On io_uring, a send of 8 KiB or more goes as a zero-copy send (SEND_ZC or
  SENDMSG_ZC): the connection keeps the bytes until the kernel gives them
  back. A connection whose zero-copy send the kernel copied (a send to a local
  socket) or could not pin (the memlock limit of the process) sends with
  copies from then on. A shard whose socket or kernel refused one (a Unix
  socket, or SENDMSG_ZC before Linux 6.1) sends each response with copies.
- Streamed-response scratch is a single bounded buffer reused per chunk and
  freed at stream end (or on abort).
- A content-encoded stream retains one 16 KiB source window plus the selected
  Brotli, gzip or zlib codec state. Its memory does not grow with the representation.

### Scaling across cores

Run the server under an `io.Evented` with one worker per core and set
`Config.reusePort = true`: each worker binds its own `SO_REUSEPORT` listener of
the port and serves a shard of its own (its slots, buffers, deadline wheel and
counters). `stats()` sums the shards.

- The **kernel** distributes incoming connections across the listeners —
  no shared accept lock, no cross-thread hand-off. On **linux** the
  4-tuple is hashed across listeners (even spread under load). **darwin**
  makes no distribution promise for TCP (it tends to favor recently-bound
  sockets) — fine for development, measure before relying on it in
  production there.
- Sharing is **opt-in and all-or-nothing**: every listener on the port
  must set `reusePort`. A plain bind against a shared port still fails
  with `Bind` (no accidental sharing), and a refused `SO_REUSEPORT`
  setsockopt is a hard `Bind` fault, never a silent solo bind. **Windows**
  has no `SO_REUSEPORT`, so `reusePort` gives `Bind` there.
- Handlers of different shards run at the same time. App state that they
  share needs its own synchronization.

### Misuse cases to avoid

- Returning a pointer into the `Request`/read-buffer from a handler and using it
  later — the buffer is reused by the next request.
- Sharing an `Arena` (or any allocator that is not thread-safe) across the shards.
- A handler that computes for long on a worker loop — it stalls the
  connections of its worker. Split the work, or wait through `context.io`.

---

## Routing and middleware

`http.Router` compiles its patterns into a tree of path segments. A segment
that starts with `:` is a param. At each segment a static segment wins over
a param, so `/users/me` and `/users/:id` both route in any order.

```sx
hUser :: (rc: *http.RouteCtx) {
    id := rc.param("id") ?? "";
    rc.text(200, id);
}

hItems :: (rc: *http.RouteCtx) {
    limit := strconv.parseInt(i64, rc.query("limit") ?? "10") catch 10;
    rc.json(200, Items{ limit = limit });
}

router := http.Router.init(0);
router.use(logRequests);
router.get("/users/:id", hUser);
api := router.group("/api", .{ middleware = .[http.compress()] });
api.get("/items", hItems);
srv := try http.Server.init(cfg, *router);
```

A middleware is a `Closure(*RouteCtx, http.Next) -> void`. It calls
`next(rc)` to run the rest of the chain, or answers the request without the
call. `use` adds middleware to every route of the router, and a group adds its
own after it. A route with no middleware calls its handler directly.

The router owns the middleware it is given: `deinit` frees the environment of
each closure once, also when one closure is in several lists. A middleware is
a function, a lambda with no captures, `http.compress(...)`, or a closure that
`mem.closure` made from the allocator current at `Router.init`. It is never a
`*f` borrow or a function-pointer value.

`router.staticDir("/static", "public", .{})` serves each regular file at
the top level of the directory `public` at `/static/name` for `GET` and
`HEAD`. It serves no file of a subdirectory and no symbolic link. The router
reads the files when `staticDir` is called and keeps them in memory with
their ETag and media type. A file with a compressible media type also keeps
a `br` and a `gzip` version: its sibling `name.br` or `name.gz` where that
is not older than the file, else the file compressed once. Of the versions
that a file has, a request gets the one whose coding its `Accept-Encoding`
names with the highest q-value, and the smaller of two with one q-value,
with `Vary: Accept-Encoding`. Identity takes part where the field names it,
and the plain file goes where no coding of the file takes part. A request
whose `If-None-Match` names the ETag gets a 304 that carries only the ETag
and the Vary. The header lines of a version go after the lines that a
middleware gave the response. A name that starts with `.` gets 404. A
request checks its file and its siblings again where the last check is older
than `revalidateMs` (1 s), so a changed file goes out within that time. Each
response holds the version of the file that it sends (`Response.hold`), and
the last response that sends a replaced version frees it. A file added after
`staticDir` is read for each request. With `cache = false` each request reads
its file, and with `precompressed = false` a file has no compressed version.
The directory reads and frees versions on the threads of the requests,
through the allocator current at `Router.init`: on a server with more than
one thread, that allocator is safe for threads.

`router.handle(method, pattern, *h)` routes to `h`, a handler of
`http.Server` that the router borrows, such as a `grpc.Server`
(`server.mount(*router)` in `docs/grpc.md`).

`rc.param`, `rc.query`, `rc.form` and `rc.header` return `?string`: null when
the request has no such value. `rc.queryEach(f)` calls `f(name, value)` for
each query pair. A value with no `%` or `+` is a view of the request, and
costs no allocation. `rc.text(status, s)` and `rc.json(status, value)` write
the response.

## Streaming

- **Handler streaming** (`resp.flush()`): the handler sends its response in
  parts while it runs, for Server-Sent Events or a large file:

  ```sx
  resp.setContentType("text/event-stream");
  resp.flush() catch { return; };              // the head goes out
  while true {
      ev.waitTimeout(io.ms(15000)) catch { return; };   // parks the fiber
      resp.write("data: tick\n\n") catch { return; };  // one chunk
  }
  ```

  Over HTTP/1.1 the first `flush` sends the head with
  `Transfer-Encoding: chunked`, and the body until then (`resp.body`, or the
  bytes that `write` gave) as the first chunk. A later `flush` sends the
  `resp.body` that the handler set since then, and with no body it sends
  nothing and raises as `req.check` does. Each later `write` sends its
  bytes as one chunk and parks the fiber while the socket does not take
  them. When the handler returns, the server sends the `resp.body` that the
  handler set after its writes, then the last chunk and the trailers of
  `resp.addTrailer`, and the connection serves its next request.
  `req.setDeadline` bounds the writes of the handler, not this end. A HEAD
  request, a 204 and a 304 get the head alone. To an HTTP/1.0 request the
  body goes without chunks, and the connection closes after it. A flushed
  response is not compressed. Over HTTP/1.x, a handler that does not call
  `flush` gets the buffered response with `Content-Length`. Over HTTP/2,
  `flush` and `write` give the head and their bytes to the connection, which
  sends the head with no `content-length` unless the handler returned first.

  On a worker loop the read watch of the connection stays on while the
  handler streams. The end of the stream from the client, a write that
  makes no progress for `timeoutRequestMs`, and `Server.stop()` close the
  connection and cancel the fiber of the handler: its parked `context.io`
  call returns `Canceled`, and its next `write` raises `BodyErr.Closed`.
  Its `defer`s run before its slot is free. `handlerTimeoutMs` applies
  until the head goes out: a handler that parks past it before its
  `flush` gets the 504. After the head, the stream is bounded by the
  client, by write stalls, by `req.setDeadline` checks of the handler and
  by `Server.stop()`. On a task of each connection, `Server.stop()` waits
  for the other requests in flight and then cancels the task of a
  streaming handler, whose connection closes with no last chunk, and the
  first `write` after the client closed raises `BodyErr.Closed`.
- **Response streaming** (`resp.stream(producer, ctx)`): emit a large body via
  `Transfer-Encoding: chunked` without buffering it whole. The producer is a
  resumable pull `(ctx, offset, dst, dstCap) -> count` (0 = end). The server
  pulls one bounded piece at a time, backpressure-aware. See
  `library/modules/std/http/server_streaming.test.sx`.
  The server pulls the producer after the handler returns, on the fiber or
  the task of the handler, while the request arena lives: `ctx` may point
  at `req.*` views and arena allocations. A producer that parks in
  `context.io` (a file read on io_uring, an event wait) parks that fiber
  alone, and a close of the connection cancels it as it cancels a
  streaming handler. On a worker loop each pull is a turn of the worker,
  so a producer that does not park leaves the other connections their
  turns.
- **Request bodies (accumulated, the default)**: a `Content-Length` or
  `Transfer-Encoding: chunked` body is decoded into `Request.body`, bounded by
  `Config.maxBody` with early **413** rejection. See
  `library/modules/std/http/wire.test.sx`.
- **Request-body streaming** (`Config.streamRequestBody`): every
  body-carrying request is dispatched at HEADERS-COMPLETE with
  `Request.body == ""`. The handler pulls the decoded body incrementally —

  ```sx
  n := req.readBody(@scratch[0], scratchCap);   // > 0 bytes; 0 end; -1 fault
  ```

  `readBody` decodes the body from the read buffer of the connection, and a
  read with no bytes parks the handler until bytes arrive, so a body of any
  size streams through bounded memory. It also works on accumulated requests (serves
  `Request.body` through a cursor), so handler code can be mode-agnostic.
  Semantics to know:
  - **`maxBody` does not apply** to streamed requests — the reading handler
    is the bound. Refuse an oversized upload by responding (e.g. 413) without
    draining. The server then closes the connection after the response.
  - An **early response** (before `readBody` returned 0) always closes the
    connection — the unfinished inbound stream can never pipeline — and the
    response carries `Connection: close`. A `resp.flush()` before the end of
    the body ends the body: a later `readBody` gives -1.
  - `readBody` returning **-1** means the connection died (peer reset, bad
    chunk framing, eviction): respond-and-return. The response is discarded
    if the socket is already gone.
  - The delivery deadline (`timeoutRequestMs`) becomes a **stall** bound,
    refreshed on every piece of body progress. `handlerTimeoutMs` starts
    once the body completes.

  See `library/modules/std/http/server_streaming.test.sx`.

---

## WebSocket

`std/http/websocket.sx` (scope `websocket`, imported explicitly) speaks RFC
6455 text and binary messages on both sides, with no extensions.

A route handler makes its own checks and then calls `websocket.accept`. A
valid upgrade answers 101 with `Sec-WebSocket-Accept`. An invalid one answers
400, or 426 for a version other than 13. A handler that refuses answers an
ordinary response.

```sx
hWs :: (rc: *http.RouteCtx) {
    if http.findHeader(rc.req, "authorization") != "Bearer t" { rc.resp.status = 401; return; }
    websocket.accept(rc, .{ onOpen = onOpen, onText = onText, onBinary = onBinary, onClose = onClose, ctx = *state });
}
```

- The mechanism is `Response.upgrade`, open to any protocol switch. Once
  the 101 is written, the connection takes one of two forms:
  - On a worker loop (`Server.run` on a `.pinned` `io.Evented`), an
    `Upgrade` with `resident` set stays in the slot of its connection on
    the loop of the worker, with no fiber, task or thread for it. The
    worker reads the socket into the receive buffers of the slot, and the
    protocol (`http.Resident`) consumes the bytes in place. Its bytes go
    out through the write buffer of the slot, with one send for each read.
    Its timers are on the deadline wheel of the worker. The context of the
    protocol is a block of `Resident.ctxSize` bytes from a pool of the
    worker. A task on another thread sends through `ResidentHost.kick`,
    which runs `onKick` on the worker, also while another call of the
    connection waits. A resident connection that waits for bytes holds no
    read buffer and no write buffer.
  - Else the server calls `Upgrade.take` with the socket, its TLS session
    and the bytes read past the request, on the task of the connection, or
    on a new fiber of the worker for an `Upgrade` with no `resident`. The
    take of `websocket.accept` serves the connection through `context.io`
    until it ends.
- The server calls `Upgrade.drop` for a switch that it lets go of before
  the 101 drained. Each switch ends in exactly one `onOpen` or `take`, or
  one `drop`. No handler, request or keep-alive deadline applies to an
  upgraded connection.
- `Server.stop` sends a close frame with 1001 on each WebSocket, and the
  connection reaches `onClose` with 1001. The stop cancels the wait of a
  callback that waits, and the close frame goes out once it returns.
- The callbacks run on the worker or the task of the connection, one at a
  time, each receiving `ctx` as `*void`. A callback that waits parks its
  fiber: the worker serves its other connections, and the connection reads
  no byte until the callback returns. A callback that blocks its thread
  blocks every connection of its worker. `onText` and `onBinary` get whole
  messages, with fragments reassembled. A message past `maxMessage` fails
  the connection with 1009. A binary message with no `onBinary` fails the
  connection with 1003. `onClose` gets the peer's close code, the code a
  protocol fault failed the connection with, 1001 at a stop, or 1006 when
  it ended without a close frame.
- The frames that the callbacks send for the messages of one read go out in
  one write after them, with no lock. A frame that another task sends takes
  the lock of the Conn. On a task it goes out at once. On a worker loop it
  waits for `onKick`, and a sender waits while 256 KiB of such frames wait.
  `sendText` of the message that `onText` holds does not check its UTF-8
  again. A text frame whose bytes are all ASCII skips the UTF-8 check: the
  unmask finds that in the same pass.
- A frame whose payload length is in a longer form than it needs fails the
  connection with 1002. A close of this side with 1005, 1006 or 1015 sends
  a close frame with no code. No frame goes out after the close frame.
- Every `accept` that answers 101 ends in exactly one `onClose`. A
  connection that never opens (the client left before the 101 drained)
  gets `onClose` with 1006 and no `onOpen`, on the task that gave it up.
  That Conn's `sendText`, `sendBinary` and `close` return `Closed`.
- A `*websocket.Conn` is valid from `onOpen` until `onClose` returns.
  `sendText`, `sendBinary` and `close` are safe from any task in that span
  and return `Closed` once the peer is gone, never SIGPIPE. Share a Conn
  across tasks under a lock that `onClose` takes to drop it.
- After `pingIntervalMs` with no inbound byte the server pings. A ping
  still unanswered after the next such interval ends the connection as
  1006, through `onClose`. A `pingIntervalMs` of 0 or less sends no ping.
- The buffers of a connection come from the Server's allocator, which is
  also the `context.allocator` of the callbacks. A read buffer grows with
  the bytes that arrive, not with the length that a frame head announces.
  A wss connection's TLS session borrows `Config.tls` until its `onClose`
  returns.

The client is blocking and single-threaded:

```sx
ws, e := websocket.connect("wss://host/ws", "Authorization: Bearer t\r\n", opts);
ws.sendText("hi") catch {};
ws.sendBinary(bytes) catch {};
m, re := ws.recv(3000);        // the next text or binary message, or the peer's close
...
m.deinit();
ws.ping("p", 3000) catch {};   // awaits the pong
ws.close(1000) catch {};       // returns the client's storage
```

`opts` is an `http.ClientOpts`: `connectTimeoutMs` bounds the connect,
`ioTimeoutMs` each write and each read outside `recv` and `ping` (which take
their own timeouts), and `tls` dials wss://. An `ioTimeoutMs` of 0 sets no
limit, but a `recv` or `ping` timeout of 0 or less waits for nothing:
`recv(0)` gives a message that already arrived, else raises `Timeout`.
`connect`'s optional fourth argument, `maxMessage` (16 MiB by default, as
on the server), bounds each inbound message: a longer one fails the
connection with 1009 and `recv` or `ping` raises `TooLarge`. A non-101
answer is `Error.Refused`. The client masks its frames, answers the
server's pings while it reads, and holds its storage — and each Message's —
in the `context.allocator` current at `connect`.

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
  `ClientErr.Timeout`.
- After a raise, the connection can carry part of a request: `fetch` and
  `ClientPool` close it, and a caller of `sendOn` closes its own.
- A 307 or 308 after a body in parts comes back to the caller, because its
  source was read. `ClientPool` sends a request again on a new connection
  only when no byte of its body went out.

See `examples/http/an-http-client-sends-a-request-body-in-parts-and-reports-each-part.sx`.

`std/http/sse.sx` is a client of a `text/event-stream`, with the semantics
of the EventSource of the WHATWG HTML standard:

```sx
es := sse.open("https://host/events", "Authorization: Bearer t\r\n", lastEventId, opts);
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
  and `Cache-Control: no-cache`, and `Last-Event-ID` where the last event ID
  is not empty. The last event ID is the `lastEventId` given to `open` until
  an event sets one. A header line of the caller that names one of these
  fields, or a `lastEventId` that holds CR, LF or NUL, is `Error.Header`.
- A status other than 200, or a Content-Type other than
  `text/event-stream`, closes the client and raises `Error.Refused` with the
  status. A later `next` raises `Error.Closed`. `es.lastEventId()` gives the
  ID that the next connection sends, and
  `sse.open(url, headers, es.lastEventId(), opts)` gives a client that goes
  on after the last event of the closed one.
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

See `library/modules/std/http/client.test.sx`,
`library/modules/std/http/sse.test.sx` and
`examples/http/an-sse-client-follows-a-stream-after-a-given-event-id-and-after-a-refusal.sx`.

---

## HTTP/2

`http.Server` serves HTTP/2 (RFC 9113) on a connection that agrees on `h2` through ALPN, or that opens with the cleartext
preface of HTTP/2 (prior knowledge). Every other connection is HTTP/1.x.
Over TLS, offer both protocols:

```sx
ts := try tls.Server.fromFiles("cert.pem", "key.pem", .{ alpn = .["h2", "http/1.1"] });
cfg : http.Config = .{ …, tls = ts, streamRequestBody = true };
```

On a worker loop, the loop drives an HTTP/2 connection on the read and write
watches of its slot. One fiber at a time reads and writes the socket, encodes
HPACK and keeps the flow control. A stream whose request ended in the frames
of a read runs its handler inline on the reactor fiber once the frame that
ended it is taken, and its response leaves in the same write as the other
frames of that read. A handler that
parks goes on off the reactor fiber, and the loop goes on with the other
streams. A stream whose body still comes runs its handler as a task on the
worker of the connection. Without a worker loop, a task of the connection
does this work through `context.io`, and the handler of each stream runs as
a task of its own. A handler that returns off the fiber that drives the
connection hands its response to that fiber, which writes the responses of
the handlers that returned in one batch. The server gives each stream a
window of 1 MiB and the connection a window of 16 MiB, and takes frames of
up to 64 KiB. A connection keeps at most 8 streams for its next streams. It
keeps its read and write buffers from turn to turn, and frees them where
they hold no byte once it read no byte for 1 s. The
frames, HPACK and flow control are those of the client in `std/http/h2.sx`. The handler is the same
handler as for HTTP/1.x. `req.version` is `"HTTP/2"`.
`req.headers` holds the regular fields of the request with lowercase names,
and `req.headersRaw` is empty. `findHeader` and `countHeader` read either.

A handler reads the body in parts and writes the response in parts while it
runs:

```sx
handler :: (req: *http.Request, resp: *http.Response) {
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
  `resp.addTrailer`, and ends the stream. Where the handler returns before
  the head went out, the head carries the `content-length` of all the bytes,
  and the last DATA frame ends the stream. To a HEAD request, `resp.write`
  sends the head and no bytes.
  Over HTTP/1.x before a `resp.flush()`, `resp.write` adds the bytes to the
  body, and the server sends no trailers (see [Streaming](#streaming)). A
  body of up to 64 bytes stays in the Response, with no allocation:
  `resp.content()` reads it. `resp.writeInt(n)` writes the
  decimal of `n`.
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

A request whose header block RFC 9113 calls malformed gets RST_STREAM
PROTOCOL_ERROR, and its handler does not run:

- a pseudo-field that comes twice, after a regular field, or that §8.3.1
  does not define,
- no `:method`, `:scheme` or `:path`, an empty `:scheme`, or a `CONNECT`
  with `:scheme` or `:path`, or with no `:authority` (§8.5),
- a field name that is empty, or that holds a byte other than a lowercase
  token character (§8.2.1),
- a value of a field, a pseudo-field too, with NUL, CR or LF, or with a
  space or a tab at either end,
- a connection-specific field (`connection`, `keep-alive`,
  `proxy-connection`, `transfer-encoding`, `upgrade`), or a `te` other than
  `trailers` (§8.2.2).

Trailers of a request follow the rules of its regular fields and hold no
pseudo-field (§8.1). Trailers that break them get RST_STREAM
PROTOCOL_ERROR. The handler of the stream does not start, or gets a cancel
where `streamRequestBody` started it.

The server announces `SETTINGS_MAX_CONCURRENT_STREAMS` from `h2MaxStreams`
(default 100). A stream past it gets RST_STREAM REFUSED_STREAM and no fiber,
so `h2MaxStreams` bounds the fibers that one peer can cause. The connection
takes the frame after a RST_STREAM once the canceled handler returned, so
that a new stream finds the place of the reset one free.

An HTTP/2 connection has its own timeouts. `timeoutKeepaliveMs` and
`requestCount` do not apply to it. A connection with no open stream ends,
with GOAWAY, after `h2IdleTimeoutMs` (default 300000, null keeps it). A
connection whose queued frames make no progress for `h2WriteTimeoutMs`
(default 30000, null waits without a bound) ends. `Server.stop` sends GOAWAY to each HTTP/2 connection,
which ends once its last stream ends, within `shutdownTimeoutMs`.

`tests/h2_server_interop.sh` runs the HTTP/2 client of Go's `net/http`
against the server, over cleartext and TLS: many streams on one connection,
bodies of megabytes both ways, flow control, and a reset stream. See also
`library/modules/std/http/h2_server.test.sx`.

---

## Negotiated response compression

Response compression is off by default. The `http.compress` middleware
enables it for the routes it wraps:

```sx
router.use(http.compress(.{ minSize = 1024, level = 6 }));
// or for one group of routes:
api := router.group("/api", .{ middleware = .[http.compress()] });
```

The middleware sets `resp.compression`, the policy of one response. A handler
of a plain `Server` sets the field itself. A response with no policy is sent
as the handler made it, and the server does not read `Accept-Encoding` for it.
`level` is 0...10 and `minSize` is 0 or more: the server answers 500 to a
response whose policy is outside them, whatever the coding. The HTTP/1.x
server applies the policy. The HTTP/2 server sends the body as it is.

For complete compressible media types (`text/*`, `application/json`,
`application/javascript`, `application/xml`, and `image/svg+xml`), the server
parses every `Accept-Encoding` field and selects the highest-quality supported
representation: `br` (Brotli), gzip, RFC 9110 `deflate` (zlib framing), or
identity. Wildcards,
duplicate entries, qvalues, and an explicit identity refusal are handled
independently. A policy or size-floor exit may use identity only when identity
is acceptable. Otherwise the response is 406. Streams are encoded
incrementally because their final size is not known when the head is sent.
Each tier retains bounded codec state and yields between cooperative encoder
steps.

Eligible responses carry `Vary: Accept-Encoding` even when this request chose
identity. A handler-provided `Content-Encoding` stack is preserved byte for
byte and never encoded again, but receives 406 unless the request accepts every
coding in the stack. These responses are intentionally left unchanged:

- `resp.disableCompression()` was called
- a request has `Range`, the response is 206/416, or any response field is
  `Content-Range` (transforming a selected range would invalidate offsets).
- any `Cache-Control` field includes `no-transform`
- a strong ETag or representation/content digest describes the identity bytes
- status 204/304, an ineligible media type, or a fixed body below the floor.

`Response.extraHeaders` must not contain `Content-Length` or
`Transfer-Encoding`. Framing belongs to the server. A handler that supplies
either gets an atomic 500 response before any conflicting head is written.
An empty `Response.contentType` sends no `Content-Type`.
For streamed bodies, producer return values are `>0` data, `0` clean EOF, and
negative source failure. A failure closes the connection without a terminating
zero chunk, and that connection is never reused.

A handler whose `body` or `extraHeaders` views memory that it lends sets
`Response.hold`. The server calls `hold.done(hold.state)` once, on any
thread, when it reads the response no more: after the last byte of the body
is copied or sent, or when the response or its connection ends first. It
calls it before the request arena goes back, so `hold.state` can be in that
arena.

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
`http.ContentCoding.gzip` or `.deflate`. Null means no transform. Stale
`Content-Encoding` plus encoded `Content-Length` fields are removed from
`headersRaw`, and `body.len` is the authoritative decoded size. Coded 206/416
or any `Content-Range` response is returned unchanged.

Set `ClientOpts.acceptCompression = false` to neither advertise nor
transparently decode. If the caller manually sends an `Accept-Encoding` in that
mode, arbitrary unknown, repeated, or stacked coding fields and the coded body
remain intact, allowing explicit codec use. With decoding enabled, exactly one
supported coding is required. Malformed framing/coding lists, unsupported
codings, truncated streams, and checksum failures return `ClientErr.Recv`.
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
  `\r\n`. A bare `\n` never terminates a request line, header line, or chunk.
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
  (RFC 9112 §7.1.2 allows dropping trailers, the disallowed-field merge
  hazard is the reason).
- **Request-target forms** (RFC 9112 §3.2): origin-form routes as-is
  absolute-form is accepted with the authority exposed on
  `Request.authority` and the embedded path routed. `OPTIONS *` is accepted.
  asterisk-form with any other method → 400. Authority-form (and CONNECT in
  any form) → 501/400 — no tunneling.
- **Path canonicalization** (RFC 3986): the routable path is percent-decoded
  and dot-segment-normalized before routing (`%2e%2e` cannot smuggle a
  `..`). The query string is never decoded at this layer. Rejected with
  **400**: malformed escapes, decoded control bytes (`%00`, `%0D%0A`),
  `%2F` (a decoded `/` would change segmentation — the encoded-slash
  bypass), `%3F`, and `..` climbing above the root.
- **Host** (RFC 9112 §3.2): exactly one `Host` required on HTTP/1.1
  (missing or duplicated → 400). HTTP/1.0 exempt.
- **`Expect: 100-continue`**: a 1.1 request with a declared, not-yet-arrived
  body gets one interim `100 Continue`. Up-front rejects send the final
  status directly. Any other expectation → 417.
- **Automatic HEAD**: handlers run as for GET. The response keeps the GET's
  headers (including `Content-Length`) with no body bytes. The `Router`
  dispatches HEAD to GET routes when no HEAD route exists. `204`/`304`
  never carry a body or a `Content-Length`, over HTTP/1.1 and HTTP/2.
- **`Date`** on every response (cached per second). Optional `Server:` via
  `Config.serverName`.
- **`Connection`** is parsed as a comma-separated token list (`close, TE`
  reads as close). If both `close` and `keep-alive` appear, close wins.

---

## Deployment

### Listener addresses (IPv6, bind address, Unix sockets)

The listener is configured entirely from `Config`:

- **`port`** — `0` binds a port the kernel chooses. `init` records the
  bound port in the server's `cfg.port`.
- **`bindAddr`** — a NUMERIC address literal. The family follows it.
  `""` (default) binds IPv4 `INADDR_ANY`. `"127.0.0.1"` restricts to v4
  loopback. `"::"` makes an IPv6 listener that ALSO serves v4 by default
  (see `ipv6Only`). `"::1"` is v6 loopback only. A value that parses as
  neither family is `HttpErr.Bind` — never a fallback bind. Hostnames are
  not resolved here (a bind address is infrastructure, not DNS). Use
  `socket.resolve` yourself if you must.
- **`ipv6Only`** — every v6 listener sets `IPV6_V6ONLY` explicitly from
  this (default `false` = deterministic dual-stack, v4 connections arrive
  as mapped addresses), never the OS's sysctl-dependent default.
- **`unixPath`** — non-empty makes an AF_UNIX listener on that path
  (`port`, `bindAddr`, `reusePort` do not apply, combining with
  `bindAddr`/`reusePort` is `HttpErr.Config`). **The path belongs to the
  server, exclusively**: whatever file is there is unlinked before bind
  (a regular file included), and `close()`/`stop()` remove it — so never
  point two servers at the same path (they unlink each other's live
  socket), and never point it at a file you value. Typical use: a local
  reverse proxy (`proxy_pass http://unix:/run/app.sock:` in nginx) with
  no TCP port exposed at all.
- A v4-mapped literal (`"::ffff:127.0.0.1"`) makes an AF_INET6 listener
  that plain v4 clients reach (OS mapping semantics). With
  `ipv6Only = true` it fails loudly at bind.
- Client-side, `std/socket` grew the matching primitives: a generic
  `Addr` with `parseAddr` (numeric), `addrUnix`, and `resolve`
  (getaddrinfo — the DNS-capable one), plus `connectTo`/`bindTo`/
  `addrFamily`. End-to-end example:
  `library/modules/std/http/server.test.sx` (`bindAddrs`).

### Native TLS (HTTPS)

Serve HTTPS in-process — no reverse proxy required — by handing `Config.tls` a
`tls.Server`. Only a program that imports `std/http/tls.sx` compiles the
crypto. Plaintext servers link none of it.

```sx
@import "modules/std/http.sx";
tls :: @import "modules/std/http/tls.sx";

main :: () -> i32 {
    server := tls.Server.fromFiles("cert.pem", "key.pem", .{ alpn = .["h2", "http/1.1"] }) catch |err| {
        print("TLS setup failed: {}\n", err); return 1;
    };
    defer server.deinit();
    cfg : http.Config = .{ port = 443 };
    cfg.tls = server;                           // null (the default) = plaintext
    srv, e := http.Server.init(cfg, handler);
    if e { return 1; }
    srv.run();
    0
}
```

- `std/http/tls.sx` implements the `TlsConn` / `TlsAcceptor` / `TlsDialer`
  seam (TLS 1.2 + 1.3) over vendored AWS-LC 5.15.0 on Linux and macOS,
  x86-64 and aarch64, and over vendored mbedTLS v3.6.6 on each other target.
  The caller does not select the backend. A connection is negotiated
  through a `CONN_TLS_HANDSHAKE` state before its first request. A per-session
  setup failure drops the connection — **it is never served in the clear**.
- `Server.fromFiles(cert, key, opts)` loads a PEM cert chain + private key from
  disk. `Server.fromPem(certPem, keyPem, opts)` takes the bytes directly. Both
  take `context.allocator` and give a server that `deinit` frees. A bad
  cert/key raises a `tls.Err` naming the step that failed (`Read`, `Seed`,
  `Cert`, `Key`, `Config`, `Ticket`) with nothing left to `deinit`.
- The minimum version defaults to TLS 1.2 (preferring 1.3). The crypto is
  vendored (no system TLS library) and links into the binary.
- **ALPN**: `opts.alpn` advertises protocols in preference order
  (e.g. `.["http/1.1"]`). A client whose ALPN offer has no overlap is refused
  at the handshake. A client that sends no ALPN extension still connects.
- **Several loops**: the loops of the SO_REUSEPORT pattern may share one
  `tls.Server`, and the handshakes of their threads take no lock of one
  another. AWS-LC keeps a random generator for each thread, and an RSA
  signature holds no lock. mbedTLS locks a DRBG for each output and an RSA
  key for the whole of each private-key operation, so under mbedTLS each
  thread that drives handshakes has a DRBG and a copy of each RSA key of its
  own.
- **Resumption**: the server sends a TLS 1.3 session ticket after each full
  handshake, and resumes the session of a ticket a client offers.
- **Kernel TLS**: on Linux, once a TLS 1.3 handshake is over, the session
  gives the record crypto of each direction to the kernel (kTLS) where the
  kernel has the `tls` module. With both directions in the kernel, an
  AWS-LC session frees its `SSL` object, and an mbedTLS session frees its
  record buffers. A close_notify from the peer is a clean end, a
  NewSessionTicket is passed over, and a KeyUpdate moves the kernel to the
  next key of the peer. The session answers a KeyUpdate that asks for an
  update with a KeyUpdate of its own and the next sending key. Where the
  kernel takes no keys, the backend keeps the records.
- **Suites**: a TLS 1.3 server picks `TLS_AES_128_GCM_SHA256` first among the
  suites the client offers.
- **SNI / multi-cert**: `server.addSniCertFiles(name, cert, key)` (or
  `addSniCert` for bytes) serves an extra identity when the client's SNI
  names `name` (exact, case-insensitive). No match falls back to the cert of
  `fromFiles` — unknown/IP connections get the default identity, never a
  refusal.
- **Client-cert auth (mTLS)**: `server.requireClientCertFiles(ca)` makes
  every handshake require a client certificate verifying against the CA chain
  (a self-signed client cert can BE the anchor). A cert-less or untrusted
  client fails the handshake and is dropped — never served.
- DATA-phase cross-direction TLS wants (a read needing writability, a write
  needing readability — renegotiation/ticket-shaped flows) are tracked on the
  connection and retried on the correct readiness. They neither stall to the
  deadline nor spin the loop.
- TLS just terminates the transport: the handler, routing, streaming, keep-alive,
  and all limits work identically over the encrypted connection. End-to-end
  tests: `library/modules/std/http/tls.test.sx` (basics, ALPN + SNI + mTLS,
  cross-direction wants at the seam).

Native TLS and a terminating reverse proxy are **both** supported — pick one.

### HTTP/3 (QUIC)

Serve HTTP/3 next to TCP by handing `Config.h3` an `h3.Acceptor`. Only a
program that imports `std/http/h3.sx` compiles the QUIC engine (vendored
ngtcp2 1.26.0 and nghttp3 1.19.0 on AWS-LC). Any other program links none
of it.

```sx
@import "modules/std/http.sx";
tls :: @import "modules/std/http/tls.sx";
h3 :: @import "modules/std/http/h3.sx";

main :: () -> i32 {
    ts := tls.Server.fromFiles("cert.pem", "key.pem", .{ alpn = .["h2", "http/1.1"] }) catch { return 1; };
    defer ts.deinit();
    quic := h3.Acceptor.fromFiles("cert.pem", "key.pem") catch { return 1; };
    defer quic.deinit();
    cfg : http.Config = .{ port = 443 };
    cfg.tls = ts;
    cfg.h3 = quic;                              // null (the default) = no HTTP/3
    srv, e := http.Server.init(cfg, handler);
    if e { return 1; }
    srv.run();
    0
}
```

- `Server.init` binds the UDP port of the same number as the TCP port, one
  socket with `SO_REUSEPORT` for each worker of the `.pinned` core of the
  caller (else one), and `run` serves each socket on its worker. A refused
  UDP bind is `HttpErr.Bind`. `Config.h3` with `unixPath` is `HttpErr.Config`.
  An `AF_INET6` socket sets `IPV6_V6ONLY` from `Config.ipv6Only`. A socket
  whose task does not start closes, and the kernel gives its datagrams to
  the other sockets. `Server.stop` ends HTTP/3 at once, while the TCP
  connections drain.
- A request whose head holds more than `readBufCap` bytes of names and
  values, or more than `maxHeaders` fields, gets a 431, and one whose body
  holds more than `maxBody` bytes (else `readBufCap`) gets a 413. Its handler
  does not run.
- The handler is that of the TCP port: a request has `version` `"HTTP/3"`,
  its fields in `headers` (names in lower case), and its whole body in
  `body`. The response gives its status, `contentType` (where the handler
  gave no `content-type` field), `content-length`, the fields of `h2Headers`
  and `extraHeaders`, and its body. The fields of the connection
  (`connection`, `keep-alive`, `proxy-connection`, `upgrade`) are left out.
  A `HEAD` request, a 204 and a 304 get no body. A response that the handler
  streams (`write`, or the producer of `stream`) goes out whole: the server
  gathers its body before it sends the head. The response is a 500 where
  its status is outside 200 to 599, where the handler gave a
  `content-length` or `transfer-encoding` field, where it sets `upgrade`, or
  where its producer gives a fault.
- On a worker of a `.pinned` core the loop of the worker watches the socket,
  and the handler runs inline on its reactor fiber. A handler that parks
  goes on as a fiber of the worker with the arena of its request, and the
  socket serves its other connections in that time. Off a `.pinned` core
  each handler runs as a task.
- A body that the request arena holds goes to the stream as a copy (one of
  at most 512 bytes in the stream itself). Other memory goes as it is: a
  handler that lends it sets `Response.hold`, whose `done` runs once the
  stream is freed (after the peer acknowledged the body, or when the stream
  or its connection ends first, as after a `STOP_SENDING` of the peer).
- A response that the stream cannot take (no memory) resets the stream with
  `H3_INTERNAL_ERROR`. A socket keeps up to 256 freed streams with their
  buffers for the next requests.
- Each TCP response carries `alt-svc: h3=":<port>"; ma=86400`, unless the
  handler gave an `alt-svc` field of its own.
- The QUIC context is TLS 1.3 only, with ALPN `h3`, and shares no session
  state with `Config.tls`. `Acceptor.fromFiles(cert, key, idleTimeoutMs)`
  and `fromPem` take an idle timeout (30 s by default, null for none).
  `acceptor.maxConns` bounds the connections of each socket (4096 by
  default, null for no bound).
- On Linux a socket takes its datagrams in batches of 16 with `recvmmsg` and
  `UDP_GRO`, at most 64 batches in one turn of the loop (the next batches
  wait for the next turn, after the other events of the loop), and sends the
  packets of each connection in batches with
  `sendmmsg` and `UDP_SEGMENT`. Where the kernel refuses `UDP_SEGMENT`, the
  socket sends each packet alone from then on. Elsewhere it uses `recvfrom`
  and `sendto`. Packets that a full socket refuses (`EAGAIN`, `ENOBUFS`)
  wait until the socket can take bytes. A QUIC timer less than 1 ms away
  (pacing) goes off on the next turn of the worker, and does not wait for
  the whole-millisecond timeout of the loop.
- The QUIC engine and its glue take their memory from the allocator of
  the acceptor (`context.allocator` of `fromPem`).
- End-to-end tests: `library/modules/std/http/h3.test.sx` (GET, HEAD, a 404,
  a streamed body, a body of 300 KB, a request that a parked handler does
  not hold up, the end of a response hold, the 500 of a framing field and
  of a status out of range, the 431 and the 413 of the limits, a
  `STOP_SENDING` of the client, `router.staticDir` with its 304, a `POST`
  body, and the `alt-svc` field of a TCP response).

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
  request headers (the proxy sets them, the server does not).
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
in-flight requests up to `shutdownTimeoutMs`, and returns. The caller calls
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
sx build --target aarch64-linux --self-contained --opt performance -o sx-app app.sx   # or x86_64-linux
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
- **TLS**: native TLS is vendored (AWS-LC on Linux and macOS, x86-64 and
  aarch64, mbedTLS elsewhere, compiled via `@import c`), so a build links the
  crypto with no per-target archive to ship. See *Native TLS (HTTPS)* above. A
  proxy can also terminate TLS.

### Observability

Install `Config.onEvent` to log faults (it's called on the worker or the task
of the connection with the event kind + slot + a status/detail. No format is
forced) and poll `Server.stats()` for counters — accepted/closed/active
connections, requests served, 4xx/5xx, timeouts, 503 sheds, bytes in/out. Watch the
rejected/timeout/5xx counters for abuse or saturation.

### Tuning knobs (`Config`)

| field | purpose |
|-------|---------|
| `port`, `backlog`, `maxConn` | listener + connection ceiling (excess → shed) |
| `readBufCap`, `maxBody` | hard raw ceiling / max decoded request body (→ 413) |
| `maxHeaders`, `maxHeaderLine` | header-count / line-size caps (→ 431) |
| `timeoutRequestMs`, `timeoutKeepaliveMs` | slow-client eviction |
| `requestCount` | requests per connection, then close |
| `handlerTimeoutMs` | per-request deadline (hard for a handler that parked on a worker loop, until a `resp.flush()` sent its head) |
| `shutdownTimeoutMs` | graceful-drain bound |
| `onEvent`, `onEventCtx` | observability hook |
| `h2MaxStreams`, `h2IdleTimeoutMs`, `h2WriteTimeoutMs` | HTTP/2 stream limit and timeouts |

`maxConn`, `maxBody`, `requestCount`, `timeoutRequestMs`,
`timeoutKeepaliveMs`, `handlerTimeoutMs`, `h2IdleTimeoutMs` and
`h2WriteTimeoutMs` are `?i64`. Null gives no limit. `maxConn`, `maxBody` and
`requestCount` default to null, and the timeouts to 5000
(`timeoutRequestMs`, `timeoutKeepaliveMs`), 30000 (`handlerTimeoutMs`,
`h2WriteTimeoutMs`) and 300000 (`h2IdleTimeoutMs`). `init` raises
`HttpErr.Config` for a value below 1, and takes a timeout above 2^40 ms
(about 34 years) as 2^40 ms. With no `maxConn`, a shard makes slots
as connections come, up to 2147483647, and a connection that gets no memory
for its slot is closed.

---

## Stability

Every feature below has test coverage (`library/modules/std/http/*.test.sx`) run on each build,
subprocess-isolated, on macOS and validated end-to-end on aarch64-Linux.

**Supported (stable API):**

- `Server.init` / `run` / `stop` / `close`. `Config`. `http.Handler`
  (`Closure(*Request, *Response) -> void`).
- HTTP/1.1 request parsing with the hardening guards (smuggling, overflow,
  resource caps), keep-alive + pipelining, handlers on a worker loop and on a
  task of each connection.
- Response: fixed body (`Content-Length`) and chunked streaming
  (`resp.stream`). Bounded negotiated br/gzip/deflate on HTTP/1.x. The `setStatus` /
  `setContentType` / `addHeader` / `disableCompression` helpers.
- Request bodies: `Content-Length` and inbound chunked decode, bounded by
  `maxBody`.
- Graceful shutdown (`stop`), the `Stats` counters + `onEvent` hook, and the
  per-request handler timeout (hard for a handler that parked on a worker
  loop).
- `http.Router`: method+path routing on a tree of path segments, path
  params, query/urlencoded-form parsing, middleware (`use`, `group`,
  `http.compress`), text and JSON response helpers (over `std/json`), a
  static directory from memory (`staticDir`), and routes to a borrowed
  handler (`handle`).
- WebSocket (`std/http/websocket.sx`): the server upgrade inside a route
  handler and the ws:// / wss:// client, text and binary messages. Protocol
  switches in general go through `Response.upgrade`, and a protocol that
  stays on the worker loop through `Upgrade.resident`.
- Underlying `std/socket`, `std/event`, `std/thread`, `std/mem` — the stable
  subset this server stands on. Per-OS-correct on macOS + Linux.

**Stable subset (cont.):**

- **Native TLS (HTTPS)** — `Config.tls` over vendored AWS-LC or mbedTLS
  (TLS 1.2 + 1.3), with ALPN, SNI / multi-cert, and client-cert auth (mTLS).
  See *Native TLS (HTTPS)* above. An explicit min-version pin is future work.
- **Blocking HTTP/1.1 client** (`http.Client`) — sessions
  (`open`/`openAddr`/`sendOn`/`recvOn`/`closeConn` under `ClientOpts`):
  resolver or `Addr` dialing (unix included), connect + per-op I/O
  timeouts, HTTPS through the `TlsDialer` seam
  (`tls.Client` — `Client.init(.system)` verifies the chain
  and the hostname against the authorities the platform trusts: the
  Security framework on iOS and macOS, the distribution's CA bundle on
  Linux, the system store on Android and Windows, and `tls.Err.Store` on
  any other target. `Client.init(.ca{pem})` and `Client.init(.caFile{path})` verify
  against an explicit trust anchor and the hostname, and the loudly-named
  `Client.init(.insecure)` verifies nothing. The client takes TLS 1.3
  session tickets), chunked transfer decoding
  plus bounded transparent gzip/deflate content decoding, and truncated
  responses surfaced as errors — never a padded body. A `ClientRequest` (method, path, host, extraHeaders, body)
  is what `send`/`sendOn`/`request` write. Each `ClientResponse` holds its
  bytes in storage from the `context.allocator` current at the read, until
  its `deinit`. `ClientOpts.maxResponseBytes` bounds them.
  `recvStreamOn` and `fetchStream` give a `ClientStream` that reads the body
  in parts, and `std/http/sse.sx` is a Server-Sent Events client on it.
  `ClientOpts.acceptCompression=false` retains the coded representation
  instead.
  `Client.fetch(method, url, extraHeaders, body, …)` adds URL parsing,
  caller header lines on every hop (validated, `Authorization` and
  `Cookie` go only to the first URL's origin) and redirect following
  (301/302/303 → GET, 307/308 preserve, capped by
  `ClientOpts.maxRedirects`. Https targets require a configured dialer).
  `ClientPool` adds single-threaded keep-alive reuse with a one-shot
  fresh-dial retry for the stale-keep-alive race.
- **Blocking HTTP/2 client** (`http.H2Conn`) — one TLS connection to one
  origin that agreed on `h2` through ALPN (`tls.Client.init(trust,
  .{ alpn = .["h2"] })` offers it, and `TlsConn.alpn()` answers what the handshake
  agreed on), carrying one request at a time: HPACK heads with Huffman
  strings and the dynamic table, CONTINUATION, padding, SETTINGS and PING
  answered, flow control in both directions, and `H2Err.Closed` for a
  request a GOAWAY or REFUSED_STREAM left out, which can go again on a new
  connection. Every DATA frame it reads counts against the connection's
  window, which it hands back once half is used. End-to-end tests:
  `library/modules/std/http/h2.test.sx`.

**Not covered:**

- **Timeout of a handler that does not park** — cooperative only. No hard
  preemption.
- **multipart/form-data** — out of scope in `http.Router` (urlencoded only).
- **Long-running fuzz / load / stress harnesses** — a bounded fuzz *smoke* runs
  in the corpus. Exhaustive fuzzing and load testing belong in CI (see
  `tests/`), not the per-build suite.

Treat anything not listed under "Supported" as subject to change.
