# `std/grpc` — a gRPC client on HTTP/2

`std/grpc.sx` is a gRPC client, written in sx on `http.H2Conn`. A channel
connects to one server, and makes unary calls, calls that stream in one
direction and calls that stream in both directions. The client of a service,
which `proto.emit` writes (docs/proto.md), makes its calls through a channel.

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
  4 MiB where it is not set. A larger one raises `ResourceExhausted`.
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
reader := context.io.async(||_{ pc } -> (i64, !grpc.Error) {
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

## Calls on fibers

With the default `io.CBlocking`, a call blocks its thread while it waits for
the server. Under a `sched.Scheduler`, a call that waits parks its fiber, and
the other fibers of the scheduler run. A program runs the loop on one thread:

1. Make a `sched.Scheduler`, and push it as `context.io`.
2. Start each fiber that makes calls with `spawn`. A fiber gets the context
   of its `spawn`, so its calls wait through the scheduler.
3. Call `run`. It runs the fibers, and waits on the loop of the scheduler
   until a socket is ready or a timer is due. It gives back when each fiber
   is done.

```sx
@import "modules/std.sx";
@import "modules/std/sched.sx";
@import "modules/std/grpc.sx";
route :: @import "gen/route.pb.sx";

main :: () {
    s := sched.Scheduler.init();
    defer s.deinit();
    push .{ io = s } {
        call :: (latitude: i32) {
            ch := grpc.dial("localhost:50051") catch { return; };
            defer ch.close();
            guide := route.RouteGuideClient{ channel = *ch };
            push .{ grpcDeadline = grpc.within(300) } {
                feature := guide.getFeature(.{ latitude = latitude, longitude = -746188906 }) catch { return; };
                print("{}\n", feature.name);
            }
        }
        s.spawn(|| { call(409146138); });
        s.spawn(|| { call(410248224); });
        s.run();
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
writes the rest itself. With no scheduler, a call reads frames until its own
stream has what it waits for. A fiber handler of `http.Server` with
`Config.fibers` runs under the scheduler of its runner, so its calls park it,
and the loop of the server wakes it.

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

A cancel of the task of a call (`io.cancel`) makes the next wait of the call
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
`grpc-message`, `grpc-message-type`, `grpc-encoding` or `grpc-timeout`. Where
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

`bash tests/grpc_interop.sh` builds a grpc-go server, starts it over
cleartext HTTP/2 and over TLS, and runs `tests/grpc-interop/client.sx`
against both: unary calls, calls that stream from the server, calls that
stream from the client and calls that stream both ways, with their statuses,
deadlines and metadata. Calls run side by side on the fibers of a scheduler,
and a call in two directions runs with a reader task. It needs `go`, `protoc`
and `openssl`.
