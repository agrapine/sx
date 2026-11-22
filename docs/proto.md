# `std/proto` — messages of sx from `.proto` files

`std/proto.sx` holds the protobuf runtime and the tools that write messages
for it, all in sx, with no protoc:

- `proto.schema` reads proto3 files into a descriptor model.
- `proto.emit` writes a module of sx from the model: a struct and an
  `impl proto.Message` for each message, an enum for each enum, and for each
  service a client, which makes its calls through `std/grpc.sx`
  (docs/grpc.md), a contract and a register function, which serve it on a
  `grpc.Server`.
- `proto.refresh` keeps such a module current with its `.proto` in a build.
- `proto.Writer`, `proto.Reader`, `proto.encode` and `proto.decode` are the
  runtime that each emitted message calls.

```sx
@import "modules/std.sx";
route :: @import "gen/route.pb.sx";

inline if @run proto.refresh("api/route.proto", "gen/route.pb.sx") {
    @error("route.pb.sx was behind: build again");
}

main :: () -> ! {
    f := route.Feature{ name = "park" };
    bytes := proto.encode(*f);
    back := try proto.decode(route.Feature, bytes);
}
```

## `proto.refresh`

`proto.refresh(proto, module, settings)` reads the `.proto` at `proto` and
the files that it imports, and compares the module that `proto.emit` writes
from them with the file at `module`. Where the two are not the same, it
writes the file and answers `true`. Else it answers `false`.

- It runs at compile time: it opens its files from
  `@buildOptions().mainDir`, which a program cannot read at run time.
- Both paths are relative to the file that holds the call, whatever
  directory `sx` runs in. The call names that file through `@caller`.
- A build that finds the module behind writes it and stops at the `@error`
  of the `inline if`. The next build reads the new module and goes on. The
  module must be there before the first build: an empty file is enough.
- A `.proto` that is not there, or one that the parser refuses, stops the
  build with the path, or with the file and the line of the problem.
- `settings` is a `proto.Settings`. Its fields are `maps`, `.pairs` (the
  default) or `.hashMap`, and `service`, `.constraint` (the default) or
  `.interface`: the form of the contract of each service.

## The parser

`proto.schema.parse(path, roots)` reads a proto3 file into a `Set`: the file
and each file that it imports, at any depth, with `files[0]` the file at
`path`. `proto.schema.parseText(path, text, roots)` reads `text` as the file
at `path`.

- It reads messages, nested messages, enums, `oneof`, `map`, `repeated`,
  `optional`, services and their streaming methods, options, `reserved`,
  `extend`, imports (with `public` and `weak`) and packages.
- An import is read from the directory of the file that holds it, else from
  each of `roots` in turn. `proto.refresh` gives the directory of the file
  that holds its call as the root.
- Each type name is resolved by the scope rules of protobuf, to a
  `proto.schema.Ref`: the index of a file in the set, and the index of a
  message or an enum in that file. The first part of a name is looked for
  from the scope of the name outward, and the rest of the name only in the
  nearest package, message, enum or service that the first part names.
- The search sees only the declarations of the file of the name and of the
  files that it imports, directly or through `import public`. It sees a
  package where one of these files has that package or a package in it. It
  passes over the declarations of each other file of the set. Where it finds
  nothing, and the name names a type of a file that the file does not
  import, the error names that file.
- A file with no `syntax = "proto3";` is proto2 and is refused, as is an
  edition, a `required` field, a group, an extension range and a default
  value.
- A problem raises `proto.schema.Error.Invalid`. Its `Problem` holds the
  file, the line and the message, and `text()` gives `file:line: message`.
  A path that `parse` cannot read raises `Missing`.

The model holds no sx. A field holds its name, its number, its `Cardinality`
(`singular`, `optional`, `repeated`, or `map` with the key type), its value
type and the type as the `.proto` writes it, its oneof and its `packed`
option. A file lists each message and each enum that it declares, nested
ones too, and each points to the message that holds it.

## The module

The module starts with one comment line, which names the `.proto` and its
package, and `@import "modules/std.sx";`, and `@import "modules/std/grpc.sx";`
where the `.proto` has a service. Then for each message of the `.proto` the
module holds a struct and its `impl proto.Message`, and for each enum an enum.
A message or an enum of an imported file is in the module where a message of
the `.proto`, or a method of one of its services, holds it. Last, for each
service, the module holds a client, a contract and a register function.

