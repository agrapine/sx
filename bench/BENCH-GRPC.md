# BENCH-GRPC — protobuf codec and gRPC call benchmark

This record holds the speed of the fastest C, C++, Rust and Go
implementations of protobuf and of gRPC on one machine. The sx protobuf
runtime is held to the codec numbers, and the sx gRPC client and server
to the call numbers. The harness is in `bench/grpc/`. The numbers below
are from 2026-11-20, and their raw results are in `bench/grpc/results/`.

## The machine

The benchmark machine is a Linux aarch64 VM, `bench/grpc/machine.yaml`.
It is aarch64 because the fiber context switch in `std/sched.sx` is
written for aarch64 only.

| | |
|---|---|
| host | Apple M2 Max (8 performance and 4 efficiency cores), 32 GiB, macOS 26.6 |
| VM | lima 2.3.0, `vmType: vz` (Virtualization.framework), 8 vCPUs, 12 GiB |
| OS | Ubuntu 26.04.1 LTS, Linux 7.0.0-38-generic aarch64, glibc 2.43 |
| C and C++ compiler | clang 21.1.8, CMake 4.2.3 (`Release`: `-O3 -DNDEBUG`) |
| Go | 1.27.4 |
| Rust | 1.100.0 (`opt-level = 3`, `lto = "fat"`, `codegen-units = 1`, `panic = "abort"`) |

macOS puts each vCPU on a performance core or on an efficiency core as
its scheduler decides, and other jobs run on the same host.
`bench/grpc/hostload.sh` logs the load of the host during a run.
`bench/grpc/hostload.py` names each call run whose window saw other
processes use more than 3 cores. During the codec run below, other
processes used at most 3.2 cores, in one sample of 5 s. In the first run
of the third pass of the call benchmark, other processes used 7.9 to
11.7 cores in the windows of 37 of the 64 cells, so the third pass ran
again. Six cells of that second run saw more than 3 cores of other load,
and ran a third time. The allocation pass of grpc-go (16 lines of
`results/call.jsonl`) ran later on the same day, in a new VM from the
same `machine.yaml`, and other processes used at most 1.5 cores during
it. No run in `results/call.jsonl` saw more than 3 cores of other load.

## Versions

| implementation | version | notes |
|---|---|---|
| upb | protobuf 36.2 | built from the protobuf source tree, once with its fast-table decoder (`UPB_ENABLE_FASTTABLE`) and once without |
| protobuf C++ runtime | 36.2 | |
| prost | 0.14.6 | |
| `google.golang.org/protobuf` | v1.36.12 | |
| vtprotobuf | v0.6.1-0.20240319094008-0393e58bdf10 | generated with `features=marshal+unmarshal+size+unmarshal_unsafe` |
| gRPC C++ | 1.85.3 | with the protobuf 35.1 and the BoringSSL (commit 3adc3d1) of its own source tree |
| tonic | 0.14.9 | tonic-prost 0.14.9, hyper 1.12.0, h2 0.4.20, tokio 1.54.1, rustls 0.23.46 with aws-lc-rs 1.19.0 |
| grpc-go | v1.85.0 | the TLS of Go's `crypto/tls` |
| load generator | | h2 0.4.20, tokio 1.54.1, rustls 0.23.46 with aws-lc-rs 1.19.0 |
| sx | the checkout | `std/proto.sx` and the messages that `proto.emit` writes from `bench.proto` into `bench/grpc/codec/sx/bench.pb.sx`; built on the host for `aarch64-linux-gnu` with `--self-contained --opt 3` |
| sx client | the checkout | `std/grpc.sx` on `http.H2Conn`, with the TLS of mbedTLS 3.6.6, and the client of `bench.Bench` in `bench.pb.sx`; built as the codec driver is |
| sx server | the checkout | `grpc.Server` of `std/grpc.sx` on `http.Server`, with the TLS of mbedTLS 3.6.6, and the impl of `bench.Bench` that `registerBench` of `bench.pb.sx` adds; built as the codec driver is |

## Run it again

On a macOS host with Apple silicon, from the root of the repository:

```sh
zig build
bash bench/grpc/codec/sx/build.sh
bash bench/grpc/call/sx/build.sh
limactl start --name=grpc-bench --mount-only "$PWD:w" bench/grpc/machine.yaml
limactl shell --workdir "$PWD" grpc-bench -- bash bench/grpc/setup.sh
limactl shell --workdir "$PWD" grpc-bench -- bash bench/grpc/build.sh
limactl shell --workdir "$PWD" grpc-bench -- bash bench/grpc/run-codec.sh
limactl shell --workdir "$PWD" grpc-bench -- bash bench/grpc/run-call.sh
python3 bench/grpc/report.py bench/grpc/results/codec.jsonl bench/grpc/results/call.jsonl
```

The benchmark machine has no sx compiler. `bench/grpc/codec/sx/build.sh`
and `bench/grpc/call/sx/build.sh` build the sx codec driver and the sx
client on the host, with the compiler that `zig build` makes, and
`build.sh` copies them into `~/grpc-bench/bin`.

Start `bash bench/grpc/hostload.sh > hostload.log &` on the host before
the run scripts. After `run-call.sh`, run
`python3 bench/grpc/hostload.py hostload.log bench/grpc/results/call.jsonl`.
Run again each pass in which it names a run, for example with
`PASSES=time REPS=3 bash bench/grpc/run-call.sh <file>`, and put the new
lines in place of the lines of that pass.

