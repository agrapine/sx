# `std/grpc` — gRPC on HTTP/2

`std/grpc.sx` is a gRPC client and a gRPC server, written in sx. A channel
connects to one server on `http.H2Conn`, and makes unary calls, calls that
stream in one direction and calls that stream in both directions. The
client of a service, which `proto.emit` writes (docs/proto.md), makes its
calls through a channel. A `grpc.Server` serves the methods of services on
`http.Server`, each call on a fiber of its own (see "Servers").

```sx
@import "modules/std.sx";
@import "modules/std/grpc.sx";
route :: @import "gen/route.pb.sx";

main :: () -> ! {
    ch := try grpc.dial("localhost:50051");
    defer ch.close();
    guide := route.RouteGuideClient{ channel = *ch };

    feature := try guide.getFeature(.{ latitude = 409146138, longitude = -746188906 });

    features := try guide.listFeatures(.{ lo = .{ latitude = 400000000 }, hi = .{ latitude = 420000000 } });
    while f := try features.recv() { print("{}\n", f.name); }

    trip := try guide.recordRoute();
    for p in points { try trip.send(p); }
    summary := try trip.finish();
}
```

## Channels

`grpc.dial(target, options)` gives a `grpc.Channel` to the server at
`target`: `host:port`, or `[address]:port` for an IPv6 address. A target with
no port has port 443. A target that names no host, or no port that is a
number, raises `InvalidArgument`.

- The channel connects at its first call. A call after one that broke the
  connection, or after the server sent GOAWAY, opens a new connection.
- With `options.tls`, a connection is TLS, and the dialer must offer `h2`
  through ALPN. Without it, a connection is cleartext HTTP/2 by prior
  knowledge: it sends the preface of HTTP/2 as its first bytes, and each
  request has the scheme `http`.
- `options.tlsHost` is the name that the TLS dial checks the certificate
  against, where it is not the host of the target. `options.authority` is the
  `:authority` of each call, where it is not the target.
- `options.connectTimeoutMs` bounds each connect, the TCP connect and the TLS
  handshake together: 20 s by default, and no bound where it is null. The
  deadline of a call can make the bound shorter.
- `options.maxMessageBytes` is the largest message that a call takes in,
  4 MiB where it is not set. A larger one raises `ResourceExhausted`. For
  compressed messages, the bound applies to the decompressed payload.
- `options.encoding` sets the outgoing message encoding (`.identity` by
  default, or `.gzip`). Every request sends `grpc-accept-encoding: gzip`, and
  the channel decompresses a response with `grpc-encoding: gzip`.
- `options.keepaliveIntervalMs` enables HTTP/2 keepalive PINGs when set.
  The connection sends a `PING` after that many milliseconds with no inbound
  traffic, and closes if no `PING ACK` arrives within
  `options.keepaliveTimeoutMs` (20 s by default).
- `options.intercept` is one function around each unary and streaming call
  (see "Client interceptors").
- The buffers of the channel and its connection come from the
  `context.allocator` that is in force at `dial`. `close` gives them back.

A channel carries many calls at one time, each on a stream of its own on one
connection, and is used by one thread at a time. Its socket does not block.
Each wait goes through `context.io`, so a call waits as the `Io` of its
context does (see "Calls on fibers"). A caller that leaves a `Recv` or a
`Stream` before its end calls its `close`, which resets its stream and ends
the call.

## Calls

- `Channel.unary(Out, path, *req)` sends `req` and gives the message of the
  response.
- `Channel.serverStream(Out, path, *req)` sends `req` and gives a
  `grpc.Recv(Out)`. Each `recv` gives the next message of the response, and
  null where the response ended with the status OK. A `recv` after the end
  gives null.
- `Channel.clientStream(Out, In, path)` gives a `grpc.Stream(Out, In)`. Each
  `send` sends a message, and `finish` ends the request and gives the message
  of the response. Where the server ends the call before the end of the
  request, the messages sent after its end go nowhere, and `finish` raises
  the status.
- `Channel.bidiStream(Out, In, path)` gives a `grpc.Stream(Out, In)` whose
  `send` and `recv` run at one time: `recv` on a reader task, and `send` on
  the fiber of the call. `closeSend` ends the request. `recv` gives null where
  the response ended with the status OK.