```sx
Point :: struct {
    latitude: i32;
    longitude: i32;
    unknown: List(u8);
}

impl proto.Message for Point {
    size :: (self: *Point) -> i64 {
        n := self.unknown.len;
        if self.latitude != 0 { n += 1 + proto.int32Size(self.latitude); }
        if self.longitude != 0 { n += 1 + proto.int32Size(self.longitude); }
        n
    }

    encode :: (self: *Point, w: *proto.Writer) {
        w.raw(self.unknown.items);
        if self.longitude != 0 {
            w.int32(self.longitude);
            w.tag(2, .varint);
        }
        if self.latitude != 0 {
            w.int32(self.latitude);
            w.tag(1, .varint);
        }
    }

    decode :: (self: *Point, r: *proto.Reader) -> !proto.Error {
        while r.more() {
            t := try r.tag();
            match t {
                case 0x08: self.latitude = try r.int32();
                case 0x10: self.longitude = try r.int32();
                else: try r.keep(t, *self.unknown);
            }
        }
    }
}
```

- `decode` matches on the whole tag: the field number and the wire type. A
  field that comes with another wire type than its own goes to `unknown`, as
  a field that the struct has no name for does. A repeated field of numbers
  matches its packed tag and its tag of one value.
- `unknown` holds the bytes of each such field, tag and value, in the order
  that they came. `encode` writes them after the fields that the struct
  knows.
- The `Writer` fills its buffer from the end, so `encode` writes the fields
  from the last number to the first, and the bytes hold them from the first
  number to the last.
- A field of one value with no `optional` is written where it is not zero.
  A float or a double is zero where its bits are zero, so `-0.0` is written.
  A field with `optional`, a field of a oneof, and a key and a value of a map
  are written whatever their value.
- A second message field of one number on the wire merges into the first.
  Values of a repeated field are added to the values that the field holds.
- Strings and bytes are views into the bytes that `decode` reads. A
  repeated field, a map and a message that holds itself take their memory
  from `context.allocator`.

## Clients

The client of a service is a struct on a `grpc.Channel`, with a method for
each method of the service.

```sx
RouteGuideClient :: struct {
    channel: *grpc.Channel;

    getFeature :: (self: *RouteGuideClient, req: Point) -> (Feature, !grpc.Error) {
        self.channel.unary(Feature, "/route.RouteGuide/GetFeature", *req)
    }

    listFeatures :: (self: *RouteGuideClient, req: Rectangle) -> (grpc.Recv(Feature), !grpc.Error) {
        self.channel.serverStream(Feature, "/route.RouteGuide/ListFeatures", *req)
    }

    recordRoute :: (self: *RouteGuideClient) -> (grpc.Stream(Point, RouteSummary), !grpc.Error) {
        self.channel.clientStream(Point, RouteSummary, "/route.RouteGuide/RecordRoute")
    }

    routeChat :: (self: *RouteGuideClient) -> (grpc.Stream(RouteNote, RouteNote), !grpc.Error) {
        self.channel.bidiStream(RouteNote, RouteNote, "/route.RouteGuide/RouteChat")
    }
}
```

- A unary method takes the request and gives the response.
- A method that streams from the server takes the request and gives a
  `grpc.Recv` of the responses.
- A method that streams from the client takes nothing and gives a
  `grpc.Stream` of the requests and the response.
- A method that streams both ways takes nothing and gives a `grpc.Stream`
  of the requests and the responses.
- The path of each call is the full name of the service and the name of the
  method: `/route.RouteGuide/GetFeature`.

## Services

The contract of a service has a method for each method of the service, whose
default body raises `Unimplemented`. It is a constraint, or an interface
where `settings.service` is `.interface`. The register function adds an impl
of the contract to a `grpc.Server` (docs/grpc.md).

```sx
RouteGuide :: constraint {
    getFeature :: (self: *Self, req: Point) -> (Feature, !grpc.Error) {
        raise grpc.Error.Unimplemented{"method GetFeature not implemented"};
    }

    listFeatures :: (self: *Self, req: Rectangle, responses: grpc.Send(Feature)) -> !grpc.Error {
        raise grpc.Error.Unimplemented{"method ListFeatures not implemented"};
    }

    recordRoute :: (self: *Self, requests: grpc.Recv(Point)) -> (RouteSummary, !grpc.Error) {
        raise grpc.Error.Unimplemented{"method RecordRoute not implemented"};
    }

    routeChat :: (self: *Self, requests: grpc.Recv(RouteNote), responses: grpc.Send(RouteNote)) -> !grpc.Error {
        raise grpc.Error.Unimplemented{"method RouteChat not implemented"};
    }
}

registerRouteGuide :: (server: *grpc.Server, service: *$T/RouteGuide) {
    server.add("/route.RouteGuide/GetFeature", .unary, |call: *grpc.ServerCall|_{ service } -> !grpc.Error {
        res := try service.getFeature(try call.request(Point));
        try call.write(*res);
    });
    server.add("/route.RouteGuide/ListFeatures", .serverStream, |call: *grpc.ServerCall|_{ service } -> !grpc.Error {
        try service.listFeatures(try call.request(Rectangle), call.send(Feature));
    });
    …
}
```

