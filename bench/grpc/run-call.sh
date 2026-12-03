#!/bin/bash
# Runs the call benchmark of bench/BENCH-GRPC.md on the benchmark machine,
# after bench/grpc/build.sh. Appends one JSON line for each run to the
# results file (default results/call.jsonl).
#   bash bench/grpc/run-call.sh [results file]
#
# A server runs on CPU 0 (one core) or on SERVER_CPUS (all cores). The load
# generator runs on LOADGEN_CPUS. The pingpong load keeps one call in flight
# on one connection. The saturated load keeps DEPTH calls in flight on each
# of CONNS connections. The time pass measures calls a second, latency,
# processor time and memory. The alloc pass runs again with each allocation
# counted. CLIENTS names the clients that make the calls: loadgen, the load
# generator, and sx, the client of std/grpc.sx, which keeps the calls of the
# saturated load in flight on the fibers of one thread. SX_IO names the loop
# of the sx server: uring or epoll (`--io` of server-sx). With no SX_IO the
# server picks io_uring, and epoll where the kernel refuses io_uring.
set -euo pipefail
cd "$(dirname "$0")"

ROOT=${GRPC_BENCH_ROOT:-$HOME/grpc-bench}
BIN=$ROOT/bin
OUT=${1:-results/call.jsonl}
SERVER_CPUS=${SERVER_CPUS:-0-3}
LOADGEN_CPUS=${LOADGEN_CPUS:-4-7}
LOADGEN_THREADS=${LOADGEN_THREADS:-4}
CONNS=${CONNS:-16}
DEPTH=${DEPTH:-8}
WARMUP=${WARMUP:-2}
MEASURE=${MEASURE:-5}
ALLOC_MEASURE=${ALLOC_MEASURE:-3}
REPS=${REPS:-1 2 3}
IMPLS=${IMPLS:-cpp-cq cpp-callback tonic go sx}
KINDS=${KINDS:-unary stream}
TRANSPORTS=${TRANSPORTS:-h2c tls}
CORES=${CORES:-1 all}
LOADS=${LOADS:-pingpong saturated}
PASSES=${PASSES:-time alloc}
CLIENTS=${CLIENTS:-loadgen}
PORT=50051

TLS=$ROOT/tls
if [ ! -f "$TLS/cert.pem" ]; then
    mkdir -p "$TLS"
    EC=(-newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes)
    openssl req -x509 "${EC[@]}" -days 3650 -subj /CN=bench-ca \
        -keyout "$TLS/ca-key.pem" -out "$TLS/ca.pem" 2>/dev/null
    openssl req "${EC[@]}" -subj /CN=localhost -keyout "$TLS/key.pem" -out "$TLS/cert.csr" 2>/dev/null
    printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' \
        > "$TLS/leaf.ext"
    openssl x509 -req -in "$TLS/cert.csr" -CA "$TLS/ca.pem" -CAkey "$TLS/ca-key.pem" -CAcreateserial \
        -days 3650 -extfile "$TLS/leaf.ext" -out "$TLS/cert.pem" 2>/dev/null
fi
mkdir -p "$(dirname "$OUT")"

SERVER_PID=
trap '[ -z "$SERVER_PID" ] || kill "$SERVER_PID" 2>/dev/null' EXIT

run_one() {
    local impl=$1 transport=$2 cores=$3 load=$4 kind=$5 pass=$6 rep=$7 client=$8
    local cpus=0 ncores=1
    if [ "$cores" = all ]; then
        cpus=$SERVER_CPUS
        ncores=$(taskset -c "$cpus" nproc)
    fi
    local args=(--addr "127.0.0.1:$PORT") gen=() envs=()
    if [ "$load" = pingpong ]; then
        gen+=(--conns 1 --depth 1 --threads 1)
    elif [ "$client" = loadgen ]; then
        gen+=(--conns "$CONNS" --depth "$DEPTH" --threads "$LOADGEN_THREADS")
    else
        gen+=(--conns "$CONNS" --depth "$DEPTH" --threads 1)
    fi
    if [ "$transport" = tls ]; then
        args+=(--tls-cert "$TLS/cert.pem" --tls-key "$TLS/key.pem")
        gen+=(--tls-ca "$TLS/ca.pem")
    fi
    local cmd secs=$MEASURE
    case $impl in
        cpp-cq) cmd=("$BIN/server-cpp" --api cq "${args[@]}") ;;
        cpp-callback) cmd=("$BIN/server-cpp" --api callback "${args[@]}") ;;
        tonic) cmd=("$BIN/server-tonic" "${args[@]}") ;;
        go) cmd=("$BIN/server-go" "${args[@]}") ;;
        sx) cmd=("$BIN/server-sx" --loops "$ncores" ${SX_IO:+--io "$SX_IO"} "${args[@]}") ;;
        *) echo "unknown implementation $impl" >&2; exit 2 ;;
    esac
    if [ "$pass" = alloc ]; then
        secs=$ALLOC_MEASURE
        rm -f "$ROOT/allocs"
        envs=(BENCH_ALLOC_FILE="$ROOT/allocs")
        [ "$impl" = go ] || envs+=(LD_PRELOAD="$BIN/alloc-count.so")
        gen+=(--alloc-file "$ROOT/allocs")
    fi

    env "${envs[@]}" taskset -c "$cpus" "${cmd[@]}" &
    SERVER_PID=$!
    local i
    for i in $(seq 100); do
        (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null && break
        sleep 0.1
    done
    local tags=()
    [ "$client" = loadgen ] || tags+=(--tag "client=$client")
    local gen_bin=$BIN/loadgen
    [ "$client" = loadgen ] || gen_bin=$BIN/client-$client
    taskset -c "$LOADGEN_CPUS" "$gen_bin" --addr "127.0.0.1:$PORT" --kind "$kind" \
        --warmup "$WARMUP" --seconds "$secs" --server-pid "$SERVER_PID" --msg codec/data/small.pb \
        "${gen[@]}" --tag "impl=$impl" --tag "transport=$transport" --tag "cores=$ncores" \
        --tag "load=$load" --tag "kind=$kind" --tag "pass=$pass" --tag "rep=$rep" "${tags[@]}" \
        --tag "start=$(date +%s)" | tee -a "$OUT"
    kill "$SERVER_PID"
    wait "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=
    # A server on io_uring gives its port back after it exits, once the
    # kernel tears its ring down.
    while ss -Htln "sport = :$PORT" | grep -q .; do sleep 0.01; done
}

for pass in $PASSES; do
    reps=$REPS
    [ "$pass" = alloc ] && reps=1
    for rep in $reps; do
        for transport in $TRANSPORTS; do
            for cores in $CORES; do
                for load in $LOADS; do
                    for kind in $KINDS; do
                        for impl in $IMPLS; do
                            for client in $CLIENTS; do
                                run_one "$impl" "$transport" "$cores" "$load" "$kind" "$pass" "$rep" "$client"
                            done
                        done
                    done
                done
            done
        done
    done
done