`recv` joins DATA frames until a message is whole, and parks while the
response holds no whole message. `send` parks while the window of the stream
or of the connection is empty. A message that fits in one frame is encoded
into the output buffer of the connection, and a larger one is encoded apart
and cut into frames.

```sx
chat := try guide.routeChat();
defer chat.close();
pc := *chat;
reader := io.async(||_{ pc } -> (i64, !grpc.Error) {
    n := 0;
    while note := try pc.recv() { n += 1; }
    n
});
for note in notes { try chat.send(note); }
try chat.closeSend();
received := try reader.await();
```

`path` is `/package.Service/Method`. The client that `proto.emit` writes
gives each path and each type.

A message that a call receives is one copy of its bytes, from the
`context.allocator` that is in force where the call reads it. Its strings and
its bytes are views into that copy, and its repeated fields come from the
same allocator. An arena that a caller pushes around a call gives all of it
back at once.

### Client interceptors

`options.intercept` is one function around each client call, unary or
streaming:

```sx
auth :: (info: *grpc.ClientInfo, next: grpc.Next) -> !grpc.Error {
    push .{ grpcOutgoing = .[.{ name = "authorization", value = token }] } {
        try next();
    }
}
```

`info.path` is the path of the call, `info.kind` its `grpc.Kind` (`.unary`,
`.serverStream`, `.clientStream` or `.bidiStream`), `info.authority` the
channel authority, `info.deadline` the deadline in force, and `info.incoming`
the response metadata pointer in force (or null). `next()` runs the unary call
or opens the stream, and raises what the call raises. An interceptor can push
`grpcOutgoing`, `grpcDeadline` or `grpcIncoming` around `next()`, raise without
calling `next()` to reject the call before it opens a stream, or transform an
error raised by `next()`.

## Calls on fibers

With the default `io.threaded`, a call blocks its thread while it waits for
the server. Under an `io.Evented`, a call that waits parks its fiber, and the
other fibers of its thread run:

1. Make an `io.Evented`, call `setup`, and push it as `context.io`. `setup`
   makes the calling code the first fiber.
2. Start each task that makes calls with `io.async`, or as a task of an
   `io.Group`. A task gets the context of its start, so its calls wait
   through the `io.Evented`.
3. Await the tasks, then call `deinit`.

```sx
@import "modules/std.sx";
@import "modules/std/grpc.sx";
route :: @import "gen/route.pb.sx";

main :: () {
    ev : io.Evented = .{ threadLimit = 0 };
    ev.setup() catch { return; };
    defer ev.deinit();
    push .{ io = *ev } {
        call :: (latitude: i32) {
            ch := grpc.dial("localhost:50051") catch { return; };
            defer ch.close();
            guide := route.RouteGuideClient{ channel = *ch };
            push .{ grpcDeadline = grpc.within(300) } {
                feature := guide.getFeature(.{ latitude = latitude, longitude = -746188906 }) catch { return; };
                print("{}\n", feature.name);
            }
        }
        g : io.Group = .{};
        g.async(|| { call(409146138); });
        g.async(|| { call(410248224); });
        g.await() catch {};
    }
}
```

The two fibers make their calls at the same time, on one thread and one
loop. Fibers that make calls on one channel at the same time share its
connection. One fiber at a time reads the frames of the connection, and wakes
the call that each frame belongs to. While it waits for the socket, it also
writes the queued frames that no call writes. One fiber at a time writes the
frames that the calls queued, and another fiber reads frames while it writes.
A call whose frames wait behind them parks until that fiber stops, and then
writes the rest itself. A handler of `http.Server` runs under the
`context.io` of the server, so its calls park it.

## Servers

A `grpc.Server` serves services over HTTP/2, cleartext or TLS. For each
service of a `.proto`, `proto.emit` writes a contract and a register
function. An impl of the contract serves the methods of the service, and
the register function adds it to a server.

