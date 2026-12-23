# BENCH-GRPC — protobuf codec and gRPC call benchmark

This record holds the speed of the fastest C, C++, Rust and Go
implementations of protobuf and of gRPC on one machine. The sx protobuf
runtime is held to the codec numbers, and the sx gRPC client and server
to the call numbers. The harness is in `bench/grpc/`. The numbers below
are from 2026-11-20, and their raw results are in `bench/grpc/results/`.
[The bar](#the-bar) says whether sx is faster than each of them.

Build the [self-hosted compiler](../readme.md#building-sx) first. The
commands below use the compiler at `bin/sx` and the library in
this checkout. Set `SX_BIN` to select another self-hosted compiler.

## The bar

The bar of sx is speed above every C, C++, Rust and Go implementation of this
record. The tables below give each cell of sx beside the fastest other
implementation of that cell, on the machine of [x86-64](#x86-64), with sx of
commit a33a8adf. A ratio above 1.00 means that sx is faster:

- codec: the time of the fastest other codec divided by the time of sx.
- server: the calls a second of the sx server divided by those of the fastest
  other server.
- client: the calls a second of the sx client divided by those of the load
  generator (Rust, on `h2` and tokio), against the same server. The harness
  has no client of gRPC C++ or of grpc-go.

```sh
SX_STDLIB_PATH="$PWD/library" "${SX_BIN:-bin/sx}" build bench/report.sx -o .sx-tmp/report
.sx-tmp/report --bar bench/grpc/results/codec-x86-64.jsonl \
    bench/grpc/results/call-x86-64.jsonl bench/grpc/results/call-clients-x86-64.jsonl
```

The sx codec beside the fastest other codec of each cell:

| operation | shape | sx ns | fastest other | its ns | speed of sx / its speed |
|---|---|---:|---|---:|---:|
| decode | small | 15.4 | upb-fasttable-alias | 23.9 | 1.55 |
| decode | nested | 210 | upb-fasttable-alias | 256 | 1.22 |
| decode | numbers | 1,806 | protobuf-cpp | 1,217 | 0.67 |
| decode | strings | 748 | upb-fasttable-alias | 830 | 1.11 |
| decode | large | 71,474 | upb-fasttable-alias | 76,793 | 1.07 |
| encode | small | 8.6 | vtprotobuf | 12.0 | 1.39 |
| encode | nested | 103 | vtprotobuf | 149 | 1.45 |
| encode | numbers | 1,256 | protobuf-cpp | 1,671 | 1.33 |
| encode | strings | 308 | upb | 328 | 1.07 |
| encode | large | 25,199 | protobuf-cpp | 44,575 | 1.77 |

The sx server beside the fastest other server of each cell:

| kind | load | transport | cores | sx calls/s | fastest other | its calls/s | sx / it |
|---|---|---|---:|---:|---|---:|---:|
| unary | pingpong | h2c | 1 | 111,355 | tonic | 86,084 | 1.29 |
| unary | pingpong | h2c | 4 | 111,513 | tonic | 86,291 | 1.29 |
| unary | pingpong | tls | 1 | 96,511 | tonic | 80,196 | 1.20 |
| unary | pingpong | tls | 4 | 96,174 | tonic | 79,782 | 1.21 |
| unary | saturated | h2c | 1 | 841,568 | tonic | 209,840 | 4.01 |
| unary | saturated | h2c | 4 | 1,668,384 | tonic | 629,502 | 2.65 |
| unary | saturated | tls | 1 | 600,485 | tonic | 194,415 | 3.09 |
| unary | saturated | tls | 4 | 1,617,846 | tonic | 587,716 | 2.75 |
| stream | pingpong | h2c | 1 | 150,726 | tonic | 136,603 | 1.10 |
| stream | pingpong | h2c | 4 | 151,416 | tonic | 114,685 | 1.32 |
| stream | pingpong | tls | 1 | 126,904 | tonic | 122,222 | 1.04 |
| stream | pingpong | tls | 4 | 123,814 | tonic | 102,111 | 1.21 |
| stream | saturated | h2c | 1 | 2,330,951 | tonic | 550,363 | 4.24 |
| stream | saturated | h2c | 4 | 5,027,947 | tonic | 1,513,698 | 3.32 |
| stream | saturated | tls | 1 | 1,366,048 | tonic | 489,086 | 2.79 |
| stream | saturated | tls | 4 | 4,315,807 | tonic | 1,358,004 | 3.18 |

The sx client beside the load generator, against each server:

| kind | load | transport | cores | server | sx calls/s | load generator calls/s | sx / it | sx CPU µs/call | load generator CPU µs/call |
|---|---|---|---:|---|---:|---:|---:|---:|---:|
| unary | pingpong | h2c | 1 | cpp-callback | 46,261 | 44,771 | 1.03 | 3.20 | 5.36 |
| unary | pingpong | h2c | 1 | tonic | 101,485 | 88,393 | 1.15 | 3.05 | 4.59 |
| unary | pingpong | h2c | 1 | go | 62,873 | 51,891 | 1.21 | 4.07 | 6.21 |
| unary | pingpong | tls | 1 | cpp-callback | 40,290 | 37,490 | 1.07 | 4.57 | 5.65 |
| unary | pingpong | tls | 1 | tonic | 85,803 | 79,817 | 1.07 | 4.36 | 5.19 |
| unary | pingpong | tls | 1 | go | 52,737 | 49,772 | 1.06 | 5.84 | 6.83 |
| unary | saturated | h2c | 1 | cpp-callback | 97,019 | 96,182 | 1.01 | 3.46 | 4.66 |
| unary | saturated | h2c | 1 | tonic | 201,654 | 206,627 | 0.98 | 2.44 | 3.50 |
| unary | saturated | h2c | 1 | go | 132,933 | 129,724 | 1.02 | 1.32 | 3.19 |
| unary | saturated | tls | 1 | cpp-callback | 81,176 | 72,874 | 1.11 | 4.83 | 5.43 |
| unary | saturated | tls | 1 | tonic | 191,380 | 193,080 | 0.99 | 3.06 | 3.89 |
| unary | saturated | tls | 1 | go | 123,683 | 122,704 | 1.01 | 1.91 | 3.36 |
| stream | pingpong | h2c | 1 | cpp-callback | 67,764 | 67,250 | 1.01 | 2.86 | 3.66 |
| stream | pingpong | h2c | 1 | tonic | 157,303 | 140,581 | 1.12 | 2.43 | 3.13 |
| stream | pingpong | h2c | 1 | go | 104,374 | 97,053 | 1.08 | 3.37 | 4.27 |
| stream | pingpong | tls | 1 | cpp-callback | 57,906 | 51,670 | 1.12 | 3.94 | 4.37 |
| stream | pingpong | tls | 1 | tonic | 122,988 | 121,493 | 1.01 | 3.61 | 3.67 |
| stream | pingpong | tls | 1 | go | 84,877 | 85,566 | 0.99 | 5.14 | 5.10 |
| stream | saturated | h2c | 1 | cpp-callback | 168,888 | 168,284 | 1.00 | 2.90 | 3.26 |
| stream | saturated | h2c | 1 | tonic | 577,930 | 549,819 | 1.05 | 1.10 | 1.53 |
| stream | saturated | h2c | 1 | go | 515,298 | 516,960 | 1.00 | 0.68 | 0.89 |
| stream | saturated | tls | 1 | cpp-callback | 134,686 | 111,219 | 1.21 | 3.83 | 3.90 |
| stream | saturated | tls | 1 | tonic | 500,548 | 487,291 | 1.03 | 1.59 | 1.71 |
| stream | saturated | tls | 1 | go | 473,046 | 481,594 | 0.98 | 1.08 | 1.04 |

- sx holds the bar in 44 of the 50 cells, and not in the other 6.
- The sx server holds it in each of its 16 cells: 1.04 to 1.32 times the
  calls a second of tonic with one call in flight, and 2.65 to 4.24 times
  the calls a second of the fastest other server with 128 calls in flight.
- The sx codec holds it in 9 of its 10 cells. It does not hold it in the
  decode of packed numbers: the protobuf C++ runtime decodes them in 0.67
  times the time of sx.
- The sx client holds it in 19 of its 24 cells. It does not hold it in five
  cells where it makes 0.98 to 1.00 times the calls a second of the load
  generator: against tonic with 128 unary calls in flight, and against
  grpc-go in three stream cells. Each of these five differences is 2.4% or
  less, and the runs of a client cell differ by up to 5.5%. In three of these
  five cells the sx client spends less processor time on a call than the load
  generator.

## The machine

The benchmark machine is a Linux aarch64 VM, `bench/grpc/machine.yaml`.
The cells of [x86-64](#x86-64) come from an x86-64 Linux machine.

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
| [upb](https://github.com/protocolbuffers/protobuf/tree/main/upb) | protobuf 36.2 | built from the protobuf source tree, once with its fast-table decoder (`UPB_ENABLE_FASTTABLE`) and once without |
| [protobuf C++ runtime](https://github.com/protocolbuffers/protobuf) | 36.2 | |
| [prost](https://github.com/tokio-rs/prost) | 0.14.6 | |
| [`google.golang.org/protobuf`](https://github.com/protocolbuffers/protobuf-go) | v1.36.12 | |
| [vtprotobuf](https://github.com/planetscale/vtprotobuf) | v0.6.1-0.20240319094008-0393e58bdf10 | generated with `features=marshal+unmarshal+size+unmarshal_unsafe` |
| [gRPC C++](https://github.com/grpc/grpc) | 1.85.3 | with the protobuf 35.1 and the BoringSSL (commit 3adc3d1) of its own source tree |
| [tonic](https://github.com/hyperium/tonic) | 0.14.9 | tonic-prost 0.14.9, hyper 1.12.0, h2 0.4.20, tokio 1.54.1, rustls 0.23.46 with aws-lc-rs 1.19.0 |
| [grpc-go](https://github.com/grpc/grpc-go) | v1.85.0 | the TLS of Go's `crypto/tls` |
| load generator | | h2 0.4.20, tokio 1.54.1, rustls 0.23.46 with aws-lc-rs 1.19.0 |
| sx | the checkout | `std/proto.sx` and the messages that `proto.emit` writes from `bench.proto` into `bench/grpc/codec/sx/bench.pb.sx`; built on the host for `aarch64-linux-gnu` with `--self-contained --opt 3` |
| sx client | the checkout | `std/grpc.sx` on `http.H2Conn`, with the TLS of mbedTLS 3.6.6, and the client of `bench.Bench` in `bench.pb.sx`; built as the codec driver is |
| sx server | the checkout | `grpc.Server` of `std/grpc.sx` on `http.Server`, with the TLS of mbedTLS 3.6.6, and the impl of `bench.Bench` that `registerBench` of `bench.pb.sx` adds; built as the codec driver is |

## Run it again

On a macOS host with Apple silicon, install an external Zig linker for
the `--self-contained` cross-links. Put `zig` on `PATH` or set `SX_ZIG`
to its path. Run these commands from the root of the repository.

```sh
SX_STDLIB_PATH="$PWD/library" "${SX_BIN:-bin/sx}" build bench/report.sx -o .sx-tmp/report
bash bench/grpc/codec/sx/build.sh
bash bench/grpc/call/sx/build.sh
limactl start --name=grpc-bench --mount-only "$PWD:w" bench/grpc/machine.yaml
limactl shell --workdir "$PWD" grpc-bench -- bash bench/grpc/setup.sh
limactl shell --workdir "$PWD" grpc-bench -- bash bench/grpc/build.sh
limactl shell --workdir "$PWD" grpc-bench -- bash bench/grpc/run-codec.sh
limactl shell --workdir "$PWD" grpc-bench -- bash bench/grpc/run-call.sh
.sx-tmp/report bench/grpc/results/codec.jsonl bench/grpc/results/call.jsonl
```

The macOS host builds the SX codec driver, client and server for
`aarch64-linux-gnu`. In the VM, `bench/grpc/build.sh` copies these
executables into `~/grpc-bench/bin`.

Start `bash bench/grpc/hostload.sh > hostload.log &` on the host before
the run scripts. After `run-call.sh`, run
`python3 bench/grpc/hostload.py hostload.log bench/grpc/results/call.jsonl`.
Run again each pass in which it names a run, for example with
`PASSES=time REPS=3 bash bench/grpc/run-call.sh <file>`, and put the new
lines in place of the lines of that pass.

On Linux aarch64, run the codec and call build scripts first. Then run
the four commands from the VM directly on the host. A native Linux
build links against the host's glibc with `--no-self-contained`. `setup.sh`
installs the toolchains and builds protobuf and gRPC C++ under
`~/grpc-bench` (about 10 minutes on the 8 vCPUs). `build.sh` builds the
drivers, the servers and the load generator into `~/grpc-bench/bin`.
The two run scripts append JSON lines to `bench/grpc/results/`, so
remove the old files first. `run-codec.sh` takes about 6 minutes and
`run-call.sh` about 27 minutes. Environment variables of `run-call.sh`
select a part of the matrix, for example
`IMPLS=tonic TRANSPORTS=h2c CORES=1 bash bench/grpc/run-call.sh /tmp/t.jsonl`.

On an x86-64 Linux host, the benchmark machine is a container from
`bench/grpc/machine-x86-64.Dockerfile`. It runs on the kernel of the host,
with no emulation, and it also builds the sx compiler. Its user has uid 1000,
so uid 1000 must be able to write the checkout. The default seccomp profile
of Docker blocks io_uring, so the container runs without it. From the root of
the repository:

```sh
docker build -t grpc-bench -f bench/grpc/machine-x86-64.Dockerfile bench/grpc
docker run -d --name grpc-bench --security-opt seccomp=unconfined -v "$PWD:$PWD" -w "$PWD" \
    grpc-bench sleep infinity
docker exec grpc-bench bash scripts/build-selfhost.sh
docker exec -e SX_STDLIB_PATH="$PWD/library" grpc-bench bin/sx build bench/report.sx -o .sx-tmp/report
docker exec -e TARGET=x86_64-linux-gnu grpc-bench bash bench/grpc/codec/sx/build.sh
docker exec -e TARGET=x86_64-linux-gnu grpc-bench bash bench/grpc/call/sx/build.sh
docker exec grpc-bench bash bench/grpc/setup.sh
docker exec grpc-bench bash bench/grpc/build.sh
bash bench/grpc/hostload.sh \
    "/sys/fs/cgroup/system.slice/docker-$(docker inspect -f '{{.Id}}' grpc-bench).scope" > hostload.log &
docker exec grpc-bench bash bench/grpc/run-codec.sh results/codec-x86-64.jsonl
docker exec -e SERVER_CPUS=0,2,4,6 -e LOADGEN_CPUS=8,10,12,14 grpc-bench \
    bash bench/grpc/run-call.sh results/call-x86-64.jsonl
docker exec -e LOADGEN_CPUS=8,10,12,14 -e IMPLS="cpp-callback tonic go" -e CORES=1 -e PASSES=time \
    -e CLIENTS="loadgen sx" grpc-bench bash bench/grpc/run-call.sh results/call-clients-x86-64.jsonl
docker exec grpc-bench .sx-tmp/report --bar bench/grpc/results/codec-x86-64.jsonl \
    bench/grpc/results/call-x86-64.jsonl bench/grpc/results/call-clients-x86-64.jsonl
```

`SERVER_CPUS` and `LOADGEN_CPUS` name one thread of each of 8 performance
cores of the host of [x86-64](#x86-64). On another host, name CPUs of cores
that are not shared.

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
batches of about 100 ms. A run gives the median batch. The board gives
the median of three runs for each shape, compared against sx. Values
better than sx are in bold.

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

```sh
SX_STDLIB_PATH="$PWD/library" "${SX_BIN:-bin/sx}" build bench/report.sx -o .sx-tmp/report
.sx-tmp/report --board codec bench/grpc/results/codec.jsonl
```

### small

54 bytes: six scalars and a string of 25 bytes.

| implementation | decode | time | against sx | encode | time | against sx |
|---|---|---:|---:|---|---:|---:|
| **sx** | `█████▏` | **31.4 ns** | **sx** | `██████▏` | **22.8 ns** | **sx** |
| upb | `███████▌` | 46.2 ns | +14.8 ns | `████████████▊` | 47.6 ns | +24.9 ns |
| upb-alias | `███████▍` | 45.2 ns | +13.8 ns |  | — |  |
| upb-fasttable | `█████` | 30.4 ns | **−1.0 ns** |  | — |  |
| upb-fasttable-alias | `████▋` | 28.3 ns | **−3.1 ns** |  | — |  |
| protobuf-cpp | `██████████████` | 86.0 ns | +54.6 ns | `████` | 15.0 ns | **−7.7 ns** |
| prost | `███████▉` | 47.8 ns | +16.4 ns | `████▌` | 16.7 ns | **−6.0 ns** |
| protobuf-go | `████████████████████████` | 147 ns | +115 ns | `████████████████████████` | 89.9 ns | +67.2 ns |
| vtprotobuf | `████████████▋` | 77.0 ns | +45.7 ns | `███▊` | 14.0 ns | **−8.8 ns** |
| vtprotobuf-unsafe | `█████████▍` | 57.6 ns | +26.2 ns |  | — |  |

### nested

223 bytes: two Branch and eight repeated Branch, each with a Leaf.

| implementation | decode | time | against sx | encode | time | against sx |
|---|---|---:|---:|---|---:|---:|
| **sx** | `████▍` | **328 ns** | **sx** | `███████▍` | **278 ns** | **sx** |
| upb | `█████▉` | 434 ns | +106 ns | `██████████▏` | 383 ns | +105 ns |
| upb-alias | `█████▋` | 417 ns | +89.2 ns |  | — |  |
| upb-fasttable | `████▏` | 307 ns | **−20.9 ns** |  | — |  |
| upb-fasttable-alias | `███▋` | 270 ns | **−57.6 ns** |  | — |  |
| protobuf-cpp | `█████████` | 663 ns | +335 ns | `████▋` | 173 ns | **−105 ns** |
| prost | `███████` | 521 ns | +193 ns | `████████▏` | 308 ns | +29.5 ns |
| protobuf-go | `████████████████████████` | 1,778 ns | +1,450 ns | `████████████████████████` | 905 ns | +627 ns |
| vtprotobuf | `█████████████▋` | 1,005 ns | +677 ns | `████▉` | 186 ns | **−92.2 ns** |
| vtprotobuf-unsafe | `███████████▉` | 879 ns | +551 ns |  | — |  |

### numbers

3,672 bytes: four packed fields, 1,024 numbers.

| implementation | decode | time | against sx | encode | time | against sx |
|---|---|---:|---:|---|---:|---:|
| **sx** | `██████████████▎` | **2,193 ns** | **sx** | `███████████████▉` | **2,207 ns** | **sx** |
| upb | `█████████████████▏` | 2,626 ns | +432 ns | `██████████▎` | 1,413 ns | **−794 ns** |
| upb-alias | `█████████████████▏` | 2,625 ns | +432 ns |  | — |  |
| upb-fasttable | `█████████████████` | 2,614 ns | +421 ns |  | — |  |
| upb-fasttable-alias | `█████████████████` | 2,613 ns | +420 ns |  | — |  |
| protobuf-cpp | `████████████` | 1,843 ns | **−350 ns** | `███████████▋` | 1,617 ns | **−590 ns** |
| prost | `██████████████████▎` | 2,801 ns | +608 ns | `████████████████████▉` | 2,888 ns | +681 ns |
| protobuf-go | `███████████████████████▊` | 3,645 ns | +1,452 ns | `████████████████████████` | 3,327 ns | +1,119 ns |
| vtprotobuf | `████████████████████████` | 3,674 ns | +1,480 ns | `████████████████████▉` | 2,900 ns | +693 ns |
| vtprotobuf-unsafe | `████████████████████████` | 3,679 ns | +1,486 ns |  | — |  |

### strings

4,523 bytes: 128 strings of 1 to 64 bytes.

| implementation | decode | time | against sx | encode | time | against sx |
|---|---|---:|---:|---|---:|---:|
| **sx** | `█████▎` | **1,342 ns** | **sx** | `████▌` | **395 ns** | **sx** |
| upb | `█████▌` | 1,391 ns | +49.1 ns | `███▉` | 348 ns | **−47.2 ns** |
| upb-alias | `████▌` | 1,154 ns | **−187 ns** |  | — |  |
| upb-fasttable | `████▎` | 1,070 ns | **−271 ns** |  | — |  |
| upb-fasttable-alias | `███▏` | 795 ns | **−547 ns** |  | — |  |
| protobuf-cpp | `████████████████▊` | 4,257 ns | +2,915 ns | `███████████▌` | 1,022 ns | +628 ns |
| prost | `████████████████▋` | 4,218 ns | +2,876 ns | `███████▊` | 692 ns | +298 ns |
| protobuf-go | `████████████████████████` | 6,111 ns | +4,770 ns | `████████████████████████` | 2,134 ns | +1,739 ns |
| vtprotobuf | `████████████████▋` | 4,244 ns | +2,902 ns | `██████` | 535 ns | +140 ns |
| vtprotobuf-unsafe | `███████` | 1,787 ns | +445 ns |  | — |  |

### large

114,754 bytes: a Small, 1,000 Records and 16 KiB of bytes.

| implementation | decode | time | against sx | encode | time | against sx |
|---|---|---:|---:|---|---:|---:|
| **sx** | `███████▊` | **108 µs** | **sx** | `██████▉` | **53.1 µs** | **sx** |
| upb | `████████▎` | 113 µs | +5.8 µs | `██████████▌` | 81.2 µs | +28.1 µs |
| upb-alias | `███████▉` | 109 µs | same |  | — |  |
| upb-fasttable | `██████▋` | 92.0 µs | **−15.6 µs** |  | — |  |
| upb-fasttable-alias | `██████▏` | 84.8 µs | **−22.7 µs** |  | — |  |
| protobuf-cpp | `█████████▎` | 129 µs | +21.2 µs | `██████▋` | 51.8 µs | same |
| prost | `██████████████▊` | 204 µs | +96.8 µs | `████████▊` | 67.7 µs | +14.6 µs |
| protobuf-go | `████████████████████████` | 332 µs | +224 µs | `████████████████████████` | 186 µs | +133 µs |
| vtprotobuf | `█████████████████▎` | 239 µs | +132 µs | `██████▉` | 53.7 µs | same |
| vtprotobuf-unsafe | `█████████████▏` | 182 µs | +74.3 µs |  | — |  |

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

```sh
SX_STDLIB_PATH="$PWD/library" "${SX_BIN:-bin/sx}" build bench/report.sx -o .sx-tmp/report
.sx-tmp/report --board calls bench/grpc/results/call.jsonl
```

### unary pingpong

1 in flight: one HTTP/2 stream for each call.

| implementation | h2c on 1 core | calls/s | against sx | h2c on 4 cores | calls/s | against sx | TLS on 1 core | calls/s | against sx | TLS on 4 cores | calls/s | against sx |
|---|---|---:|---:|---|---:|---:|---|---:|---:|---|---:|---:|
| **sx** |  | not measured |  |  | not measured |  |  | not measured |  |  | not measured |  |
| cpp-cq | `█████████▎` | 16.6 k/s |  | `█████▉` | 10.6 k/s |  | `████████▉` | 15.0 k/s |  | `█████▉` | 10.0 k/s |  |
| cpp-callback | `██████████▌` | 18.7 k/s |  | `███████▍` | 13.4 k/s |  | `█████████▋` | 16.2 k/s |  | `██████▉` | 11.8 k/s |  |
| tonic | `████████████` | 21.4 k/s |  | `████████████` | 21.9 k/s |  | `████████████` | 20.3 k/s |  | `████████████` | 20.7 k/s |  |
| go | `██████████▌` | 18.8 k/s |  | `█████████` | 16.4 k/s |  | `██████████▉` | 18.4 k/s |  | `█████████▎` | 15.8 k/s |  |

### stream pingpong

1 in flight: one message and its answer on an open stream.

| implementation | h2c on 1 core | calls/s | against sx | h2c on 4 cores | calls/s | against sx | TLS on 1 core | calls/s | against sx | TLS on 4 cores | calls/s | against sx |
|---|---|---:|---:|---|---:|---:|---|---:|---:|---|---:|---:|
| **sx** |  | not measured |  |  | not measured |  |  | not measured |  |  | not measured |  |
| cpp-cq | `█████████▎` | 18.6 k/s |  | `██████▌` | 12.0 k/s |  | `████████▋` | 16.5 k/s |  | `██████▎` | 10.7 k/s |  |
| cpp-callback | `██████████▍` | 20.7 k/s |  | `███████▊` | 14.4 k/s |  | `█████████▌` | 18.1 k/s |  | `████████` | 13.8 k/s |  |
| tonic | `████████████` | 24.0 k/s |  | `████████████` | 22.3 k/s |  | `████████████` | 22.9 k/s |  | `████████████` | 20.6 k/s |  |
| go | `███████████▏` | 22.4 k/s |  | `███████████▊` | 21.9 k/s |  | `███████████▍` | 21.8 k/s |  | `███████████▉` | 20.4 k/s |  |

### unary saturated

128 in flight: 8 calls on each of 16 connections.

| implementation | h2c on 1 core | calls/s | against sx | h2c on 4 cores | calls/s | against sx | TLS on 1 core | calls/s | against sx | TLS on 4 cores | calls/s | against sx |
|---|---|---:|---:|---|---:|---:|---|---:|---:|---|---:|---:|
| **sx** |  | not measured |  |  | not measured |  |  | not measured |  |  | not measured |  |
| cpp-cq | `████▋` | 63.5 k/s |  | `██████▊` | 224 k/s |  | `███▊` | 47.5 k/s |  | `█████▌` | 176 k/s |  |
| cpp-callback | `█████▎` | 71.3 k/s |  | `███████▍` | 245 k/s |  | `████▎` | 54.1 k/s |  | `██████` | 194 k/s |  |
| tonic | `████████████` | 163 k/s |  | `████████████` | 400 k/s |  | `████████████` | 151 k/s |  | `████████████` | 384 k/s |  |
| go | `█████████▏` | 124 k/s |  | `███████▍` | 246 k/s |  | `█████████▍` | 118 k/s |  | `███████` | 224 k/s |  |

### stream saturated

128 in flight: 8 streams on each of 16 connections.

| implementation | h2c on 1 core | calls/s | against sx | h2c on 4 cores | calls/s | against sx | TLS on 1 core | calls/s | against sx | TLS on 4 cores | calls/s | against sx |
|---|---|---:|---:|---|---:|---:|---|---:|---:|---|---:|---:|
| **sx** |  | not measured |  |  | not measured |  |  | not measured |  |  | not measured |  |
| cpp-cq | `██▋` | 101 k/s |  | `████▏` | 300 k/s |  | `██` | 68.3 k/s |  | `███▍` | 227 k/s |  |
| cpp-callback | `███▍` | 128 k/s |  | `█████▏` | 372 k/s |  | `██▍` | 83.3 k/s |  | `████` | 270 k/s |  |
| tonic | `██████████▍` | 392 k/s |  | `████████████` | 877 k/s |  | `██████████` | 353 k/s |  | `████████████` | 811 k/s |  |
| go | `████████████` | 456 k/s |  | `██████████▋` | 777 k/s |  | `████████████` | 422 k/s |  | `███████████` | 746 k/s |  |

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
channels, each call on a fiber of one `io.Evented` on one thread. The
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
SX_STDLIB_PATH="$PWD/library" "${SX_BIN:-bin/sx}" build bench/report.sx -o .sx-tmp/report
.sx-tmp/report --board client bench/grpc/results/call-clients.jsonl
.sx-tmp/report --clients bench/grpc/results/call-clients.jsonl
```

The lines of `results/call-clients.jsonl` are from 2026-11-21, in a new VM
from the same `machine.yaml` on the host of the tables above. Each client
ran three times in each cell, one client after the other. In the first run,
other processes of the host used more than 3 cores in the windows of five
cells, and those cells ran again for both clients. No run in the file saw
more than 3 cores of other load. The client CPU is the user and system time
of the client process in the window, divided by the calls. The server
columns are as in the tables above.

### cpp-cq

gRPC C++, completion-queue API.

| implementation | h2c on 1 core | client CPU | against sx | h2c on 4 cores | client CPU | against sx | TLS on 1 core | client CPU | against sx | TLS on 4 cores | client CPU | against sx |
|---|---|---:|---:|---|---:|---:|---|---:|---:|---|---:|---:|
| **sx** | `█████████` | **12.8 µs** | **sx** | `████████▊` | **12.7 µs** | **sx** | `█████████▊` | **15.3 µs** | **sx** | `██████████▏` | **15.6 µs** | **sx** |
| loadgen | `████████████` | 16.9 µs | +4.1 µs | `████████████` | 17.4 µs | +4.7 µs | `████████████` | 18.7 µs | +3.4 µs | `████████████` | 18.4 µs | +2.8 µs |

### cpp-callback

gRPC C++, callback API.

| implementation | h2c on 1 core | client CPU | against sx | h2c on 4 cores | client CPU | against sx | TLS on 1 core | client CPU | against sx | TLS on 4 cores | client CPU | against sx |
|---|---|---:|---:|---|---:|---:|---|---:|---:|---|---:|---:|
| **sx** | `█████████▋` | **12.6 µs** | **sx** | `█████████▉` | **14.5 µs** | **sx** | `█████████▉` | **13.2 µs** | **sx** | `██████████▎` | **16.4 µs** | **sx** |
| loadgen | `████████████` | 15.8 µs | +3.1 µs | `████████████` | 17.6 µs | +3.2 µs | `████████████` | 16.1 µs | +2.9 µs | `████████████` | 19.1 µs | +2.7 µs |

### tonic

Rust, multi-thread tokio runtime.

| implementation | h2c on 1 core | client CPU | against sx | h2c on 4 cores | client CPU | against sx | TLS on 1 core | client CPU | against sx | TLS on 4 cores | client CPU | against sx |
|---|---|---:|---:|---|---:|---:|---|---:|---:|---|---:|---:|
| **sx** | `████████▉` | **12.1 µs** | **sx** | `█████████▋` | **12.8 µs** | **sx** | `██████████` | **14.1 µs** | **sx** | `██████████▏` | **13.9 µs** | **sx** |
| loadgen | `████████████` | 16.3 µs | +4.2 µs | `████████████` | 15.9 µs | +3.1 µs | `████████████` | 17.0 µs | +2.9 µs | `████████████` | 16.6 µs | +2.7 µs |

### go

grpc-go.

| implementation | h2c on 1 core | client CPU | against sx | h2c on 4 cores | client CPU | against sx | TLS on 1 core | client CPU | against sx | TLS on 4 cores | client CPU | against sx |
|---|---|---:|---:|---|---:|---:|---|---:|---:|---|---:|---:|
| **sx** | `█████████▎` | **13.4 µs** | **sx** | `█████████` | **14.0 µs** | **sx** | `██████████▌` | **16.5 µs** | **sx** | `██████████▎` | **17.3 µs** | **sx** |
| loadgen | `████████████` | 17.5 µs | +4.0 µs | `████████████` | 18.7 µs | +4.8 µs | `████████████` | 18.8 µs | +2.3 µs | `████████████` | 20.3 µs | +2.9 µs |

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
SX_STDLIB_PATH="$PWD/library" "${SX_BIN:-bin/sx}" build bench/report.sx -o .sx-tmp/report
.sx-tmp/report --board client-streams bench/grpc/results/call-streams.jsonl
.sx-tmp/report --clients bench/grpc/results/call-streams.jsonl
```

The lines of `results/call-streams.jsonl` are from 2026-11-21, in a new VM
from the same `machine.yaml` on the Apple M2 Max host of the tables above.
Each client ran three times in each cell, one client after the other. Other
processes of the host used 1.1 cores at the median of the run, 2 cores at the
90th percentile and at most 6.5 cores. `hostload.py` names two runs of the
file that saw more than 3 cores. With 128 calls in flight, the sx client runs
on one thread, and the load generator on 4.

#### stream pingpong

1 in flight: one message and its answer on an open stream.

| implementation | tonic over h2c | calls/s | against sx | tonic over TLS | calls/s | against sx | go over h2c | calls/s | against sx | go over TLS | calls/s | against sx |
|---|---|---:|---:|---|---:|---:|---|---:|---:|---|---:|---:|
| **sx** | `████████████` | **26.0 k/s** | **sx** | `███████████▉` | **23.9 k/s** | **sx** | `████████████` | **23.7 k/s** | **sx** | `████████████` | **23.5 k/s** | **sx** |
| loadgen | `███████████` | 23.8 k/s | −2.2 k/s | `████████████` | 24.1 k/s | same | `███████████` | 21.8 k/s | −1.9 k/s | `███████████▍` | 22.3 k/s | −1.3 k/s |

#### unary saturated

128 in flight: 8 calls on each of 16 connections.

| implementation | tonic over h2c | calls/s | against sx | tonic over TLS | calls/s | against sx | go over h2c | calls/s | against sx | go over TLS | calls/s | against sx |
|---|---|---:|---:|---|---:|---:|---|---:|---:|---|---:|---:|
| **sx** | `████████████` | **157 k/s** | **sx** | `████████████` | **149 k/s** | **sx** | `████████████` | **116 k/s** | **sx** | `███████████▍` | **102 k/s** | **sx** |
| loadgen | `███████████▋` | 153 k/s | same | `███████████▋` | 145 k/s | same | `███████████▉` | 114 k/s | same | `████████████` | 108 k/s | **+6.1 k/s** |

#### stream saturated

128 in flight: 8 streams on each of 16 connections.

| implementation | tonic over h2c | calls/s | against sx | tonic over TLS | calls/s | against sx | go over h2c | calls/s | against sx | go over TLS | calls/s | against sx |
|---|---|---:|---:|---|---:|---:|---|---:|---:|---|---:|---:|
| **sx** | `████████████` | **361 k/s** | **sx** | `█████████` | **242 k/s** | **sx** | `███████████▏` | **375 k/s** | **sx** | `████████▊` | **277 k/s** | **sx** |
| loadgen | `███████████▏` | 334 k/s | −26.6 k/s | `████████████` | 324 k/s | **+82.8 k/s** | `████████████` | 404 k/s | **+28.7 k/s** | `████████████` | 379 k/s | **+101 k/s** |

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

## x86-64

The fiber switch of `std/sched` has an x86-64 form, so the sx server and the
sx client also run on x86-64 Linux. The cells of this section are from
2026-11-23, on one x86-64 Linux machine, with sx of commit a33a8adf.
`results/codec-x86-64.jsonl`, `results/call-x86-64.jsonl` and
`results/call-clients-x86-64.jsonl` hold their lines. Compare them with each
other, not with the tables of the aarch64 VM above.

| | |
|---|---|
| host | Intel Core i9-12900K (8 performance cores with 2 threads each, 8 efficiency cores), 64 GiB, Arch Linux, Linux 6.18.3-arch1-1 |
| machine | a container from `machine-x86-64.Dockerfile`: Docker 29.1.3, Ubuntu 26.04.1 LTS, glibc 2.43, on the kernel of the host |
| C and C++ compiler | clang 21.1.8, CMake 4.2.3 (`Release`: `-O3 -DNDEBUG`) |
| Go, Rust and the libraries | the versions of [Versions](#versions), from `setup.sh` and `Cargo.lock` |
| sx | commit a33a8adf, built for `x86_64-linux-gnu` with `--self-contained --opt 3` by a compiler that the container built with zig 0.16.0 and LLVM 22.1.2 |

The codec runs are as in [Codec benchmark](#codec-benchmark). The call runs
are as in [Call benchmark](#call-benchmark), with these changes:

- A server on all cores runs on CPUs 0, 2, 4 and 6. The load generator and
  the sx client run on CPUs 8, 10, 12 and 14. Each of these CPUs is one
  thread of a performance core of its own. A server on one core runs on
  CPU 0.
- The codec run came first. The server cells ran next: three time passes,
  then the allocation pass. The client cells ran last: three time passes.
- The client cells use one server core and the servers cpp-callback, tonic
  and go. In each cell, the load generator ran first and the sx client
  second.

The host is a desktop. During the runs, a game and the desktop session used
about 1.5 cores. During the call runs, `hostload.sh` gave 1.6 cores of other
load at the median of its samples, 2.4 cores at the 90th percentile and 3.7
cores at most. `hostload.py` named 13 runs of the server cells and 5 cells of
the client cells, which ran again (both clients of each named client cell).
Three of the second runs were named again, and ran a third time. No run in
the files saw more than 3 cores of other load. The files hold the last run of
each. The runs of a server cell differ by 7.7% at most, and those of a client
cell by 5.5% at most.

### Codec

Decode, ns for one message (median of the runs):

| shape | bytes | upb | upb-alias | upb-fasttable | upb-fasttable-alias | protobuf-cpp | prost | protobuf-go | vtprotobuf | vtprotobuf-unsafe | sx |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| small | 54 | 42.0 | 40.0 | 25.9 | 23.9 | 62.7 | 46.8 | 145 | 59.8 | 47.8 | **15.4** |
| nested | 223 | 415 | 395 | 293 | 256 | 403 | 516 | 1,583 | 830 | 724 | **210** |
| numbers | 3,672 | 2,540 | 2,527 | 2,822 | 2,795 | **1,217** | 2,382 | 3,609 | 3,540 | 3,532 | 1,806 |
| strings | 4,523 | 1,416 | 1,191 | 1,054 | 830 | 4,198 | 3,398 | 5,450 | 3,459 | 1,609 | **748** |
| large | 114,754 | 104,300 | 100,184 | 83,115 | 76,793 | 116,124 | 210,703 | 318,301 | 212,802 | 158,945 | **71,474** |

Encode, ns for one message (median of the runs):

| shape | bytes | upb | protobuf-cpp | prost | protobuf-go | vtprotobuf | sx |
|---|---:|---:|---:|---:|---:|---:|---:|
| small | 54 | 40.1 | 14.0 | 13.1 | 89.7 | 12.0 | **8.6** |
| nested | 223 | 336 | 168 | 289 | 951 | 149 | **103** |
| numbers | 3,672 | 2,841 | 1,671 | 2,485 | 2,769 | 2,363 | **1,256** |
| strings | 4,523 | 328 | 1,067 | 395 | 2,078 | 466 | **308** |
| large | 114,754 | 85,094 | 44,575 | 70,423 | 176,146 | 51,356 | **25,199** |

### Servers

Unary calls, pingpong, 1 in flight:

| transport | cores | server | calls/s | spread | p50 µs | p99 µs | CPU µs/call | allocs/call | bytes/call | peak RSS MiB |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| h2c | 1 | cpp-cq | 43,763 | 0% | 21.3 | 40.5 | 18.10 | 40.0 | 21,040 | 15.9 |
| h2c | 1 | cpp-callback | 44,869 | 2% | 21.3 | 36.4 | 20.73 | 48.0 | 21,921 | 14.4 |
| h2c | 1 | tonic | 86,084 | 4% | 11.0 | 16.4 | 5.97 | 35.0 | 22,533 | 4.4 |
| h2c | 1 | go | 52,805 | 2% | 17.4 | 42.2 | 13.45 | 55.9 | 3,742 | 23.6 |
| h2c | 1 | sx | 111,355 | 2% | 8.5 | 13.3 | 3.86 | 11.0 | 99,125 | 3.0 |
| h2c | 4 | cpp-cq | 45,672 | 4% | 20.7 | 41.6 | 20.49 | 40.0 | 21,040 | 19.9 |
| h2c | 4 | cpp-callback | 48,556 | 5% | 19.6 | 32.7 | 25.58 | 48.0 | 21,921 | 14.1 |
| h2c | 4 | tonic | 86,291 | 2% | 11.0 | 16.8 | 6.05 | 35.0 | 22,533 | 4.6 |
| h2c | 4 | go | 47,320 | 2% | 19.9 | 40.8 | 26.12 | 55.9 | 3,776 | 23.5 |
| h2c | 4 | sx | 111,513 | 1% | 8.5 | 13.2 | 3.93 | 11.0 | 99,125 | 4.8 |
| tls | 1 | cpp-cq | 35,933 | 1% | 26.2 | 47.4 | 22.60 | 42.1 | 21,546 | 17.4 |
| tls | 1 | cpp-callback | 37,542 | 1% | 25.4 | 44.3 | 25.09 | 50.1 | 22,427 | 16.0 |
| tls | 1 | tonic | 80,196 | 2% | 11.9 | 18.0 | 6.38 | 38.0 | 22,815 | 6.0 |
| tls | 1 | go | 49,738 | 1% | 18.4 | 45.0 | 14.07 | 55.9 | 3,742 | 22.2 |
| tls | 1 | sx | 96,511 | 1% | 9.9 | 14.6 | 5.18 | 11.0 | 99,125 | 3.4 |
| tls | 4 | cpp-cq | 37,122 | 2% | 25.4 | 61.9 | 24.95 | 42.1 | 21,546 | 21.6 |
| tls | 4 | cpp-callback | 38,976 | 3% | 24.4 | 41.8 | 30.02 | 50.1 | 22,427 | 16.0 |
| tls | 4 | tonic | 79,782 | 1% | 11.9 | 17.8 | 6.57 | 38.0 | 22,815 | 5.8 |
| tls | 4 | go | 44,967 | 1% | 21.0 | 42.1 | 27.71 | 55.9 | 3,769 | 23.7 |
| tls | 4 | sx | 96,174 | 2% | 9.9 | 14.8 | 5.22 | 11.0 | 99,125 | 5.2 |

Stream calls, pingpong, 1 in flight:

| transport | cores | server | calls/s | spread | p50 µs | p99 µs | CPU µs/call | allocs/call | bytes/call | peak RSS MiB |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| h2c | 1 | cpp-cq | 61,110 | 3% | 15.4 | 28.3 | 12.37 | 20.0 | 1,772 | 15.1 |
| h2c | 1 | cpp-callback | 67,632 | 4% | 14.6 | 21.9 | 13.57 | 24.0 | 1,996 | 13.8 |
| h2c | 1 | tonic | 136,603 | 5% | 6.9 | 11.0 | 3.51 | 1.0 | 25 | 4.5 |
| h2c | 1 | go | 95,673 | 1% | 9.7 | 17.5 | 6.63 | 14.0 | 480 | 21.3 |
| h2c | 1 | sx | 150,726 | 0% | 6.4 | 9.7 | 3.09 | 0.0 | 0 | 3.0 |
| h2c | 4 | cpp-cq | 62,619 | 4% | 15.3 | 26.1 | 15.20 | 20.0 | 1,772 | 19.6 |
| h2c | 4 | cpp-callback | 72,686 | 1% | 13.3 | 21.2 | 16.34 | 24.0 | 1,996 | 13.9 |
| h2c | 4 | tonic | 114,685 | 1% | 8.4 | 13.2 | 7.74 | 1.0 | 25 | 4.5 |
| h2c | 4 | go | 77,310 | 0% | 12.3 | 19.7 | 13.48 | 14.0 | 483 | 23.0 |
| h2c | 4 | sx | 151,416 | 1% | 6.3 | 9.8 | 3.12 | 0.0 | 0 | 4.8 |
| tls | 1 | cpp-cq | 48,012 | 2% | 19.7 | 35.0 | 16.37 | 22.0 | 2,199 | 16.8 |
| tls | 1 | cpp-callback | 52,329 | 1% | 18.4 | 30.5 | 17.70 | 26.1 | 2,423 | 15.6 |
| tls | 1 | tonic | 122,222 | 3% | 7.8 | 12.3 | 3.90 | 3.0 | 183 | 5.9 |
| tls | 1 | go | 86,400 | 0% | 10.8 | 20.2 | 7.36 | 14.0 | 480 | 22.0 |
| tls | 1 | sx | 126,904 | 0% | 7.5 | 11.6 | 4.29 | 0.0 | 0 | 3.3 |
| tls | 4 | cpp-cq | 48,004 | 3% | 19.9 | 35.0 | 19.33 | 22.1 | 2,199 | 21.4 |
| tls | 4 | cpp-callback | 55,251 | 1% | 17.5 | 30.4 | 20.34 | 26.1 | 2,423 | 15.7 |
| tls | 4 | tonic | 102,111 | 3% | 9.4 | 15.3 | 8.44 | 3.0 | 183 | 5.9 |
| tls | 4 | go | 69,682 | 6% | 13.6 | 22.5 | 14.27 | 14.0 | 487 | 23.8 |
| tls | 4 | sx | 123,814 | 7% | 7.5 | 12.6 | 4.39 | 0.0 | 0 | 5.2 |

Unary calls, saturated, 128 in flight:

| transport | cores | server | calls/s | spread | p50 µs | p99 µs | CPU µs/call | allocs/call | bytes/call | peak RSS MiB |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| h2c | 1 | cpp-cq | 60,611 | 1% | 2,187.3 | 3,414.0 | 15.54 | 39.5 | 20,966 | 44.8 |
| h2c | 1 | cpp-callback | 97,336 | 1% | 1,003.5 | 6,946.8 | 9.39 | 46.9 | 21,793 | 18.5 |
| h2c | 1 | tonic | 209,840 | 3% | 620.0 | 935.4 | 4.18 | 35.0 | 22,625 | 5.8 |
| h2c | 1 | go | 130,278 | 1% | 901.6 | 2,054.1 | 7.46 | 54.2 | 3,759 | 21.2 |
| h2c | 1 | sx | 841,568 | 4% | 150.3 | 214.4 | 1.09 | 11.0 | 99,128 | 4.7 |
| h2c | 4 | cpp-cq | 281,326 | 0% | 398.3 | 1,461.2 | 12.06 | 38.8 | 20,921 | 33.8 |
| h2c | 4 | cpp-callback | 330,833 | 1% | 144.1 | 3,758.1 | 10.57 | 46.8 | 21,787 | 19.2 |
| h2c | 4 | tonic | 629,502 | 1% | 196.6 | 440.3 | 5.74 | 35.0 | 22,626 | 6.6 |
| h2c | 4 | go | 352,347 | 1% | 297.2 | 1,203.2 | 10.20 | 54.4 | 3,860 | 27.5 |
| h2c | 4 | sx | 1,668,384 | 6% | 70.8 | 131.8 | 1.22 | 11.0 | 99,126 | 6.8 |
| tls | 1 | cpp-cq | 47,992 | 2% | 2,846.7 | 5,042.2 | 19.84 | 41.9 | 21,496 | 49.0 |
| tls | 1 | cpp-callback | 73,599 | 2% | 1,257.5 | 9,814.0 | 12.69 | 49.0 | 22,294 | 22.6 |
| tls | 1 | tonic | 194,415 | 0% | 671.2 | 1,018.9 | 4.56 | 37.4 | 22,896 | 7.4 |
| tls | 1 | go | 124,077 | 3% | 923.6 | 2,103.3 | 7.85 | 54.2 | 3,763 | 24.3 |
| tls | 1 | sx | 600,485 | 5% | 207.5 | 388.1 | 1.56 | 11.0 | 99,131 | 5.9 |
| tls | 4 | cpp-cq | 220,825 | 2% | 527.9 | 1,645.6 | 15.67 | 40.7 | 21,403 | 35.9 |
| tls | 4 | cpp-callback | 265,610 | 2% | 208.9 | 3,739.6 | 13.67 | 48.8 | 22,267 | 21.5 |
| tls | 4 | tonic | 587,716 | 4% | 212.6 | 476.2 | 6.16 | 37.3 | 22,901 | 8.8 |
| tls | 4 | go | 317,544 | 3% | 327.2 | 1,322.0 | 11.21 | 54.5 | 3,889 | 28.4 |
| tls | 4 | sx | 1,617,846 | 4% | 67.6 | 143.4 | 1.71 | 11.0 | 99,126 | 8.0 |

Stream calls, saturated, 128 in flight:

| transport | cores | server | calls/s | spread | p50 µs | p99 µs | CPU µs/call | allocs/call | bytes/call | peak RSS MiB |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| h2c | 1 | cpp-cq | 113,361 | 2% | 1,166.3 | 1,944.6 | 7.99 | 18.5 | 1,609 | 19.3 |
| h2c | 1 | cpp-callback | 170,182 | 0% | 584.7 | 4,012.0 | 5.10 | 22.9 | 1,895 | 17.9 |
| h2c | 1 | tonic | 550,363 | 1% | 273.2 | 340.5 | 1.45 | 1.0 | 80 | 7.2 |
| h2c | 1 | go | 516,636 | 0% | 201.7 | 1,105.9 | 1.78 | 12.3 | 456 | 23.5 |
| h2c | 1 | sx | 2,330,951 | 3% | 49.7 | 80.6 | 0.33 | 0.0 | 0 | 6.2 |
| h2c | 4 | cpp-cq | 482,184 | 1% | 214.9 | 981.5 | 6.91 | 18.4 | 1,602 | 23.8 |
| h2c | 4 | cpp-callback | 575,966 | 1% | 179.8 | 1,052.7 | 6.10 | 22.8 | 1,900 | 18.1 |
| h2c | 4 | tonic | 1,513,698 | 0% | 82.3 | 189.1 | 2.15 | 1.0 | 83 | 7.4 |
| h2c | 4 | go | 1,141,028 | 2% | 91.4 | 568.3 | 2.88 | 12.3 | 467 | 25.6 |
| h2c | 4 | sx | 5,027,947 | 3% | 24.6 | 38.3 | 0.45 | 0.0 | 0 | 8.2 |
| tls | 1 | cpp-cq | 77,123 | 3% | 1,781.8 | 2,713.6 | 12.06 | 20.9 | 2,057 | 22.2 |
| tls | 1 | cpp-callback | 113,292 | 3% | 824.3 | 6,475.8 | 7.98 | 24.9 | 2,351 | 21.5 |
| tls | 1 | tonic | 489,086 | 1% | 308.7 | 378.6 | 1.66 | 1.9 | 226 | 8.9 |
| tls | 1 | go | 488,267 | 1% | 207.1 | 1,156.1 | 1.90 | 12.3 | 456 | 23.8 |
| tls | 1 | sx | 1,366,048 | 1% | 91.8 | 134.8 | 0.64 | 0.0 | 0 | 7.4 |
| tls | 4 | cpp-cq | 346,409 | 0% | 335.4 | 1,025.0 | 9.80 | 20.1 | 1,991 | 26.9 |
| tls | 4 | cpp-callback | 418,168 | 2% | 246.8 | 1,357.8 | 8.68 | 24.5 | 2,324 | 22.0 |
| tls | 4 | tonic | 1,358,004 | 4% | 91.1 | 210.2 | 2.45 | 2.2 | 234 | 9.1 |
| tls | 4 | go | 1,102,294 | 3% | 94.8 | 584.7 | 3.00 | 12.3 | 464 | 26.3 |
| tls | 4 | sx | 4,315,807 | 8% | 28.2 | 53.9 | 0.75 | 0.0 | 0 | 9.2 |

### Clients

Unary calls, pingpong, 1 in flight, by client:

| transport | cores | server | client | calls/s | spread | p50 µs | p99 µs | client CPU µs/call | server CPU µs/call | server allocs/call | server bytes/call |
|---|---:|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| h2c | 1 | cpp-callback | loadgen | 44,771 | 3% | 21.3 | 38.9 | 5.36 | 20.82 | – | – |
| h2c | 1 | cpp-callback | sx | 46,261 | 2% | 21.1 | 33.5 | 3.20 | 20.49 | – | – |
| h2c | 1 | tonic | loadgen | 88,393 | 4% | 10.9 | 15.8 | 4.59 | 5.88 | – | – |
| h2c | 1 | tonic | sx | 101,485 | 4% | 9.4 | 14.6 | 3.05 | 5.97 | – | – |
| h2c | 1 | go | loadgen | 51,891 | 3% | 17.5 | 42.5 | 6.21 | 13.57 | – | – |
| h2c | 1 | go | sx | 62,873 | 4% | 14.6 | 35.8 | 4.07 | 12.44 | – | – |
| tls | 1 | cpp-callback | loadgen | 37,490 | 2% | 25.4 | 44.9 | 5.65 | 25.07 | – | – |
| tls | 1 | cpp-callback | sx | 40,290 | 1% | 24.0 | 39.7 | 4.57 | 23.48 | – | – |
| tls | 1 | tonic | loadgen | 79,817 | 4% | 11.9 | 18.5 | 5.19 | 6.46 | – | – |
| tls | 1 | tonic | sx | 85,803 | 3% | 11.2 | 16.9 | 4.36 | 6.53 | – | – |
| tls | 1 | go | loadgen | 49,772 | 5% | 18.4 | 44.6 | 6.83 | 14.10 | – | – |
| tls | 1 | go | sx | 52,737 | 2% | 17.7 | 41.3 | 5.84 | 13.92 | – | – |

The sx client, unary calls, pingpong, median over its time runs:

| allocations from context.allocator per call | their bytes per call | mallocs per call | peak RSS MiB |
|---:|---:|---:|---:|
| 1.00 | 54 | 0.0000 | 2.9 |

Stream calls, pingpong, 1 in flight, by client:

| transport | cores | server | client | calls/s | spread | p50 µs | p99 µs | client CPU µs/call | server CPU µs/call | server allocs/call | server bytes/call |
|---|---:|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| h2c | 1 | cpp-callback | loadgen | 67,250 | 2% | 14.6 | 23.8 | 3.66 | 13.62 | – | – |
| h2c | 1 | cpp-callback | sx | 67,764 | 2% | 14.6 | 23.7 | 2.86 | 13.67 | – | – |
| h2c | 1 | tonic | loadgen | 140,581 | 6% | 6.9 | 9.5 | 3.13 | 3.46 | – | – |
| h2c | 1 | tonic | sx | 157,303 | 3% | 6.2 | 9.3 | 2.43 | 3.43 | – | – |
| h2c | 1 | go | loadgen | 97,053 | 2% | 9.7 | 18.0 | 4.27 | 6.62 | – | – |
| h2c | 1 | go | sx | 104,374 | 3% | 9.0 | 16.1 | 3.37 | 6.46 | – | – |
| tls | 1 | cpp-callback | loadgen | 51,670 | 3% | 18.7 | 31.1 | 4.37 | 17.96 | – | – |
| tls | 1 | cpp-callback | sx | 57,906 | 2% | 16.8 | 27.4 | 3.94 | 16.13 | – | – |
| tls | 1 | tonic | loadgen | 121,493 | 2% | 7.9 | 12.1 | 3.67 | 4.03 | – | – |
| tls | 1 | tonic | sx | 122,988 | 2% | 7.9 | 12.0 | 3.61 | 4.07 | – | – |
| tls | 1 | go | loadgen | 85,566 | 1% | 10.7 | 20.5 | 5.10 | 7.43 | – | – |
| tls | 1 | go | sx | 84,877 | 5% | 10.8 | 20.4 | 5.14 | 7.47 | – | – |

The sx client, stream calls, pingpong, median over its time runs:

| allocations from context.allocator per call | their bytes per call | mallocs per call | peak RSS MiB |
|---:|---:|---:|---:|
| 1.00 | 54 | 0.0000 | 2.9 |

Unary calls, saturated, 128 in flight, by client:

| transport | cores | server | client | calls/s | spread | p50 µs | p99 µs | client CPU µs/call | server CPU µs/call | server allocs/call | server bytes/call |
|---|---:|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| h2c | 1 | cpp-callback | loadgen | 96,182 | 0% | 939.0 | 7,688.2 | 4.66 | 9.54 | – | – |
| h2c | 1 | cpp-callback | sx | 97,019 | 1% | 1,100.0 | 8,150.0 | 3.46 | 9.40 | – | – |
| h2c | 1 | tonic | loadgen | 206,627 | 1% | 626.2 | 954.4 | 3.50 | 4.25 | – | – |
| h2c | 1 | tonic | sx | 201,654 | 1% | 644.8 | 965.1 | 2.44 | 4.32 | – | – |
| h2c | 1 | go | loadgen | 129,724 | 3% | 900.6 | 2,055.2 | 3.19 | 7.49 | – | – |
| h2c | 1 | go | sx | 132,933 | 2% | 913.5 | 2,010.0 | 1.32 | 7.36 | – | – |
| tls | 1 | cpp-callback | loadgen | 72,874 | 3% | 1,183.7 | 10,641.4 | 5.43 | 12.79 | – | – |
| tls | 1 | cpp-callback | sx | 81,176 | 5% | 1,160.0 | 9,060.0 | 4.83 | 11.43 | – | – |
| tls | 1 | tonic | loadgen | 193,080 | 4% | 673.3 | 1,022.0 | 3.89 | 4.59 | – | – |
| tls | 1 | tonic | sx | 191,380 | 0% | 688.6 | 1,020.0 | 3.06 | 4.66 | – | – |
| tls | 1 | go | loadgen | 122,704 | 4% | 922.1 | 2,148.4 | 3.36 | 7.92 | – | – |
| tls | 1 | go | sx | 123,683 | 3% | 951.7 | 2,100.0 | 1.91 | 7.91 | – | – |

The sx client, unary calls, saturated, median over its time runs:

| allocations from context.allocator per call | their bytes per call | mallocs per call | peak RSS MiB |
|---:|---:|---:|---:|
| 1.00 | 54 | 0.0000 | 5.0 |

Stream calls, saturated, 128 in flight, by client:

| transport | cores | server | client | calls/s | spread | p50 µs | p99 µs | client CPU µs/call | server CPU µs/call | server allocs/call | server bytes/call |
|---|---:|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| h2c | 1 | cpp-callback | loadgen | 168,284 | 0% | 581.6 | 4,247.6 | 3.26 | 5.15 | – | – |
| h2c | 1 | cpp-callback | sx | 168,888 | 1% | 584.9 | 4,030.0 | 2.90 | 5.10 | – | – |
| h2c | 1 | tonic | loadgen | 549,819 | 1% | 272.4 | 356.9 | 1.53 | 1.45 | – | – |
| h2c | 1 | tonic | sx | 577,930 | 0% | 261.0 | 325.5 | 1.10 | 1.41 | – | – |
| h2c | 1 | go | loadgen | 516,960 | 1% | 195.7 | 1,086.5 | 0.89 | 1.78 | – | – |
| h2c | 1 | go | sx | 515,298 | 3% | 257.6 | 1,090.0 | 0.68 | 1.79 | – | – |
| tls | 1 | cpp-callback | loadgen | 111,219 | 1% | 860.7 | 6,537.2 | 3.90 | 8.15 | – | – |
| tls | 1 | cpp-callback | sx | 134,686 | 2% | 730.8 | 5,300.0 | 3.83 | 6.68 | – | – |
| tls | 1 | tonic | loadgen | 487,291 | 1% | 310.0 | 379.1 | 1.71 | 1.66 | – | – |
| tls | 1 | tonic | sx | 500,548 | 2% | 299.3 | 416.0 | 1.59 | 1.68 | – | – |
| tls | 1 | go | loadgen | 481,594 | 2% | 211.5 | 1,202.2 | 1.04 | 1.91 | – | – |
| tls | 1 | go | sx | 473,046 | 2% | 255.1 | 1,170.0 | 1.08 | 1.96 | – | – |

The sx client, stream calls, saturated, median over its time runs:

| allocations from context.allocator per call | their bytes per call | mallocs per call | peak RSS MiB |
|---:|---:|---:|---:|
| 1.00 | 54 | 0.0000 | 4.8 |

### Reading the x86-64 numbers

- sx decodes fastest in four of the five shapes, in 0.64 to 0.93 times the
  time of the next decoder, upb with its fast-table decoder and with strings
  that point into the input. On packed numbers the protobuf C++ runtime
  decodes fastest: 1,217 ns against 1,806 ns for sx.
- sx encodes fastest in each of the five shapes, in 0.57 to 0.94 times the
  time of the next encoder. It encodes large in 25,199 ns, against 44,575 ns
  for the protobuf C++ runtime.
- The three runs of a codec cell differ by 3.1% at most, except two cells of
  upb with its fast-table decoder (3.7% and 7.1%). Those of sx differ by 1.5%
  at most. Other processes of the host used 1.5 cores at the median of the
  codec run and 1.7 cores at most.
- The sx server gives the most calls a second in each of the 16 cells. With
  one call in flight, it gives 1.04 to 1.32 times the calls of the fastest
  other server, tonic in each cell. With 128 calls in flight, it gives 2.65
  to 4.24 times.
- With 128 calls in flight, the p99 of the sx server is 0.20 to 0.38 times
  the lowest p99 of the other servers, and its processor time for one call
  0.21 to 0.38 times the lowest. With one call in flight, its p99 is 0.74 to
  0.94 times the lowest, and its processor time for one call 0.40 to 1.10
  times.
- With 128 calls in flight on 4 server cores, the sx server used 2.0 to 3.2
  of its 4 cores. In its unary cells, the load generator used 3.6 to 3.7 of
  its 4 cores. The load generator limits these cells, so the sx server can
  give more calls a second than they show.
- The sx server calls malloc 11 times for each unary call, for 99,125 to
  99,131 bytes. It calls malloc for no stream call. Its peak RSS is 3.0 to
  9.2 MiB.
- The sx client spends less processor time on a call than the load generator
  in 22 of the 24 cells. It spends more in two TLS stream cells against
  grpc-go: 5.14 against 5.10 µs with one call in flight, and 1.08 against
  1.04 µs with 128 calls in flight. It makes 0.98 to 1.21 times the calls a
  second of the load generator.
- With 128 calls in flight, the sx client runs on one thread and the load
  generator on 4. The sx client used 0.18 to 0.80 of its one core. The
  server used 0.80 to 0.98 of its one core with each of the two clients.

## Server pooling, direct HTTP/2 headers, and dynamic HPACK

This section compares the sx server and client of commit `b74f6864` against
commit `631f4b3f`. One ReleaseFast `sx` compiler built both binaries on the
host (`--target aarch64-linux-gnu --self-contained --opt 3`). Both binaries
ran interleaved in one VM from `machine.yaml` on an Apple M5 Max host
(18 cores, 64 GiB, macOS 26.7.3). Compare these two builds only with each
other, not with the M2 Max or x86-64 tables above.

Each cell ran three interleaved reps (five interleaved reps on the 4-core
saturated server cells) plus one allocation pass. `hostload.sh` logged host
CPU load during every run, and flagged pairs ran again. In the final dataset
of 192 runs, 190 runs saw at most 3 cores of other host load, and 2 baseline
runs saw 3.11 cores on the 18-core host.

### Server cells (`sx` against `loadgen`)

| transport | cores | load | kind | base calls/s | head calls/s | head / base | base CPU µs | head CPU µs | base allocs/call | head allocs/call | base bytes/call | head bytes/call | head peak RSS MiB |
|---|---:|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| h2c | 1 | pingpong | unary | 28,693 | 28,737 | 1.00 | 11.35 | 10.46 | 11.0 | 0.0 | 99,157 | 0 | 4.7 |
| h2c | 4 | pingpong | unary | 29,084 | 29,127 | 1.00 | 11.41 | 10.36 | 11.0 | 0.0 | 99,158 | 0 | 11.0 |
| tls | 1 | pingpong | unary | 29,098 | 29,300 | 1.01 | 12.44 | 11.19 | 11.0 | 0.0 | 99,158 | 0 | 4.9 |
| tls | 4 | pingpong | unary | 28,214 | 28,244 | 1.00 | 12.76 | 11.76 | 11.0 | 0.0 | 99,158 | 0 | 11.2 |
| h2c | 1 | saturated | unary | 804,163 | 999,720 | 1.24 | 1.24 | 0.98 | 11.0 | 0.0 | 99,160 | 0 | 6.5 |
| h2c | 4 | saturated | unary | 1,076,695 | 1,207,482 | 1.12 | 1.94 | 1.67 | 11.0 | 0.0 | 99,159 | 0 | 12.6 |
| tls | 1 | saturated | unary | 595,973 | 827,581 | 1.39 | 1.58 | 1.20 | 11.0 | 0.0 | 99,158 | 0 | 6.8 |
| tls | 4 | saturated | unary | 1,023,617 | 1,230,410 | 1.20 | 2.35 | 1.81 | 11.0 | 0.0 | 99,158 | 0 | 13.2 |
| h2c | 1 | pingpong | stream | 30,748 | 30,782 | 1.00 | 10.46 | 10.01 | 0.0 | 0.0 | 0 | 0 | 4.7 |
| h2c | 4 | pingpong | stream | 31,456 | 30,940 | 0.98 | 10.24 | 9.70 | 0.0 | 0.0 | 0 | 0 | 11.0 |
| tls | 1 | pingpong | stream | 30,188 | 30,340 | 1.01 | 12.03 | 10.74 | 0.0 | 0.0 | 0 | 0 | 4.9 |
| tls | 4 | pingpong | stream | 29,953 | 30,917 | 1.03 | 11.87 | 10.61 | 0.0 | 0.0 | 0 | 0 | 11.2 |
| h2c | 1 | saturated | stream | 1,658,748 | 1,742,662 | 1.05 | 0.59 | 0.57 | 0.0 | 0.0 | 0 | 0 | 7.0 |
| h2c | 4 | saturated | stream | 1,570,774 | 1,603,932 | 1.02 | 1.44 | 1.38 | 0.0 | 0.0 | 0 | 0 | 13.1 |
| tls | 1 | saturated | stream | 1,255,899 | 1,255,526 | 1.00 | 0.79 | 0.80 | 0.0 | 0.0 | 0 | 0 | 7.3 |
| tls | 4 | saturated | stream | 1,489,296 | 1,677,773 | 1.13 | 1.73 | 1.49 | 0.0 | 0.0 | 0 | 0 | 13.6 |

### Client cells (`sx` client against `tonic`, 1 server core)

| transport | load | kind | base calls/s | head calls/s | head / base | base client CPU µs | head client CPU µs | base server CPU µs | head server CPU µs |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|
| h2c | pingpong | unary | 28,034 | 27,964 | 1.00 | 9.92 | 10.16 | 13.41 | 13.37 |
| tls | pingpong | unary | 25,970 | 26,010 | 1.00 | 11.78 | 11.69 | 14.56 | 14.46 |
| h2c | saturated | unary | 194,121 | 199,805 | 1.03 | 3.06 | 3.11 | 5.14 | 5.00 |
| tls | saturated | unary | 183,234 | 187,975 | 1.03 | 3.87 | 3.81 | 5.46 | 5.31 |
| h2c | pingpong | stream | 31,107 | 30,994 | 1.00 | 9.39 | 9.55 | 10.48 | 10.58 |
| tls | pingpong | stream | 28,957 | 28,876 | 1.00 | 10.84 | 10.87 | 11.74 | 11.57 |
| h2c | saturated | stream | 513,126 | 513,505 | 1.00 | 1.54 | 1.55 | 1.95 | 1.93 |
| tls | saturated | stream | 429,780 | 431,098 | 1.00 | 2.21 | 2.24 | 2.33 | 2.32 |

- Unary server calls drop from 11.0 heap allocations (99.2 KiB) per call to 0.0 allocations per call across every unary cell.
- Saturated unary server throughput rises by 24% on 1 core over h2c, 39% on 1 core over TLS, 12% on 4 cores over h2c, and 20% on 4 cores over TLS. Server CPU per call drops by 14% to 24% on saturated unary cells and by 4% to 11% on every pingpong cell.
- Saturated unary client throughput against tonic rises by 3% over h2c and TLS because dynamic HPACK encoding shrinks request header blocks.
- An ablation on 1-core h2c saturated unary measured each step in order: pooling (`679k` to `822k/s`), direct H2 headers and fewer copies (`926k/s`), dynamic HPACK and nibble Huffman (`964k/s`), and the shared server event loop (`1,000k/s`). Larger HTTP/2 flow-control windows (1 MiB stream, 4 MiB connection) lowered throughput to `976k/s`, so the windows remain at 65,535 bytes. Vendored mbedTLS `-O2` beat `-Os` in 9 of 10 interleaved TLS stream reps (+0.95%) and 4 of 5 TLS unary reps (+0.29%), while `-O3` ran slower than `-O2`.