On a Linux aarch64 machine, run the four scripts directly. `setup.sh`
installs the toolchains and builds protobuf and gRPC C++ under
`~/grpc-bench` (about 10 minutes on the 8 vCPUs). `build.sh` builds the
drivers, the servers and the load generator into `~/grpc-bench/bin`.
The two run scripts append JSON lines to `bench/grpc/results/`, so
remove the old files first. `run-codec.sh` takes about 6 minutes and
`run-call.sh` about 27 minutes. Environment variables of `run-call.sh`
select a part of the matrix, for example
`IMPLS=tonic TRANSPORTS=h2c CORES=1 bash bench/grpc/run-call.sh /tmp/t.jsonl`.

## Codec benchmark

`bench/grpc/proto/bench.proto` defines five message shapes.
`bench/grpc/codec/gen` writes one input file for each shape into
`bench/grpc/codec/data/`, from a fixed seed.

| shape | message | bytes |
|---|---|---:|
| small | `Small`: six scalar fields and a string of 25 bytes | 54 |
| nested | `Nested`: two `Branch` fields and eight repeated `Branch`, each with a `Leaf` | 223 |
| numbers | `Numbers`: four packed fields, 1,024 numbers | 3,672 |
| strings | `Strings`: 128 strings of 1 to 64 bytes, some of them not ASCII | 4,523 |
| large | `Large`: a `Small`, 1,000 `Record` messages and 16 KiB of bytes | 114,754 |

A decode reads the input into a new message. An encode writes a decoded
message. Each encoder checks that its output is the input, byte for
byte. Each driver runs on CPU 0, and measures an operation in 15
batches of about 100 ms. A run gives the median batch. The tables give
the median of three runs, in ns for one message. The fastest
implementation of a row is in bold.

| column | decode | encode |
|---|---|---|
| upb | `_parse_ex` into a new arena on one block that the process uses again | `_serialize` into a new arena on the same block |
| upb-alias | as upb, with `kUpb_DecodeOption_AliasString`: strings point into the input | |
| upb-fasttable, upb-fasttable-alias | as upb and upb-alias, with the fast-table decoder | |
| protobuf-cpp | `ParseFromString` into a new arena on one block that the process uses again | `SerializeToArray` into a buffer of the right size |
| prost | `Message::decode`, on the heap | `Message::encode` into a `Vec` that the loop clears |
| protobuf-go | `proto.Unmarshal` into a new message | `MarshalAppend` into a buffer that the loop uses again |
| vtprotobuf | `UnmarshalVT` into a new message | `SizeVT` and `MarshalToSizedBufferVT` into a buffer that the loop uses again |
| vtprotobuf-unsafe | `UnmarshalVTUnsafe`: strings and bytes point into the input | |
| sx | `proto.decode` of a copy of the input, both in a new arena on one block that the process uses again: strings and bytes point into the copy | `proto.encode` into a new arena on the same block |