```sx
@import "modules/std.sx";
@import "modules/std/grpc.sx";
route :: @import "gen/route.pb.sx";

Guide :: struct { features: []route.Feature; }

impl route.RouteGuide for Guide {
    getFeature :: (self: *Guide, req: route.Point) -> (route.Feature, !grpc.Error) {
        for f in self.features {
            if f.location?!.latitude == req.latitude { return f; }
        }
        raise grpc.Error.NotFound{"no feature there"};
    }

    listFeatures :: (self: *Guide, req: route.Rectangle, responses: grpc.Send(route.Feature)) -> !grpc.Error {
        for f in self.features { try responses.send(f); }
    }

    recordRoute :: (self: *Guide, requests: grpc.Recv(route.Point)) -> (route.RouteSummary, !grpc.Error) {
        n := 0;
        while p := try requests.recv() { n += 1; }
        route.RouteSummary{ pointCount = n as i32 }
    }
}

main :: () -> ! {
    guide := Guide{ features = load() };
    ev : io.Evented = .{ threadLimit = 0 };
    try ev.setup();
    defer ev.deinit();
    push .{ io = *ev } {
        server := try grpc.Server.init(.{ port = 50051, intercept = logging });
        defer server.close();
        route.registerRouteGuide(*server, *guide);
        server.run();
    }
}
```

`run` needs a `context.io` whose `async` tasks stay on the calling thread:
`io.Evented` in `.pinned`, its default mode.

- `grpc.Server.init(options)` listens on `options.port`, and on
  `options.bindAddr` where it is not "". A port of 0 takes a port that the
  kernel chooses, which `port()` gives. A port that the server cannot
  listen on raises `Unavailable`.
- With `port = null`, the server listens on no port, and `port()` gives
  null. An `http.Server` hands it its calls: the server is a handler of
  `http.Server` (`http.Server.init(cfg, *server)`), and a route calls
  `server.serve(req, resp)`. `server.mount(*router)` routes a `POST` to
  `/package.Service/:method` of each service of the server on the
  `http.Router` `router`. Mount the server after the register calls of its
  services. The router borrows the server, which must outlive it. The config
  of that `http.Server` gives the
  listener, the TLS, the stream limit and the keepalive. Without
  `streamRequestBody` in that config, a call starts once its request ended,
  and each message of the request is a view of the request body.
- With `options.tls`, each connection is TLS. The acceptor must offer `h2`
  through ALPN, and must outlive the server. Without it, each connection is
  cleartext HTTP/2 by prior knowledge.
- `add(path, kind, run)` serves each call to `path` with the closure `run`.
  The register function calls it once for each method of the service. Its
  closure decodes the request, calls the method of the impl, and encodes
  the response.
- `run` serves calls until `stop`. `stop` makes `run` give back once the
  calls that are open end, or after 5 s, when it closes the calls that
  remain. Another thread, or a handler, can call it. `close` closes the
  server after `run`.
- `options.maxMessageBytes` is the largest message that a call takes in,
  4 MiB where it is not set. A larger one ends the call with
  `ResourceExhausted`. For compressed requests, the bound applies to the
  decompressed payload.
- `options.encoding` sets the default outgoing response encoding (`.identity`
  by default, or `.gzip` when the client advertises `gzip` in
  `grpc-accept-encoding`). A handler can select the response encoding before
  sending its first message with `grpc.setEncoding`. The head of the
  response holds `grpc-encoding: gzip` only where a message follows it. The
  server decompresses a request with `grpc-encoding: gzip`. An unsupported
  `grpc-encoding` ends the call with `Unimplemented` and
  `grpc-accept-encoding: gzip`.
- `options.keepaliveIntervalMs` enables HTTP/2 keepalive PINGs when set.
  A connection sends a `PING` after that many milliseconds with no inbound
  traffic, and closes if no `PING ACK` arrives within
  `options.keepaliveTimeoutMs` (20 s by default).
- `options.maxStreams` is the number of calls that one
  connection can have open at one time, 100 where it is not set.
- The buffers of the server and its methods come from the
  `context.allocator` that is in force at `init`. Each call runs with an
  arena of its own as `context.allocator`. The arena is given back when the
  call ends, with the messages of the call.
- A call to a path that the server has no method for ends with
  `Unimplemented`, and so does a call of a method that the impl leaves out.

### The contract