- A unary method takes the request and gives the response.
- A method that streams from the server takes the request and a
  `grpc.Send` of the responses.
- A method that streams from the client takes a `grpc.Recv` of the
  requests and gives the response.
- A method that streams both ways takes a `grpc.Recv` of the requests and
  a `grpc.Send` of the responses.
- The register function of the interface form takes a value of the
  contract, `service: RouteGuide`, in place of the pointer to an impl.

## Types

| `.proto` | sx |
|---|---|
| `double`, `float` | `f64`, `f32` |
| `int32`, `sint32`, `sfixed32` | `i32` |
| `int64`, `sint64`, `sfixed64` | `i64` |
| `uint32`, `fixed32` | `u32` |
| `uint64`, `fixed64` | `u64` |
| `bool` | `bool` |
| `string`, `bytes` | `string` |
| an enum `E` | `E :: enum i32 { …; unrecognized = else; }` |
| a message `T` | `?T`, or `?*T` where `T` holds itself |
| `optional int32` | `?i32` |
| `repeated T` | `[]T` |
| `oneof o` in `M` | `o: ?MO`, with `MO :: enum { a: A; b: B; }` |
| `message Inner` in `Outer` | `OuterInner`, beside `Outer` |
| `map<K, V>` | `[]proto.Entry(K, V)`, or `HashMap(K, V)` with `maps = .hashMap` |

- A message holds itself where a field of one value, or of a oneof, holds it
  at any depth. Each field and each oneof member of such a message type is a
  pointer, `?*T` or `*T`, and `decode` makes its message from
  `context.allocator`. A repeated field and a map value of such a type stay
  `[]T` and `T`.
- An enum field takes its zero value, the first value of the enum, as its
  default. A number that the enum does not name reads as `unrecognized(n)`,
  and `encode` writes it back.
- The pairs of a map field stay in the order of the bytes. A `HashMap` has
  no order: `encode` writes its entries in the order of its buckets.

## Names

- A message and an enum keep their name, after the names of the messages
  that hold them: `Outer.Inner` is `OuterInner`. A oneof's payload enum is
  the name of its message and the name of the oneof with each word
  capitalised: `oneof shape_kind` in `Item` is `ItemShapeKind`.
- A field takes its name with each `_` dropped and the letter after it made
  upper case: `user_name` is `userName`. A oneof field takes the name of
  its oneof in the same way.
- An enum value drops the prefix that the name of its enum makes in upper
  case, where a letter follows it: in `enum Kind`, `KIND_SHOP` is `shop`.
  The rest is written in lower case, with the letter after each `_` made
  upper case: `VERY_GOOD` is `veryGood`.
- A name that is an sx keyword or a reserved type name, such as `if`,
  `match`, `string` or `Type`, is written with the backtick escape:
  `` `if: i32; `` and `` self.`if ``.
- A field whose name maps to `size`, `encode` or `decode`, the names of the
  methods of `proto.Message`, or to `unknown`, the name of the list of
  unknown fields, takes a trailing `_`: `size_`.
- An enum value whose name maps to `unrecognized`, the name of the `else`
  member, takes a trailing `_`: `unrecognized_`.
- A message or an enum whose name is a name that the code of the module
  uses takes a trailing `_`: `List`, `HashMap`, `proto` and `mem` from std,
  `context`, and the names that `decode` binds where it names a type,
  `self`, `r`, `t`, `p` and `got` with digits. A message `self` is `self_`.
  Where the `.proto` has a service, `grpc`, `req`, `res`, `call`, `service`,
  `requests`, `responses`, `server` and `T` are such names too.
- The client of a service takes the name of the service and `Client`:
  `RouteGuideClient`. The contract takes the name of the service, and the
  register function `register` and the name of the service:
  `registerRouteGuide`. A method of a client and of a contract takes the
  name of its method with the first letter made lower case: `GetFeature` is
  `getFeature`. A method whose name maps to `channel`, the field of the
  client, takes a trailing `_` in both.
- An enum alias, a value of `allow_alias` with the number of an earlier
  value, is not written: the first name of a number is its member, and a
  value of that number reads as that member.
- Where two declarations of the module, two fields of one message, two
  values of one enum, or two methods of one service map to one name,
  `proto.emit` raises `Invalid` at the second one. The client, the contract
  and the register function of a service are declarations of the module.