The lines of sx come from a later run, in a new VM from the same
`machine.yaml`. Other processes of the host used at most 0.5 cores
during it. Two steps tie the speed of that VM to the record. In an
earlier VM from the same file, a run of the other drivers gave numbers
within 5% of their lines in `results/codec.jsonl` in 73 of the 75 cells,
and within 10% in all of them. The sx driver of commit 15a2e1a0 ran in
both VMs, and took 0.3% to 5.0% more time in the VM of the sx lines. The
sx lines are of the messages written by hand of commit b7db634d.
[Emitted messages](#emitted-messages) compares them with the messages of
`bench.pb.sx`.

Each decoder except the two of vtprotobuf checks that a proto3 string
is valid UTF-8. The code that vtprotobuf generates copies the bytes of a
string without a check.

Decode, ns for one message (median of the runs):

| shape | bytes | upb | upb-alias | upb-fasttable | upb-fasttable-alias | protobuf-cpp | prost | protobuf-go | vtprotobuf | vtprotobuf-unsafe | sx |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| small | 54 | 46.2 | 45.2 | 30.4 | **28.3** | 86.0 | 47.8 | 147 | 77.0 | 57.6 | 31.4 |
| nested | 223 | 434 | 417 | 307 | **270** | 663 | 521 | 1,778 | 1,005 | 879 | 328 |
| numbers | 3,672 | 2,626 | 2,625 | 2,614 | 2,613 | **1,843** | 2,801 | 3,645 | 3,674 | 3,679 | 2,193 |
| strings | 4,523 | 1,391 | 1,154 | 1,070 | **795** | 4,257 | 4,218 | 6,111 | 4,244 | 1,787 | 1,342 |
| large | 114,754 | 113,403 | 109,394 | 91,960 | **84,845** | 128,754 | 204,339 | 332,036 | 239,156 | 181,834 | 107,554 |

Encode, ns for one message (median of the runs):

| shape | bytes | upb | protobuf-cpp | prost | protobuf-go | vtprotobuf | sx |
|---|---:|---:|---:|---:|---:|---:|---:|
| small | 54 | 47.6 | 15.0 | 16.7 | 89.9 | **14.0** | 22.8 |
| nested | 223 | 383 | **173** | 308 | 905 | 186 | 278 |
| numbers | 3,672 | **1,413** | 1,617 | 2,888 | 3,327 | 2,900 | 2,207 |
| strings | 4,523 | **348** | 1,022 | 692 | 2,134 | 535 | 395 |
| large | 114,754 | 81,203 | **51,760** | 67,710 | 185,823 | 53,708 | 53,113 |

### Emitted messages

The messages that `proto.emit` writes hold a `[]T` for each repeated
field, where the messages written by hand hold a `List(T)`. The driver of
the messages written by hand (commit b7db634d) and the driver of
`bench.pb.sx` ran three times each, one after the other, on CPU 0 of one
VM from `machine.yaml`. The host of that VM is an Apple M5 Max (18 cores,
64 GiB, macOS 26.7.3), where the VM runs faster than on the host of the
tables above, so compare the two drivers with each other, not with those
tables. Other processes of the host used at most 0.9 cores during the run.
`results/codec-emitted.jsonl` holds the lines. Median of the three runs,
ns for one message:

| shape | bytes | decode, by hand | decode, emitted | emitted / by hand | encode, by hand | encode, emitted | emitted / by hand |
|---|---:|---:|---:|---:|---:|---:|---:|
| small | 54 | 23.9 | 26.2 | 1.09 | 17.0 | 15.5 | 0.91 |
| nested | 223 | 274 | 262 | 0.96 | 234 | 234 | 1.00 |
| numbers | 3,672 | 1,617 | 1,864 | 1.15 | 1,647 | 1,622 | 0.99 |
| strings | 4,523 | 1,015 | 1,017 | 1.00 | 254 | 260 | 1.02 |
| large | 114,754 | 73,468 | 72,799 | 0.99 | 39,195 | 38,736 | 0.99 |

- The emitted messages take 0.91 to 1.09 times the time of the messages
  written by hand in 9 of the 10 cells. The runs of each driver on small
  differ by up to 11%, and the other runs by 5.3% at most.
- The emitted messages decode numbers in 1.15 times the time. Their
  `decode` adds the values of each packed field to a `List` of its own,
  and gives the items of the list to the `[]T` field at its end. The
  messages written by hand add the values to the `List(T)` of the field.

## Call benchmark

The service is `bench.Bench` of `bench/grpc/proto/bench.proto`. `Unary`
answers the `Small` it receives. `Stream` is a bidirectional stream that
answers each `Small` it receives with that message. The message of each
call is `codec/data/small.pb`, 54 bytes.

The servers are in `bench/grpc/call/`:

| server | code |
|---|---|
| cpp-cq | gRPC C++, the completion-queue API: one completion queue and one thread for each core |
| cpp-callback | gRPC C++, the callback API |
| tonic | tonic on the multi-thread tokio runtime, `tcp_nodelay` on |
| go | grpc-go |
| sx | `grpc.Server` of `std/grpc.sx` on `http.Server`: one server and one loop on each core, on one port with `SO_REUSEPORT`, and a fiber for each call |

The load generator, `bench/grpc/call/loadgen`, is Rust on `h2` and
tokio, with one current-thread runtime for each thread. One server runs
at a time, and the load generator connects to it on loopback.

- A unary call is one HTTP/2 stream. Its latency is from the request
  headers to the trailers.
- A streaming call is one message and its answer on a stream that stays
  open. Each slot keeps one stream, and sends the next message when the
  answer to the last one arrives.
- The pingpong load keeps one call in flight on one connection.
- The saturated load keeps 8 calls in flight on each of 16 connections,
  128 in all, from 4 threads.
- One core: the server runs on CPU 0. All cores: the server runs on
  CPUs 0 to 3. The load generator always runs on CPUs 4 to 7, so that it
  does not take processor time from the server.
- TLS is TLS 1.3 with `TLS_AES_128_GCM_SHA256` and a P-256 certificate.
  The load generator asks for `h2` through ALPN.

Each run has a warmup of 2 s and a measured window of 5 s. The latency of
each call goes into an HDR histogram. The processor time of a call is the
user and system time of the server process in the window (from
`/proc/<pid>/stat`), divided by the calls. The peak RSS is the server's
`VmHWM`. A second pass of 3 s counts allocations. For C++, Rust and sx, an
`LD_PRELOAD` library (`call/alloc/count.c`) counts each `malloc`,
`calloc`, `realloc` and `memalign` and the bytes it asks for. grpc-go
reads `runtime/metrics`. Its count is `/gc/heap/allocs:objects` plus
`/gc/heap/tiny/allocs:objects`. The sum counts each heap allocation
once, with each allocation of less than 16 bytes and no pointers that
the runtime packs into a 16-byte block. Its bytes are
`/gc/heap/allocs:bytes`: the size of the size class of each allocation
and of each 16-byte block, not the bytes that the code asks for. Each
cell has three runs, and the tables give the run with the median calls
a second. The spread is the difference between the fastest and the
slowest of the three runs, divided by the median.

Unary calls, pingpong, 1 in flight:

| transport | cores | server | calls/s | spread | p50 µs | p99 µs | CPU µs/call | allocs/call | bytes/call | peak RSS MiB |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| h2c | 1 | cpp-cq | 16,556 | 2% | 59.2 | 71.9 | 31.83 | 40.0 | 21,041 | 37.3 |
| h2c | 1 | cpp-callback | 18,707 | 2% | 53.9 | 62.3 | 35.60 | 48.0 | 21,921 | 32.5 |
| h2c | 1 | tonic | 21,421 | 4% | 46.5 | 54.8 | 16.31 | 35.0 | 22,525 | 5.1 |
| h2c | 1 | go | 18,820 | 1% | 54.6 | 64.3 | 26.54 | 56.0 | 3,753 | 24.5 |
| h2c | 4 | cpp-cq | 10,644 | 2% | 93.4 | 109.8 | 57.31 | 40.0 | 21,041 | 41.4 |
| h2c | 4 | cpp-callback | 13,411 | 1% | 73.1 | 97.6 | 77.98 | 48.0 | 21,922 | 32.6 |
| h2c | 4 | tonic | 21,869 | 3% | 46.2 | 53.8 | 16.06 | 35.0 | 22,525 | 11.2 |
| h2c | 4 | go | 16,446 | 2% | 59.4 | 79.1 | 45.97 | 56.0 | 3,784 | 31.5 |
| tls | 1 | cpp-cq | 15,006 | 15% | 65.3 | 80.1 | 37.70 | 42.1 | 21,546 | 38.0 |
| tls | 1 | cpp-callback | 16,200 | 1% | 61.3 | 72.1 | 43.15 | 50.1 | 22,427 | 33.9 |
| tls | 1 | tonic | 20,282 | 4% | 48.9 | 58.8 | 17.65 | 38.0 | 22,807 | 6.3 |
| tls | 1 | go | 18,401 | 0% | 55.0 | 67.8 | 27.82 | 55.9 | 3,747 | 25.3 |
| tls | 4 | cpp-cq | 10,029 | 3% | 98.4 | 122.0 | 63.81 | 42.1 | 21,546 | 42.8 |
| tls | 4 | cpp-callback | 11,816 | 2% | 83.5 | 108.4 | 81.24 | 50.1 | 22,428 | 33.9 |
| tls | 4 | tonic | 20,682 | 1% | 48.1 | 57.3 | 17.21 | 38.0 | 22,807 | 12.4 |
| tls | 4 | go | 15,843 | 1% | 61.7 | 85.8 | 47.70 | 56.1 | 3,810 | 32.3 |

Stream calls, pingpong, 1 in flight:

| transport | cores | server | calls/s | spread | p50 µs | p99 µs | CPU µs/call | allocs/call | bytes/call | peak RSS MiB |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| h2c | 1 | cpp-cq | 18,587 | 5% | 53.6 | 62.9 | 26.25 | 20.0 | 1,772 | 36.8 |
| h2c | 1 | cpp-callback | 20,703 | 5% | 49.3 | 59.8 | 29.15 | 24.0 | 1,996 | 32.5 |
| h2c | 1 | tonic | 24,010 | 2% | 41.9 | 48.0 | 14.16 | 1.0 | 25 | 5.1 |
| h2c | 1 | go | 22,366 | 6% | 45.5 | 54.5 | 20.46 | 14.0 | 479 | 24.4 |
| h2c | 4 | cpp-cq | 12,041 | 1% | 81.9 | 97.5 | 47.33 | 20.0 | 1,772 | 41.2 |
| h2c | 4 | cpp-callback | 14,392 | 1% | 69.1 | 89.6 | 62.39 | 24.0 | 1,995 | 32.5 |
| h2c | 4 | tonic | 22,275 | 2% | 44.4 | 52.9 | 21.71 | 1.0 | 25 | 11.2 |
| h2c | 4 | go | 21,895 | 7% | 45.3 | 67.1 | 36.58 | 14.1 | 482 | 29.4 |
| tls | 1 | cpp-cq | 16,533 | 2% | 59.1 | 72.8 | 31.55 | 22.1 | 2,199 | 39.0 |
| tls | 1 | cpp-callback | 18,095 | 1% | 55.1 | 66.4 | 33.82 | 26.1 | 2,423 | 33.9 |
| tls | 1 | tonic | 22,895 | 2% | 43.6 | 51.1 | 15.11 | 3.0 | 183 | 6.4 |
| tls | 1 | go | 21,773 | 2% | 46.5 | 56.1 | 20.20 | 14.0 | 481 | 24.9 |
| tls | 4 | cpp-cq | 10,671 | 2% | 93.1 | 106.6 | 55.84 | 22.1 | 2,199 | 43.4 |
| tls | 4 | cpp-callback | 13,831 | 4% | 71.2 | 97.1 | 64.00 | 26.1 | 2,423 | 34.0 |
| tls | 4 | tonic | 20,593 | 1% | 49.3 | 60.5 | 24.28 | 3.0 | 183 | 12.4 |
| tls | 4 | go | 20,441 | 4% | 48.3 | 68.3 | 38.74 | 13.9 | 482 | 32.0 |

Unary calls, saturated, 128 in flight:

| transport | cores | server | calls/s | spread | p50 µs | p99 µs | CPU µs/call | allocs/call | bytes/call | peak RSS MiB |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| h2c | 1 | cpp-cq | 63,468 | 1% | 2,080.8 | 3,299.3 | 15.79 | 39.0 | 20,918 | 39.9 |
| h2c | 1 | cpp-callback | 71,278 | 6% | 1,283.1 | 9,404.4 | 14.03 | 46.7 | 21,774 | 44.6 |
| h2c | 1 | tonic | 162,900 | 4% | 801.3 | 1,217.5 | 6.14 | 35.0 | 22,608 | 5.2 |
| h2c | 1 | go | 123,887 | 4% | 968.7 | 2,156.5 | 8.05 | 54.2 | 3,757 | 24.7 |
| h2c | 4 | cpp-cq | 224,399 | 3% | 499.2 | 1,673.2 | 17.13 | 38.7 | 20,910 | 46.7 |
| h2c | 4 | cpp-callback | 245,426 | 1% | 137.3 | 6,873.1 | 16.16 | 46.8 | 21,783 | 46.6 |
| h2c | 4 | tonic | 400,490 | 1% | 302.1 | 709.1 | 9.52 | 35.0 | 22,616 | 11.3 |
| h2c | 4 | go | 245,694 | 11% | 372.2 | 1,837.1 | 12.94 | 54.5 | 3,847 | 35.8 |
| tls | 1 | cpp-cq | 47,473 | 2% | 2,750.5 | 4,476.9 | 21.06 | 40.9 | 21,411 | 41.6 |
| tls | 1 | cpp-callback | 54,088 | 0% | 1,633.3 | 9,175.0 | 18.49 | 48.6 | 22,246 | 46.0 |
| tls | 1 | tonic | 150,707 | 2% | 867.3 | 1,336.3 | 6.63 | 37.1 | 22,886 | 6.4 |
| tls | 1 | go | 118,413 | 1% | 994.3 | 2,203.6 | 8.45 | 54.4 | 3,778 | 25.6 |
| tls | 4 | cpp-cq | 175,928 | 2% | 664.6 | 1,777.7 | 21.85 | 40.4 | 21,385 | 48.1 |
| tls | 4 | cpp-callback | 193,614 | 1% | 176.9 | 7,589.9 | 20.61 | 48.6 | 22,253 | 48.0 |
| tls | 4 | tonic | 384,441 | 4% | 321.5 | 735.7 | 9.99 | 37.2 | 22,894 | 12.5 |
| tls | 4 | go | 223,539 | 12% | 406.8 | 1,912.8 | 14.05 | 54.4 | 3,860 | 36.9 |

Stream calls, saturated, 128 in flight:

| transport | cores | server | calls/s | spread | p50 µs | p99 µs | CPU µs/call | allocs/call | bytes/call | peak RSS MiB |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| h2c | 1 | cpp-cq | 101,364 | 9% | 1,294.3 | 1,840.1 | 9.87 | 18.2 | 1,582 | 37.2 |
| h2c | 1 | cpp-callback | 128,300 | 3% | 727.6 | 9,199.6 | 7.81 | 22.8 | 1,893 | 43.2 |
| h2c | 1 | tonic | 392,391 | 3% | 379.9 | 521.5 | 2.55 | 1.0 | 80 | 6.1 |
| h2c | 1 | go | 455,705 | 1% | 283.9 | 1,134.6 | 2.19 | 12.3 | 455 | 25.9 |
| h2c | 4 | cpp-cq | 299,681 | 3% | 391.7 | 1,130.5 | 12.83 | 18.2 | 1,585 | 46.8 |
| h2c | 4 | cpp-callback | 372,299 | 3% | 132.0 | 2,768.9 | 10.57 | 22.7 | 1,898 | 42.6 |
| h2c | 4 | tonic | 876,873 | 5% | 140.0 | 325.6 | 4.47 | 1.0 | 83 | 11.3 |
| h2c | 4 | go | 777,458 | 6% | 140.5 | 791.6 | 4.44 | 12.3 | 464 | 35.7 |
| tls | 1 | cpp-cq | 68,251 | 14% | 1,931.3 | 2,983.9 | 14.65 | 20.3 | 2,010 | 39.2 |
| tls | 1 | cpp-callback | 83,279 | 10% | 974.8 | 9,060.4 | 12.01 | 24.4 | 2,330 | 46.0 |
| tls | 1 | tonic | 353,295 | 6% | 423.4 | 567.3 | 2.83 | 1.8 | 227 | 7.5 |
| tls | 1 | go | 422,231 | 2% | 302.6 | 1,178.6 | 2.37 | 12.3 | 455 | 24.5 |
| tls | 4 | cpp-cq | 226,948 | 2% | 518.4 | 1,396.7 | 16.74 | 19.9 | 1,991 | 48.4 |
| tls | 4 | cpp-callback | 270,215 | 0% | 198.7 | 3,342.3 | 14.67 | 24.3 | 2,317 | 44.0 |
| tls | 4 | tonic | 811,165 | 5% | 152.3 | 349.4 | 4.83 | 2.1 | 234 | 12.5 |
| tls | 4 | go | 746,021 | 7% | 145.5 | 843.3 | 4.63 | 12.3 | 460 | 37.0 |

## Reading the numbers

### Codec

- upb with its fast-table decoder and with strings that point into the
  input decodes fastest in four of the five shapes. On packed numbers
  the protobuf C++ runtime decodes fastest (1,843 ns against 2,613 ns for
  upb), and the fast table changes the time of upb by less than 1%.
- No implementation encodes fastest on each shape. vtprotobuf is fastest
  on small, the protobuf C++ runtime on nested and large, and upb on
  numbers and strings.
- The Go decoders allocate. Their three runs differ by up to 25%, with
  the host quiet. The three runs of each other cell differ by 3% at
  most, except one run of the prost encode of large and the runs of sx
  on small (up to 8%) and on the decode of nested (3.3%).
- An sx decode gives strings as views into one copy of the input. The
  columns to compare are upb-alias, upb-fasttable-alias and
  vtprotobuf-unsafe, and the sx time includes the copy.
- sx decodes in 1.11 to 1.69 times the time of the fastest decoder of
  each shape. Only upb with its fast-table decoder is faster on small,
  nested and large, and only the protobuf C++ runtime on packed numbers.
  On strings, upb-alias is faster too.
- sx encodes large within 3% of the protobuf C++ runtime, the fastest
  encoder of large. Its other encodes take 1.14 to 1.63 times the time
  of the fastest encoder of the shape.

### Calls

- tonic gives the most calls a second in each cell except the saturated
  stream cells on one core. There grpc-go gives the most: 455,705 over
  cleartext and 422,231 over TLS.
- tonic has the lowest p99 in each saturated cell and the lowest
  processor time for one call in each pingpong cell. Its peak RSS is 5
  to 12.5 MiB, against 24 to 37 MiB for grpc-go and 32 to 48 MiB for
  gRPC C++.
- gRPC C++ gives fewer calls a second than tonic in each cell, with both
  of its APIs. Its callback API is within 1% of grpc-go in two cleartext
  unary cells (pingpong on one core, saturated on 4 cores), and slower
  in the others. The callback API has the highest p99 in each saturated
  cell, 2.8 to 9.4 ms.
- With one call in flight, a server on 4 cores gives fewer calls a
  second than on one core, except tonic on unary calls (2% more). The
  completion-queue server loses the most: from 16,556 to 10,644 unary
  calls a second over cleartext.
- With one call in flight, the lowest p50 is 41.9 µs (tonic, stream,
  cleartext, one core).
- On a stream, tonic allocates once for each call over cleartext and 2
  to 3 times over TLS. grpc-go allocates 12 to 14 times, and gRPC C++ 18
  to 26 times. `runtime/metrics` does not count a goroutine stack as a
  heap allocation, so the counts of grpc-go do not include goroutine
  stacks.
- The load generator used at most 65% of its 4 cores (tonic, stream,
  TLS, 4 cores).

## The sx client

`bench/grpc/call/sx/main.sx` is a client of the call benchmark on
`std/grpc.sx`. It makes unary calls and stream calls through the client of
`bench.Bench` that `proto.emit` writes, and checks each answer. With the
pingpong load, it makes one call at a time on one connection, with no
scheduler. With the saturated load, it keeps 8 calls in flight on each of 16
channels, each call on a fiber of one `sched.Scheduler` on one thread. The
calls of a channel run side by side on its one connection. The load
generator uses 4 threads for the same load. The client takes the flags of
the load generator and prints its line, with the processor time, the
allocations and the peak RSS of the client added. Each call takes its
message from an arena of its fiber that the client resets before the call.

`CLIENTS` of `run-call.sh` names the clients of a run: `loadgen`, the load
generator, and `sx`. A results file that `run-call.sh` takes is relative to
`bench/grpc`.

```sh
limactl shell --workdir "$PWD" grpc-bench -- env LOADS=pingpong KINDS=unary CLIENTS="loadgen sx" \
    bash bench/grpc/run-call.sh results/call-clients.jsonl
python3 bench/grpc/report.py --clients bench/grpc/results/call-clients.jsonl
```

The lines of `results/call-clients.jsonl` are from 2026-11-21, in a new VM
from the same `machine.yaml` on the host of the tables above. Each client
ran three times in each cell, one client after the other. In the first run,
other processes of the host used more than 3 cores in the windows of five
cells, and those cells ran again for both clients. No run in the file saw
more than 3 cores of other load. The client CPU is the user and system time
of the client process in the window, divided by the calls. The server
columns are as in the tables above.

Unary calls, pingpong, 1 in flight, by client:

| transport | cores | server | client | calls/s | spread | p50 µs | p99 µs | client CPU µs/call | server CPU µs/call | server allocs/call | server bytes/call |
|---|---:|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| h2c | 1 | cpp-cq | loadgen | 15,984 | 10% | 61.1 | 76.4 | 16.89 | 34.03 | 40.0 | 21,041 |
| h2c | 1 | cpp-cq | sx | 17,412 | 13% | 56.9 | 69.1 | 12.75 | 32.16 | 34.1 | 21,029 |
| h2c | 1 | cpp-callback | loadgen | 18,001 | 14% | 55.6 | 67.0 | 15.78 | 37.33 | 48.0 | 21,921 |
| h2c | 1 | cpp-callback | sx | 19,289 | 7% | 53.1 | 61.8 | 12.65 | 37.22 | 42.1 | 21,910 |
| h2c | 1 | tonic | loadgen | 20,999 | 21% | 47.1 | 56.8 | 16.28 | 16.76 | 35.0 | 22,525 |
| h2c | 1 | tonic | sx | 22,926 | 24% | 43.7 | 53.2 | 12.13 | 16.66 | 37.0 | 22,549 |
| h2c | 1 | go | loadgen | 19,780 | 9% | 51.8 | 69.4 | 17.48 | 26.57 | 56.0 | 3,755 |
| h2c | 1 | go | sx | 20,993 | 6% | 49.8 | 63.4 | 13.43 | 25.63 | 60.1 | 3,798 |
| h2c | 4 | cpp-cq | loadgen | 10,467 | 9% | 94.0 | 114.9 | 17.39 | 58.65 | 40.0 | 21,041 |
| h2c | 4 | cpp-cq | sx | 11,199 | 9% | 89.0 | 104.9 | 12.68 | 56.26 | 34.1 | 21,029 |
| h2c | 4 | cpp-callback | loadgen | 13,037 | 19% | 76.0 | 106.2 | 17.64 | 82.98 | 48.0 | 21,922 |
| h2c | 4 | cpp-callback | sx | 12,841 | 5% | 79.4 | 103.9 | 14.48 | 89.71 | 42.1 | 21,910 |
| h2c | 4 | tonic | loadgen | 21,448 | 15% | 46.4 | 53.2 | 15.95 | 16.04 | 35.0 | 22,525 |
| h2c | 4 | tonic | sx | 22,587 | 15% | 44.2 | 53.4 | 12.84 | 16.82 | 37.0 | 22,549 |
| h2c | 4 | go | loadgen | 16,436 | 0% | 59.3 | 88.4 | 18.74 | 46.48 | 56.2 | 3,799 |
| h2c | 4 | go | sx | 17,305 | 2% | 56.4 | 83.7 | 13.98 | 44.50 | 60.2 | 3,841 |
| tls | 1 | cpp-cq | loadgen | 13,551 | 15% | 73.7 | 82.9 | 18.74 | 43.39 | 42.1 | 21,546 |
| tls | 1 | cpp-cq | sx | 15,277 | 16% | 63.2 | 79.6 | 15.32 | 37.70 | 36.1 | 21,657 |
| tls | 1 | cpp-callback | loadgen | 17,297 | 16% | 61.4 | 74.4 | 16.07 | 41.86 | 50.1 | 22,427 |
| tls | 1 | cpp-callback | sx | 19,374 | 17% | 56.7 | 69.7 | 13.21 | 38.40 | 44.1 | 22,538 |
| tls | 1 | tonic | loadgen | 20,709 | 11% | 49.8 | 60.4 | 17.00 | 18.06 | 38.0 | 22,807 |
| tls | 1 | tonic | sx | 22,286 | 13% | 47.2 | 57.7 | 14.09 | 17.59 | 40.0 | 22,881 |
| tls | 1 | go | loadgen | 19,541 | 9% | 52.3 | 72.3 | 18.82 | 27.62 | 55.9 | 3,747 |
| tls | 1 | go | sx | 19,094 | 9% | 53.0 | 67.3 | 16.55 | 27.02 | 60.1 | 3,801 |
| tls | 4 | cpp-cq | loadgen | 10,418 | 5% | 98.7 | 131.7 | 18.43 | 63.16 | 42.1 | 21,547 |
| tls | 4 | cpp-cq | sx | 11,025 | 3% | 94.1 | 125.6 | 15.60 | 60.05 | 36.1 | 21,657 |
| tls | 4 | cpp-callback | loadgen | 11,733 | 2% | 84.5 | 110.5 | 19.09 | 81.63 | 50.1 | 22,427 |
| tls | 4 | cpp-callback | sx | 12,706 | 4% | 77.5 | 104.8 | 16.37 | 82.17 | 44.1 | 22,538 |
| tls | 4 | tonic | loadgen | 21,120 | 6% | 49.3 | 60.8 | 16.56 | 17.88 | 38.0 | 22,807 |
| tls | 4 | tonic | sx | 22,590 | 20% | 47.7 | 57.7 | 13.90 | 17.88 | 40.0 | 22,881 |
| tls | 4 | go | loadgen | 15,891 | 2% | 61.5 | 92.9 | 20.25 | 48.30 | 56.0 | 3,801 |
| tls | 4 | go | sx | 16,140 | 3% | 60.7 | 89.5 | 17.35 | 48.20 | 60.3 | 3,856 |

The sx client, median over its runs:

| allocations from context.allocator per call | their bytes per call | mallocs per call | peak RSS MiB |
|---:|---:|---:|---:|
| 1.00 | 54 | 0.0000 | 2.7 |

- The sx client spends less processor time on a call than the load
  generator in each of the 16 cells: 12.1 to 17.4 µs, against 15.8 to
  20.3 µs.
- It makes more calls a second in 14 of the 16 cells. It makes fewer over
  cleartext against the callback server on 4 cores, and over TLS against
  grpc-go on one core.
- The three runs of a cell differ by up to 24%, against 15% at most in the
  pingpong unary cells of the tables above, so a difference of less than
  that between the two clients can be noise.
- A call takes one allocation from context.allocator: the copy of the
  54 bytes of the answer, which the strings of the answer are views into.
  The client calls malloc for no call against gRPC C++ and grpc-go, and
  about once in 10,000 calls against tonic.

### Streams and calls side by side

These cells run the client of a channel with many streams: stream calls with
one call in flight, and unary and stream calls with 128 in flight, 8 on each
of 16 connections. The servers are tonic and grpc-go, on one core.

```sh
limactl shell --workdir "$PWD" grpc-bench -- env IMPLS="tonic go" CORES=1 LOADS=pingpong KINDS=stream \
    CLIENTS="loadgen sx" bash bench/grpc/run-call.sh results/call-streams.jsonl
limactl shell --workdir "$PWD" grpc-bench -- env IMPLS="tonic go" CORES=1 LOADS=saturated KINDS="unary stream" \
    CLIENTS="loadgen sx" bash bench/grpc/run-call.sh results/call-streams.jsonl
python3 bench/grpc/report.py --clients bench/grpc/results/call-streams.jsonl
```

The lines of `results/call-streams.jsonl` are from 2026-11-21, in a new VM
from the same `machine.yaml` on the Apple M2 Max host of the tables above.
Each client ran three times in each cell, one client after the other. Other
processes of the host used 1.1 cores at the median of the run, 2 cores at the
90th percentile and at most 6.5 cores. `hostload.py` names two runs of the
file that saw more than 3 cores. With 128 calls in flight, the sx client runs
on one thread, and the load generator on 4.

Stream calls, pingpong, 1 in flight, by client:

| transport | cores | server | client | calls/s | spread | p50 µs | p99 µs | client CPU µs/call | server CPU µs/call | server allocs/call | server bytes/call |
|---|---:|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| h2c | 1 | tonic | loadgen | 23,831 | 18% | 42.3 | 50.7 | 14.18 | 13.85 | 1.0 | 25 |
| h2c | 1 | tonic | sx | 26,050 | 11% | 40.6 | 47.8 | 12.44 | 13.05 | 1.0 | 25 |
| h2c | 1 | go | loadgen | 21,835 | 12% | 47.5 | 55.9 | 16.67 | 20.24 | 14.0 | 481 |
| h2c | 1 | go | sx | 23,687 | 9% | 43.4 | 53.5 | 14.35 | 19.76 | 14.0 | 479 |
| tls | 1 | tonic | loadgen | 24,108 | 21% | 43.2 | 52.4 | 13.84 | 14.58 | 3.0 | 183 |
| tls | 1 | tonic | sx | 23,911 | 14% | 43.0 | 53.1 | 13.72 | 14.89 | 3.0 | 183 |
| tls | 1 | go | loadgen | 22,278 | 17% | 46.1 | 57.7 | 17.29 | 20.34 | 14.0 | 481 |
| tls | 1 | go | sx | 23,531 | 18% | 44.6 | 70.8 | 15.89 | 20.82 | 14.0 | 479 |

The sx client, stream calls, pingpong, median over its time runs:

| allocations from context.allocator per call | their bytes per call | mallocs per call | peak RSS MiB |
|---:|---:|---:|---:|
| 1.00 | 54 | 0.0000 | 2.7 |

Unary calls, saturated, 128 in flight, by client:

| transport | cores | server | client | calls/s | spread | p50 µs | p99 µs | client CPU µs/call | server CPU µs/call | server allocs/call | server bytes/call |
|---|---:|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| h2c | 1 | tonic | loadgen | 152,656 | 5% | 817.2 | 1,435.6 | 5.52 | 6.55 | 35.0 | 22,612 |
| h2c | 1 | tonic | sx | 157,366 | 5% | 788.5 | 1,670.0 | 4.52 | 6.35 | 37.0 | 22,683 |
| h2c | 1 | go | loadgen | 114,103 | 1% | 1,025.0 | 2,482.2 | 3.82 | 8.73 | 54.2 | 3,762 |
| h2c | 1 | go | sx | 115,503 | 3% | 999.1 | 2,480.0 | 3.46 | 8.66 | 58.4 | 3,808 |
| tls | 1 | tonic | loadgen | 144,765 | 3% | 866.3 | 1,538.0 | 5.93 | 6.84 | 37.1 | 22,887 |
| tls | 1 | tonic | sx | 148,853 | 5% | 854.1 | 1,520.0 | 5.59 | 6.72 | 39.7 | 23,005 |
| tls | 1 | go | loadgen | 107,695 | 1% | 1,059.8 | 2,607.1 | 4.16 | 9.29 | 54.4 | 3,775 |
| tls | 1 | go | sx | 101,556 | 1% | 1,130.0 | 2,680.0 | 4.84 | 9.83 | 58.2 | 3,802 |

The sx client, unary calls, saturated, median over its time runs:

| allocations from context.allocator per call | their bytes per call | mallocs per call | peak RSS MiB |
|---:|---:|---:|---:|
| 1.00 | 54 | 0.0001 | 13.5 |

Stream calls, saturated, 128 in flight, by client:

| transport | cores | server | client | calls/s | spread | p50 µs | p99 µs | client CPU µs/call | server CPU µs/call | server allocs/call | server bytes/call |
|---|---:|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| h2c | 1 | tonic | loadgen | 334,402 | 6% | 415.5 | 657.4 | 2.91 | 2.99 | 1.0 | 80 |
| h2c | 1 | tonic | sx | 361,033 | 19% | 347.3 | 713.0 | 2.70 | 2.77 | 1.0 | 81 |
| h2c | 1 | go | loadgen | 403,879 | 3% | 303.9 | 1,229.8 | 1.81 | 2.44 | 12.3 | 455 |
| h2c | 1 | go | sx | 375,224 | 3% | 293.7 | 1,290.0 | 2.46 | 2.65 | 12.3 | 455 |
| tls | 1 | tonic | loadgen | 324,375 | 7% | 438.3 | 658.9 | 3.04 | 3.04 | 1.8 | 227 |
| tls | 1 | tonic | sx | 241,624 | 8% | 498.5 | 964.4 | 4.12 | 4.00 | 3.0 | 230 |
| tls | 1 | go | loadgen | 378,535 | 6% | 324.1 | 1,299.5 | 2.00 | 2.61 | 12.2 | 454 |
| tls | 1 | go | sx | 277,297 | 17% | 409.1 | 1,340.0 | 3.40 | 3.54 | 12.2 | 455 |

The sx client, stream calls, saturated, median over its time runs:

| allocations from context.allocator per call | their bytes per call | mallocs per call | peak RSS MiB |
|---:|---:|---:|---:|
| 1.00 | 54 | 0.0000 | 13.5 |

- With one stream call in flight, the sx client makes more calls a second
  than the load generator in three of the four cells (6% to 9% more), and 1%
  fewer against tonic over TLS. It spends less processor time on a call in
  each of the four cells.
- With 128 unary calls in flight on one thread, the sx client makes more
  calls a second than the load generator on 4 threads in three of the four
  cells (1% to 3% more). Against grpc-go over TLS it makes 6% fewer.
- With 128 stream calls in flight over cleartext, the sx client makes 8%
  more calls a second than the load generator against tonic, and 7% fewer
  against grpc-go. Over TLS it makes 25% fewer against tonic and 27% fewer
  against grpc-go, and the server spends 32% and 36% more processor time on
  a call. Each fiber of the sx client writes its frame when it sends it, so
  a message can go to the server in a TLS record of its own.
- A call takes one allocation from context.allocator, the copy of the 54
  bytes of the answer, in each cell. With 128 calls in flight, the peak RSS
  of the sx client is 13.5 MiB, against 2.7 MiB with one call in flight.