The contract of a service has a method for each method of the service. A
handler takes the request, a `grpc.Recv` of the requests, a `grpc.Send` of
the responses, or both of the last two:

| method | handler |
|---|---|
| unary | `(self, req: In) -> (Out, !grpc.Error)` |
| streams from the server | `(self, req: In, responses: grpc.Send(Out)) -> !grpc.Error` |
| streams from the client | `(self, requests: grpc.Recv(In)) -> (Out, !grpc.Error)` |
| streams both ways | `(self, requests: grpc.Recv(In), responses: grpc.Send(Out)) -> !grpc.Error` |

`requests.recv()` gives the next message of the request, and null at its
end. It parks the fiber of the call while no whole message came.
`responses.send(m)` sends a message, after the head of the response where
it is the first. It parks the fiber while the window of the stream or of
the connection is empty. A message of the request is one copy from the
`context.allocator` of the call, and its strings are views into that copy.

The arena of the call holds each message until the call ends. A handler of
a long stream pushes an arena of its own around each message, and resets it
after the message, so that the memory of the call does not grow with its
messages:

```sx
routeChat :: (self: *Guide, requests: grpc.Recv(route.RouteNote), responses: grpc.Send(route.RouteNote)) -> !grpc.Error {
    scratch := mem.Arena.init(4096);
    defer scratch.deinit();
    while true {
        push .{ allocator = scratch } {
            note := (try requests.recv()) ?? { break; };
            try responses.send(note);
        }
        scratch.reset();
    }
}
```

Each method of the contract has a default body that raises `Unimplemented`,
so an impl holds only the methods that it serves. The contract is a
`constraint`, and the register function takes a pointer to the impl, whose
methods it calls directly. Where `proto.refresh` asks for
`service = .interface`, the contract is an `interface`, and the register
function takes a value of it (`xx *guide`), whose methods it calls through
the interface. The impl must outlive the server in both forms.

### The status of a call

- A handler that returns ends the call with `grpc-status 0` in the
  trailers.
- A handler that raises a member of `grpc.Error` ends the call with the
  code of the member as `grpc-status`, and its payload as `grpc-message`,
  with each byte outside `' '` to `'~'`, and each `%`, as `%XX`.
- Where the response holds no message, the status goes in the head of the
  response, which ends the stream: the call is one HEADERS frame.
- A RST_STREAM from the caller makes the next `recv` or `send` of the
  handler raise `Cancelled`, and so does each wait through `context.io`.
  The server sends nothing more on the stream.
- The deadline of the caller makes a `recv` or a `send` at or after it
  raise `DeadlineExceeded`, and a `recv` or a `send` that parks wakes at
  the deadline to raise it. A handler that does not `recv` or `send` sees
  the deadline in `context.grpcDeadline`.

### The context of a handler

Before a handler runs, the server pushes the deadline of the caller, from
its `grpc-timeout`, as `grpcDeadline`, and the metadata of the caller as
`grpcIncoming`: a `grpc.Metadata` that borrows the fields of the request.
`header(name)` reads them in the request, with no copy, except for a `-bin`
name. The first `fields()` copies them into `headers` once. The tasks of a
call can read the metadata at the same time. A `grpc-timeout` whose moment lies past `i64.max` nanoseconds
of `time.monoNs` gives no deadline. A call that the handler makes ends by
the same deadline. The server does not push `grpcOutgoing`, so a call that
the handler makes does not send the metadata of the caller on. A call that
the handler makes adds the metadata of its response to the same
`Metadata`, after the fields of the caller, unless the handler pushes a
`grpcIncoming` of its own around it.

```sx
getFeature :: (self: *Guide, req: route.Point) -> (route.Feature, !grpc.Error) {
    token := context.grpcIncoming?!.header("authorization") ?? {
        raise grpc.Error.Unauthenticated{"no token"};
    };
    stock := try self.stock.check(.{ id = req.latitude });   // ends by the deadline of the caller
    …
}
```

### Headers and trailers

`grpc.header(name, value)` adds a field to the head of the response of the
call, and `grpc.trailer(name, value)` adds one to the block that ends it.
The value of a name that ends in `-bin` is bytes, which go as base64. The
head goes with the first message of the response. A header added after it
goes nowhere. Where the response holds no message, the headers and the
trailers go in its one head, with the status.

```sx
grpc.header("x-served-by", "atlas");
grpc.trailer("x-cost", "3");
```

### Interceptors

`options.intercept` is one function around each call, unary or streaming:

```sx
logging :: (info: *grpc.Info, next: grpc.Next) -> !grpc.Error {
    start := time.monoNs();
    next() catch |e| {
        log.warn("{} {}: {}", info.path, info.kind, e);
        raise e;
    };
    log.info("{} in {} us", info.path, (time.monoNs() - start) / 1000);
}
```

`info.path` is the path of the call, `info.kind` its `grpc.Kind`
(`.unary`, `.serverStream`, `.clientStream` or `.bidiStream`),
`info.deadline` the deadline of the caller, and `info.incoming` its
metadata. `next()` runs the handler, and raises what the handler raises.
The interceptor ends the call with what it gives: it can raise without a
call of `next`, so that the handler does not run, or raise another member
than the handler. The interceptor runs in the context of the handler, with
`grpcDeadline` and `grpcIncoming` pushed.

### One loop on each core

A `grpc.Server` is one `http.Server`: one loop on one thread, which runs
each call on a fiber of its own. A program serves on each core with one
server on each of its threads, each with `reusePort`, so that the kernel
shares the connections of the port between them:

```sx
serve :: (arg: *void) -> *void @abi(.c) {
    guide : *Guide = arg;
    ev : io.Evented = .{ threadLimit = 0 };
    ev.setup() catch { return null; };
    defer ev.deinit();
    push .{ io = *ev } {
        server := grpc.Server.init(.{ port = 50051, reusePort = true }) catch { return null; };
        route.registerRouteGuide(*server, guide);
        server.run();
        server.close();
    }
    null
}

main :: () {
    guide := Guide{ features = load() };
    threads : [8]thread.Thread = ---;
    for i in 0..8 { threads[i] = thread.Thread.spawn(serve, *guide) catch { return; }; }
    for *t in threads { t.join(); }
}
```

Each loop runs its calls one at a time on its own thread: a call runs until
it parks, and no other call of that loop runs while it computes. The loops
run at the same time. An impl that every loop calls is called from several
threads at one time, so it holds to these rules:

- Its fields are read-only while the servers run, or each field that a
  method changes is an atomic, or is behind a `thread.Mutex`.
- A method does not hold a mutex while it parks: in a `recv`, a `send`, a
  call, or a wait through `context.io`. Another call of the same loop can
  wait for the mutex, and that loop cannot run the call that holds it.
- What a call allocates comes from the `context.allocator` of the call. A
  value that outlives the call comes from an allocator that each thread can
  use.

## Status

A status other than OK raises the member of `grpc.Error` for its code. The
payload of the member is the status message.

| code | member | code | member |
|---:|---|---:|---|
| 1 | `Cancelled` | 9 | `FailedPrecondition` |
| 2 | `Unknown` | 10 | `Aborted` |
| 3 | `InvalidArgument` | 11 | `OutOfRange` |
| 4 | `DeadlineExceeded` | 12 | `Unimplemented` |
| 5 | `NotFound` | 13 | `Internal` |
| 6 | `AlreadyExists` | 14 | `Unavailable` |
| 7 | `PermissionDenied` | 15 | `DataLoss` |
| 8 | `ResourceExhausted` | 16 | `Unauthenticated` |

```sx
feature := guide.getFeature(point) catch |e| match e {
    case .NotFound: |message| { print("none: {}\n", message); return; }
    else: return;
};
```

- The client reads the status from the HEADERS frame that ends the stream:
  the trailers, or the head of a response that has no body. A call that fails
  before any response and a call that fails after one give the same member.
- The message is the `grpc-message` of that frame, with its percent escapes
  decoded.
- A response whose HTTP status is not 200, and that holds no `grpc-status`,
  gives the code that the HTTP status maps to: 400 is `Internal`, 401
  `Unauthenticated`, 403 `PermissionDenied`, 404 `Unimplemented`, 429, 502,
  503 and 504 `Unavailable`, and any other status `Unknown`.
- A head with the status 200 and no content type, or a content type that is
  not `application/grpc`, gives `Unknown`. A stream that ends with no status
  gives `Internal`.
- A connection that fails gives `Unavailable`. A stream that the server
  resets gives `Cancelled` for the HTTP/2 code CANCEL, `ResourceExhausted`
  for ENHANCE_YOUR_CALM, `PermissionDenied` for INADEQUATE_SECURITY, and
  `Internal` for any other code. A message that does not decode, or a unary
  response with no message or with more than one, gives `Internal`.

## The context

The implicit context holds three fields for calls. A `push` of one of them
keeps the other two.

- `grpcDeadline: ?i64` is the moment on the monotonic clock, in the
  nanoseconds of `time.monoNs`, by which each call must be done.
- `grpcOutgoing: []grpc.Header` is the metadata that each call sends.
- `grpcIncoming: ?*grpc.Metadata` is where each call puts the metadata of its
  response.

### Deadlines

`grpc.within(ms)` gives the moment `ms` milliseconds from now, or the
deadline in force where that comes sooner.

```sx
push .{ grpcDeadline = grpc.within(300) } {
    feature := try guide.getFeature(point);
}
```

A call with a deadline sends the time it has left as `grpc-timeout`. It
bounds each read and each write on the socket by the time left. A call that
parks while another call reads has a timer at its deadline. A call that is
not done at its deadline raises `DeadlineExceeded`, and resets its stream. A
write that the deadline ends leaves the rest of the queued frames on the
connection: the fiber that reads frames writes them as the socket takes them,
or the next write on the connection writes them first. The connection carries
the other calls. A call whose deadline passes before its stream opens, its
connect included, raises `DeadlineExceeded` and sends nothing.

A cancel of the task of a call (`Future.cancel` or `Group.cancel`) makes the next wait of the call
raise. The call queues RST_STREAM without a wait, and raises `Cancelled`. The
connection carries the calls after it.

### Metadata

A call sends the fields of `grpcOutgoing` after its own. A name is
lowercase. The value of a name that ends in `-bin` is bytes, which the call
sends as base64.

```sx
push .{ grpcOutgoing = .[.{ name = "authorization", value = token }] } {
    feature := try guide.getFeature(point);
}
```

To read the headers and the trailers of a response, a caller pushes
`grpcIncoming` with a `grpc.Metadata`. The call adds each header field of
the response to `headers`, and each trailer field to `trailers`. Their names
and values come from the allocator of the list, the `context.allocator` in
force where the `Metadata` is made, and `deinit` gives them back. The value
of a `-bin` field is decoded from base64. Neither list holds a field that HTTP/2 or gRPC keeps for
itself: a pseudo-header, `content-type`, `user-agent`, `te`, `grpc-status`,
`grpc-message`, `grpc-message-type`, `grpc-encoding`, `grpc-accept-encoding`
or `grpc-timeout`. Where
the response has no body, its one block of fields is the trailers.

```sx
incoming : grpc.Metadata = .{};
push .{ grpcIncoming = *incoming } {
    feature := try guide.getFeature(point);
}
served := incoming.header("x-served-by");
cost := incoming.trailer("x-cost");
```

A stream puts its headers in the `Metadata` when the head of its response
comes, and its trailers when the response ends.

## The interop run

`bash tests/grpc_interop.sh` runs three pairs of a client and a server, each
over cleartext HTTP/2 and over TLS:

1. `tests/grpc-interop/client.sx` against a grpc-go server.
2. `tests/grpc-interop/client.sx` against `tests/grpc-interop/server.sx`, an
   sx server that serves the impl that the register function adds.
3. The grpc-go client of `tests/grpc-interop/goclient` against the sx
   server.

Each pair makes unary calls, calls that stream from the server, calls that
stream from the client and calls that stream both ways, with their statuses,
deadlines, metadata and gzip compression. A call of the method that the impl of the sx server
leaves out ends with `Unimplemented`. In the first two pairs, calls run side
by side on the fibers of an `io.Evented`, and a call in two directions runs with
a reader task. It needs `go`, `protoc` and `openssl`.
