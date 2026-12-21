#!/bin/bash
# Runs MDA2AV/HttpArena on zen for sx and the top 10 HttpArena entries, and
# writes bench/httparena/results/{latest.json,REPORT.md}. README.md says what
# each mode does and which profiles sx subscribes to.
#
#   MODE=full|sx-only|validate-only|images-only  bash bench/httparena/run-httparena-flow.sh
#   MODE=full KEEP_RESULTS=1 [SKIP_SX=1] COMPETITORS=...  for one batch of a full run
set -euo pipefail

REPO=$(cd "$(dirname "$0")/../.." && pwd)
HERE="$REPO/bench/httparena"

MODE="${MODE:-full}"
HTTPARENA_URL="${HTTPARENA_URL:-https://github.com/MDA2AV/HttpArena.git}"
HTTPARENA_SHA="${HTTPARENA_SHA:-6905cb898b7090ec471c63cbacfe06f0be42f432}"
HTTPARENA_CACHE="${HTTPARENA_CACHE:-/home/zen/.cache/sx-httparena/HttpArena}"
HTTPARENA_DIR="$HTTPARENA_CACHE"
SERVER_CPUS="${SERVER_CPUS:-0-7}"
LOADGEN_CPUS="${LOADGEN_CPUS:-8-15}"
THREADS="${THREADS:-8}"
# The database profiles (async-db, fortunes) split zen three ways: the
# server, the load generator and Postgres each get 6 CPUs, where HttpArena's
# profiles.sh names CPUs up to 127.
DB_SERVER_CPUS="${DB_SERVER_CPUS:-0-5}"
DB_LOADGEN_CPUS="${DB_LOADGEN_CPUS:-6-11}"
DB_POSTGRES_CPUS="${DB_POSTGRES_CPUS:-12-17}"
DB_THREADS="${DB_THREADS:-6}"
RUNS="${RUNS:-3}"
DURATION="${DURATION:-5s}"
# zen's ip_local_port_range (32768-60999) holds 28232 ports, fewer than the
# 32000 connections of the async profile.
ASYNC_CONNS="${ASYNC_CONNS:-24000}"
# The open-file limit of the toolbox. HttpArena's scripts give it to each server
# container. It is the fs.nr_open of the host, at most 2097152. On a systemd host
# fs.nr_open is 2^30 or more, and a process that scans or sizes a table by
# RLIMIT_NOFILE hangs or runs out of memory at that limit.
NR_OPEN=$(cat /proc/sys/fs/nr_open 2>/dev/null || echo 1048576)
NOFILE="${NOFILE:-$((NR_OPEN < 2097152 ? NR_OPEN : 2097152))}"
REBUILD_IMAGES="${REBUILD_IMAGES:-0}"
PUSH_RESULTS="${PUSH_RESULTS:-0}"
TARGET_BRANCH="${TARGET_BRANCH:-}"
DEFAULT_COMPETITORS="proa cinatra dusty-tuned genhttp-ioxide fulmine ntex actix cnetmod okena morojs"
COMPETITORS="${COMPETITORS:-$DEFAULT_COMPETITORS}"
COMPETITORS="${COMPETITORS//,/ }"
# The competitors of the report of a full run with KEEP_RESULTS=1, the
# competitors of the earlier batches included.
REPORT_COMPETITORS="${REPORT_COMPETITORS:-$DEFAULT_COMPETITORS}"
REPORT_COMPETITORS="${REPORT_COMPETITORS//,/ }"
KEEP_RESULTS="${KEEP_RESULTS:-0}"
SKIP_SX="${SKIP_SX:-0}"
CORE_PROFILES="baseline,limited-conn,json-comp,json-tls,8gbit,latency-10k,latency-1m,baseline-h2,static-h2,baseline-h2c,json-h2c,baseline-h3,static-h3,unary-grpc,unary-grpc-tls,echo-ws,echo-ws-pipeline,echo-ws-limited,async-db,fortunes,gateway-64,gateway-h3,production-stack,async"
# The held-connection profiles, last as in HttpArena's PROFILE_ORDER. HELD=1
# adds them to the core profiles. README.md says what they need of the host.
HELD_PROFILES="connections-1m-tls,connections-1m"
HELD="${HELD:-0}"
if [ "$HELD" = 1 ]; then CORE_PROFILES="$CORE_PROFILES,$HELD_PROFILES"; fi
# PROFILES is the name of an array in HttpArena's profiles.sh. The HttpArena
# scripts run in the toolbox with only the variables that `arena` passes, so
# they do not get it.
RUN_PROFILES="${PROFILES:-$CORE_PROFILES}"
NETNS=sx-arena-net
TOOLBOX_IMAGE=sx-arena-toolbox
SX="${SX:-}"
SX_COMMIT="${SX_COMMIT:-$(git -C "$REPO" rev-parse HEAD 2>/dev/null || echo unknown)}"
PUBLISH_SITE="${PUBLISH_SITE:-0}"
SAK_URL="${SAK_URL:-https://sak.swipelab.com}"
SITE_PUBLISH_TASK_ID="${SITE_PUBLISH_TASK_ID:-}"
SITE_PUBLISH_FLOW_ID="${SITE_PUBLISH_FLOW_ID:-}"
SAK_TRACKER_TOKEN="${SAK_TRACKER_TOKEN:-}"
# The seconds between two progress lines of a step that writes its output to a
# log file.
PROGRESS_EVERY="${PROGRESS_EVERY:-60}"
# The image ID of httparena-<framework> when benchmark.sh measured it, for each
# framework that has result files in $HTTPARENA_DIR/results.
IMAGE_DIGESTS="$(dirname "$HTTPARENA_DIR")/image-digests.json"
# The sx commit of the sx result files in $HTTPARENA_DIR/results.
SX_COMMIT_FILE="$(dirname "$HTTPARENA_DIR")/sx-commit"

log() { echo "[httparena $(date +%T)] $*"; }

# The quotes make ${line//"$t"/***} match the token as literal text, not as a glob.
redact() {
    local line t
    while IFS= read -r line || [ -n "$line" ]; do
        for t in "${FORGEJO_TOKEN:-}" "$SAK_TRACKER_TOKEN"; do
            if [ -n "$t" ]; then line=${line//"$t"/***}; fi
        done
        printf '%s\n' "$line"
    done
}

case "$MODE" in
    full|sx-only|validate-only|images-only) ;;
    *) echo "MODE must be full, sx-only, validate-only or images-only, not '$MODE'" >&2; exit 2 ;;
esac
for flag in KEEP_RESULTS SKIP_SX HELD; do
    case "${!flag}" in
        0|1) ;;
        *) echo "$flag must be 0 or 1, not '${!flag}'" >&2; exit 2 ;;
    esac
done
if [ "$SKIP_SX" = 1 ]; then
    if [ "$MODE" != full ] || [ "$KEEP_RESULTS" != 1 ]; then
        echo "SKIP_SX=1 needs MODE=full and KEEP_RESULTS=1" >&2; exit 2
    fi
    if [ ! -f "$SX_COMMIT_FILE" ]; then
        echo "SKIP_SX=1 needs $SX_COMMIT_FILE, which a run that measures sx writes" >&2; exit 2
    fi
    SX_COMMIT=$(cat "$SX_COMMIT_FILE")
fi

fetch_httparena() {
    mkdir -p "$(dirname "$HTTPARENA_DIR")"
    if [ ! -d "$HTTPARENA_DIR/.git" ]; then
        git init -q "$HTTPARENA_DIR"
        git -C "$HTTPARENA_DIR" remote add origin "$HTTPARENA_URL"
    fi
    if [ "$(git -C "$HTTPARENA_DIR" rev-parse -q --verify HEAD 2>/dev/null || true)" != "$HTTPARENA_SHA" ]; then
        log "fetching HttpArena $HTTPARENA_SHA"
        git -C "$HTTPARENA_DIR" fetch -q --depth 1 origin "$HTTPARENA_SHA"
        git -C "$HTTPARENA_DIR" checkout -q -f "$HTTPARENA_SHA"
    fi
    # Undo the edits of the last run before applying this run's.
    git -C "$HTTPARENA_DIR" checkout -q -f "$HTTPARENA_SHA" -- scripts
    log "HttpArena at $(git -C "$HTTPARENA_DIR" rev-parse --short HEAD)"
}

# The edits to the HttpArena scripts:
#   - each profile pins the server to SERVER_CPUS, where it asked for
#     0-31,64-95 (which zen does not have, so it got every CPU);
#   - the async profile holds ASYNC_CONNS connections;
#   - every container joins the network namespace of the toolbox instead of
#     the host's, and validate.sh publishes no port;
#   - benchmark.sh starts Postgres only when a profile of the run needs it;
#   - a result file of benchmark.sh holds each valid run in "runs";
#   - an image that exists is not built again unless REBUILD_IMAGES=1.
patch_httparena() {
    local s="$HTTPARENA_DIR/scripts"
    sed -i -e "s/0-31,64-95/$SERVER_CPUS/g" \
        -e "s/^\(    \[async\]=\"1|0|[^|]*|\)32000|/\1$ASYNC_CONNS|/" "$s/lib/profiles.sh"
    grep -q "\[async\]=\"1|0|$SERVER_CPUS|$ASYNC_CONNS|async\"" "$s/lib/profiles.sh" \
        || { echo "profiles.sh did not take the async edit" >&2; exit 1; }
    local f
    for f in "$s/benchmark.sh" "$s/validate.sh" "$s/lib/framework.sh" "$s/lib/postgres.sh" "$s/lib/redis.sh" "$s"/lib/tools/*.sh; do
        sed -i "s/--network host/--network container:$NETNS/g" "$f"
    done
    sed -i -e "s/-p \"\$PORT:8080\"/--network container:$NETNS/" \
        -e 's/docker_args+=(-p "[^"]*")/docker_args+=()/' "$s/validate.sh"
    if grep -nE -- '-p "\$[A-Z0-9_]*PORT' "$s/validate.sh"; then
        echo "validate.sh still publishes a port" >&2; exit 1
    fi
    python3 - "$s/benchmark.sh" <<'PY'
import sys
path = sys.argv[1]
text = open(path).read()
old = ('for t in async-db gateway-64 gateway-h3 production-stack fortunes; do\n'
       '    if framework_subscribes_to "$t"; then need_pg=true; break; fi\n')
new = ('for t in async-db gateway-64 gateway-h3 production-stack fortunes; do\n'
       '    if framework_subscribes_to "$t" && [[ " ${profiles_to_run[*]} " == *" $t "* ]]; then need_pg=true; break; fi\n')
if old not in text:
    sys.exit("benchmark.sh: the Postgres start is not where the edit expects it")
open(path, "w").write(text.replace(old, new, 1))
PY
    python3 - "$s/benchmark.sh" <<'PY'
import sys
path = sys.argv[1]
text = open(path).read()
edits = [
    ('    BEST_M=()\n    local run\n',
     '    BEST_M=()\n    RUN_ROWS=()\n    local run\n'),
    ('        local rps_int=${m[rps]:-0}\n', r"""        local rps_int=${m[rps]:-0}
        local run_cpr=null
        if [ -n "${CPU_ACCT_USEC:-}" ] && [ "${m[status_2xx]:-0}" -gt 0 ] 2>/dev/null; then
            run_cpr=$(awk -v c="$CPU_ACCT_USEC" -v r="${m[status_2xx]}" 'BEGIN{printf "%.4f", c/r}')
        fi
        RUN_ROWS+=("$(printf '{"run": %s, "rps": %s, "avg_latency": "%s", "p99_latency": "%s", "cpu": "%s", "memory": "%s", "bandwidth": "%s", "status_2xx": %s, "status_4xx": %s, "status_5xx": %s, "cpu_usec": %s, "cpu_per_req_us": %s, "rate_ratio": %s}' \
            "$run" "$rps_int" "${m[avg_lat]:-}" "${m[p99_lat]:-}" "$STATS_AVG_CPU" "$STATS_PEAK_MEM" "${m[bandwidth]:-0}" \
            "${m[status_2xx]:-0}" "${m[status_4xx]:-0}" "${m[status_5xx]:-0}" "${CPU_ACCT_USEC:-null}" "$run_cpr" "${m[rate_ratio]:-null}")")
"""),
    ('  "status_5xx": ${BEST_M[status_5xx]:-0}${tpl_extra}${eff_extra}${cpu_extra}\n}\n',
     '  "status_5xx": ${BEST_M[status_5xx]:-0}${tpl_extra}${eff_extra}${cpu_extra},\n'
     '  "runs": [$(IFS=,; printf \'%s\' "${RUN_ROWS[*]}")]\n}\n'),
]
for old, new in edits:
    if text.count(old) != 1:
        sys.exit("benchmark.sh: %r is not where the edit expects it" % old.strip().splitlines()[0])
    text = text.replace(old, new)
open(path, "w").write(text)
PY
    python3 - "$s/lib/framework.sh" <<'PY'
import sys
path = sys.argv[1]
text = open(path).read()
old = 'framework_build() {\n    info "building image: $IMAGE_NAME"\n'
new = ('framework_build() {\n'
       '    if [ "${REBUILD_IMAGES:-0}" != 1 ] && docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then\n'
       '        info "reusing image: $IMAGE_NAME"\n'
       '        return 0\n'
       '    fi\n'
       '    info "building image: $IMAGE_NAME"\n')
if old not in text:
    sys.exit("framework.sh: framework_build() is not where the edit expects it")
open(path, "w").write(text.replace(old, new, 1))
PY
}

# Where a step is, from its log: the profile, connection count and run of a
# benchmark.sh log, or the last line of another log.
progress() { # log-file
    awk '
        /^=== .* \(tool=[^)]*\) ===$/ { at = $0; sub(/^=== /, "", at); sub(/ \(tool=[^)]*\) ===$/, "", at); run = "" }
        /^\[run [0-9]+\/[0-9]+\]$/ { run = substr($2, 1, length($2) - 1) }
        /^\[info\] saved results\// { saved++ }
        NF { last = substr($0, 1, 120) }
        END {
            if (at != "") printf "%s%s, %d results saved", at, (run != "" ? ", run " run : ""), saved
            else printf "%s", last
        }' "$1"
}

# The PID of the command that run_logged runs, while it runs.
ACTIVE_PID=
TOOLBOX_STARTED=0

# Runs a command with its output in a log file. While the command runs, the
# script logs where it is each PROGRESS_EVERY seconds, so that a long step is
# never silent.
run_logged() { # log-file label command...
    local out=$1 label=$2 waited=0 status=0
    shift 2
    "$@" > "$out" 2>&1 &
    ACTIVE_PID=$!
    while kill -0 "$ACTIVE_PID" 2>/dev/null; do
        sleep 1
        waited=$((waited + 1))
        if [ "$PROGRESS_EVERY" -gt 0 ] && [ $((waited % PROGRESS_EVERY)) -eq 0 ]; then
            log "$label: $(progress "$out"), ${waited}s"
        fi
    done
    wait "$ACTIVE_PID" || status=$?
    ACTIVE_PID=
    return "$status"
}

# Sends TERM to a process and to each of its descendants. A background command
# ignores SIGINT, and a TERM to the script alone does not reach it. The whole
# tree is listed before the first kill: a child whose parent stopped is no
# longer found under it.
stop_tree() { # pid
    local pids=("$1") i=0 child
    while [ "$i" -lt "${#pids[@]}" ]; do
        for child in $(pgrep -P "${pids[$i]}" || true); do pids+=("$child"); done
        i=$((i + 1))
    done
    kill -TERM "${pids[@]}" 2>/dev/null || true
}

cleanup() {
    if [ -n "$ACTIVE_PID" ]; then stop_tree "$ACTIVE_PID"; fi
    if [ "$TOOLBOX_STARTED" = 1 ]; then stop_toolbox; fi
}

have_image() { [ "$REBUILD_IMAGES" != 1 ] && docker image inspect "$1" >/dev/null 2>&1; }

build_image() { # image dockerfile context
    if have_image "$1"; then log "image $1: cached"; return 0; fi
    log "image $1: building"
    if run_logged "$LOG_DIR/build-${1//[:\/]/_}.log" "image $1" docker build -t "$1" -f "$2" "$3"; then
        log "image $1: built"
    else
        log "image $1: BUILD FAILED, last lines of $LOG_DIR/build-${1//[:\/]/_}.log:"
        tail -20 "$LOG_DIR/build-${1//[:\/]/_}.log" | sed 's/^/    /'
        return 1
    fi
}

build_loadgen_images() {
    local d="$HTTPARENA_DIR/docker"
    build_image gcannon:latest "$d/gcannon.Dockerfile" "$d"
    build_image h2load:1.69.0 "$d/h2load.Dockerfile" "$d"
    # benchmark.sh runs h2load-h3:local, and validate.sh h2load-h3.
    build_image h2load-h3:local "$d/h2load-h3.Dockerfile" "$d"
    docker tag h2load-h3:local h2load-h3
    build_image wrk:local "$d/wrk.Dockerfile" "$d"
    build_image zrk:local "$d/zrk.Dockerfile" "$d"
    build_image "$TOOLBOX_IMAGE" "$HERE/toolbox.Dockerfile" "$HERE"
}

framework_build_script() { # framework
    cd "$HTTPARENA_DIR" && "frameworks/$1/build.sh"
}

BUILT_COMPETITORS=()
build_competitor_images() {
    local fw
    for fw in $COMPETITORS; do
        if [ -x "$HTTPARENA_DIR/frameworks/$fw/build.sh" ]; then
            if have_image "httparena-$fw" \
                || run_logged "$LOG_DIR/build-httparena-$fw.log" "image httparena-$fw" framework_build_script "$fw"; then
                BUILT_COMPETITORS+=("$fw")
            else
                log "image httparena-$fw: BUILD FAILED (frameworks/$fw/build.sh), skipping $fw"
            fi
        elif build_image "httparena-$fw" "$HTTPARENA_DIR/frameworks/$fw/Dockerfile" "$HTTPARENA_DIR/frameworks/$fw"; then
            BUILT_COMPETITORS+=("$fw")
        else
            log "skipping $fw"
        fi
    done
}

build_sx() {
    if [ -z "$SX" ]; then
        log "building the self-hosted SX compiler"
        SX="$REPO/.sx-tmp/httparena/sx"
        bash "$REPO/scripts/build-selfhost.sh" --output "$SX"
    fi
    local fw="$HTTPARENA_DIR/frameworks/sx"
    rm -rf "$fw"
    mkdir -p "$fw"
    cp "$HERE/sx/meta.json" "$HERE/sx/Dockerfile" "$fw/"
    # The gateway stacks and the production-stack join the network namespace
    # of the toolbox, as every other container of the run does.
    local f
    for f in compose.gateway.yml compose.gateway-h3.yml compose.production-stack.yml; do
        sed "s/network_mode: host/network_mode: \"container:$NETNS\"/" "$HERE/sx/$f" > "$fw/$f"
        grep -q "network_mode: \"container:$NETNS\"" "$fw/$f" \
            || { echo "$f did not take the network edit" >&2; exit 1; }
    done
    log "building bench/httparena/sx/server.sx"
    (cd "$REPO" && SX_STDLIB_PATH="$REPO/library" "$SX" build --target x86_64-linux-gnu --cpu x86-64-v3 --no-self-contained --lflags -static --opt 3 \
        bench/httparena/sx/server.sx -o "$fw/server")
    docker build -q -t httparena-sx "$fw" >/dev/null
    log "image httparena-sx: built"
}

# sx gives the record crypto of a TLS 1.3 connection to the kernel only where
# the tls module is loaded. A TCP_ULP setsockopt loads no module without
# CAP_NET_ADMIN, and the module is gone after a reboot of zen.
MODPROBE_IMAGE=alpine@sha256:865b95f46d98cf867a156fe4a135ad3fe50d2056aa3f25ed31662dff6da4eb62
ULP=/proc/sys/net/ipv4/tcp_available_ulp
load_ktls() {
    if [ ! -r "$ULP" ]; then
        log "the kernel has no TCP ULP: $ULP is not readable"
        exit 1
    fi
    if grep -qw tls "$ULP"; then return 0; fi
    log "loading the tls kernel module"
    docker run --rm --privileged -v /lib/modules:/lib/modules:ro "$MODPROBE_IMAGE" modprobe tls
    if ! grep -qw tls "$ULP"; then
        log "the tls kernel module did not load: tcp_available_ulp is '$(cat "$ULP")'"
        exit 1
    fi
}

# HttpArena's scripts run in the toolbox, and each container of the run joins
# its network namespace.
start_toolbox() {
    docker rm -f "$NETNS" >/dev/null 2>&1 || true
    TOOLBOX_STARTED=1
    docker run -d --name "$NETNS" --cgroupns host \
        --user "$(id -u):$(id -g)" --group-add "$(stat -c %g /var/run/docker.sock)" -e HOME=/tmp \
        --security-opt seccomp=unconfined \
        --ulimit nofile="$NOFILE:$NOFILE" --ulimit memlock=-1:-1 \
        -v /var/run/docker.sock:/var/run/docker.sock \
        -v /sys/fs/cgroup:/sys/fs/cgroup:ro \
        -v "$HTTPARENA_DIR:$HTTPARENA_DIR" -w "$HTTPARENA_DIR" \
        "$TOOLBOX_IMAGE" sleep infinity >/dev/null
}

stop_toolbox() { docker rm -f "$NETNS" >/dev/null 2>&1 || true; }

arena() { # script args...
    docker exec \
        -e GCANNON_CPUS="$LOADGEN_CPUS" -e THREADS="$THREADS" -e H2THREADS="$THREADS" \
        -e ASYNC_THREADS="$THREADS" -e H3THREADS="$THREADS" -e LOADGEN_DOCKER=true \
        -e DB_SERVER_CPUS="$DB_SERVER_CPUS" -e DB_LOADGEN_CPUS="$DB_LOADGEN_CPUS" \
        -e DB_POSTGRES_CPUS="$DB_POSTGRES_CPUS" -e DB_THREADS="$DB_THREADS" \
        -e SKIP_TUNE=true -e RUNS="$RUNS" -e DURATION="$DURATION" \
        -e VALIDATE_SKIP_BUILD=1 -e REBUILD_IMAGES=0 \
        "$NETNS" "$@"
}

validate_sx() {
    log "validate.sh sx"
    arena ./scripts/validate.sh sx 2>&1 | tee "$LOG_DIR/validate-sx.log"
    local status=${PIPESTATUS[0]}
    if [ "$status" -ne 0 ]; then
        log "validate.sh sx FAILED (status $status)"
        return 1
    fi
    log "validate.sh sx passed"
}

# Records the image ID of httparena-<framework> in IMAGE_DIGESTS. report.py
# gives it to each row of a result file of the framework. When the image has
# no ID, IMAGE_DIGESTS gets no entry for the framework, so that no new row gets
# the ID of an older image. The file is written whole or not at all.
record_image_digest() { # framework
    local id
    id=$(docker image inspect --format '{{.Id}}' "httparena-$1" 2>/dev/null || true)
    if [ -z "$id" ]; then log "image httparena-$1: no image ID to record"; fi
    python3 - "$IMAGE_DIGESTS" "$1" "$id" <<'PY'
import json
import os
import sys
path, framework, digest = sys.argv[1:]
digests = {}
try:
    with open(path) as f:
        digests = json.load(f)
except FileNotFoundError:
    pass
except ValueError as e:
    print(f"{path} is not JSON ({e}): it starts again with no entry", file=sys.stderr)
if digest:
    digests[framework] = digest
else:
    digests.pop(framework, None)
with open(path + ".tmp", "w") as f:
    json.dump(digests, f, indent=2, sort_keys=True)
    f.write("\n")
os.replace(path + ".tmp", path)
PY
}

# Removes the result of each framework for each profile of the run before
# benchmark.sh measures it: a profile that the framework fails or skips then
# has no result of it, and no older result gets the provenance of this run.
clear_results() { # framework...
    local fw profile profiles
    IFS=',' read -ra profiles <<< "$RUN_PROFILES"
    for fw in "$@"; do
        for profile in "${profiles[@]}"; do
            rm -f "$HTTPARENA_DIR/results/$profile"/*/"$fw.json"
        done
    done
}

# Logs each host limit that holds a held-connection profile under its million
# connections. The run does not tune the host (SKIP_TUNE=true).
check_held_limits() {
    case ",$RUN_PROFILES," in
        *,connections-1m,*|*,connections-1m-tls,*) ;;
        *) return 0 ;;
    esac
    local nr_open ports lo hi
    nr_open=$(cat /proc/sys/fs/nr_open 2>/dev/null || echo 0)
    read -r lo hi < /proc/sys/net/ipv4/ip_local_port_range
    ports=$((hi - lo + 1))
    if [ "$nr_open" -lt 2097152 ]; then
        log "held connections: fs.nr_open is $nr_open, so a server holds at most $nr_open descriptors of the process"
    fi
    if [ $((ports * 32)) -lt 1000000 ]; then
        log "held connections: ip_local_port_range gives $ports ports, so 32 loopback addresses hold $((ports * 32)) connections"
    fi
}

bench_one() { # framework
    record_image_digest "$1"
    log "benchmark.sh $1 $RUN_PROFILES"
    if run_logged "$LOG_DIR/bench-$1.log" "benchmark.sh $1" arena ./scripts/benchmark.sh "$1" "$RUN_PROFILES" --save; then
        log "benchmark.sh $1: done"
    else
        log "benchmark.sh $1: some measurements failed (see $LOG_DIR/bench-$1.log):"
        grep -E '^\[(warn|FAIL)\]' "$LOG_DIR/bench-$1.log" | tail -15 | sed 's/^/    /' || true
    fi
}

report() {
    local frameworks base=() digests=()
    if [ "$MODE" = full ] && [ "$KEEP_RESULTS" = 1 ]; then
        frameworks="sx $REPORT_COMPETITORS"
    elif [ "$MODE" = full ]; then
        frameworks="sx ${BUILT_COMPETITORS[*]}"
    else
        frameworks="sx $COMPETITORS"
    fi
    if [ "$MODE" = sx-only ] && [ -f "$HERE/results/latest.json" ]; then
        base=(--base-json "$HERE/results/latest.json")
    fi
    if [ -f "$IMAGE_DIGESTS" ]; then digests=(--image-digests "$IMAGE_DIGESTS"); fi
    python3 "$HERE/report.py" --httparena "$HTTPARENA_DIR" --out "$HERE/results" \
        --profiles "$RUN_PROFILES" --frameworks "$frameworks" "${base[@]}" "${digests[@]}" \
        --httparena-sha "$HTTPARENA_SHA" --sx-commit "$SX_COMMIT" \
        --host "$(hostname)" --server-cpus "$SERVER_CPUS" --loadgen-cpus "$LOADGEN_CPUS" \
        --threads "$THREADS" --runs "$RUNS" --duration "$DURATION"
    log "wrote bench/httparena/results/REPORT.md and latest.json"
}

# A merge on TARGET_BRANCH after the fetch rejects the push. The next attempt
# commits the results on the new tip.
push_results() {
    if [ "$PUSH_RESULTS" != 1 ]; then return 0; fi
    if [ -z "${FORGEJO_TOKEN:-}" ] || [ -z "$TARGET_BRANCH" ]; then
        log "PUSH_RESULTS=1 needs FORGEJO_TOKEN and TARGET_BRANCH: not pushing"
        return 1
    fi
    local url
    url=$(git -C "$REPO" remote get-url origin | sed -E "s#^https://([^@/]*@)?#https://oauth2:${FORGEJO_TOKEN}@#")
    (
        generated=$(mktemp -d)
        trap 'rm -rf "$generated"' EXIT
        cp "$HERE/results/latest.json" "$HERE/results/REPORT.md" "$generated/"
        cd "$REPO"
        for attempt in 1 2 3; do
            git fetch -q "$url" "refs/heads/$TARGET_BRANCH" 2>&1 | redact
            git checkout -q -f --detach FETCH_HEAD
            cp "$generated/latest.json" "$generated/REPORT.md" bench/httparena/results/
            git add -- bench/httparena/results
            if git diff --cached --quiet -- bench/httparena/results; then
                log "results unchanged on $TARGET_BRANCH: nothing to push"
                exit 0
            fi
            git -c user.name="sx bench" -c user.email="bench@swipelab.com" commit -q \
                -m "HttpArena results on $(hostname) at ${SX_COMMIT:0:8}"
            if git push "$url" "HEAD:refs/heads/$TARGET_BRANCH" 2>&1 | redact; then
                log "pushed bench/httparena/results to $TARGET_BRANCH"
                exit 0
            fi
            log "push to $TARGET_BRANCH failed (attempt $attempt of 3)"
        done
        exit 1
    )
}

trigger_site_publish() {
    if [ "$PUSH_RESULTS" != 1 ] || [ "$PUBLISH_SITE" != 1 ]; then return 0; fi
    local missing=() name response
    for name in SAK_TRACKER_TOKEN SITE_PUBLISH_TASK_ID SITE_PUBLISH_FLOW_ID; do
        if [ -z "${!name}" ]; then missing+=("$name"); fi
    done
    if [ ${#missing[@]} -gt 0 ]; then
        log "PUBLISH_SITE=1 needs ${missing[*]}: not dispatching the site publish"
        return 1
    fi
    log "dispatching flow $SITE_PUBLISH_FLOW_ID on task $SITE_PUBLISH_TASK_ID at ${SAK_URL%/}"
    if ! response=$(curl -sS --fail-with-body --retry 3 --retry-delay 2 \
        -X POST "${SAK_URL%/}/api/tasks/${SITE_PUBLISH_TASK_ID}/flow-runs" \
        -H "Authorization: Bearer $SAK_TRACKER_TOKEN" -H "Content-Type: application/json" \
        --data "{\"flow_id\":$SITE_PUBLISH_FLOW_ID,\"base\":\"master\",\"at\":\"top\"}" 2>&1 | redact); then
        log "site publish dispatch FAILED: $response"
        return 1
    fi
    log "dispatched site publish: $response"
}

LOG_DIR="${LOG_DIR:-$HTTPARENA_DIR/../logs/$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$LOG_DIR"
log "mode $MODE, server CPUs $SERVER_CPUS, load generator CPUs $LOADGEN_CPUS, $THREADS threads, $RUNS runs of $DURATION, logs in $LOG_DIR"
if [ "$MODE" = full ] && [ "$KEEP_RESULTS" = 1 ]; then
    log "KEEP_RESULTS=1, SKIP_SX=$SKIP_SX: the run measures only $([ "$SKIP_SX" = 1 ] || echo "sx ")$COMPETITORS, and keeps the other results"
fi

trap cleanup EXIT
trap 'log "stopping on SIGINT"; exit 130' INT
trap 'log "stopping on SIGTERM"; exit 143' TERM

fetch_httparena
patch_httparena
build_loadgen_images
if [ "$MODE" = full ] || [ "$MODE" = images-only ]; then build_competitor_images; fi
if [ "$MODE" = images-only ]; then log "images ready"; exit 0; fi

if [ "$SKIP_SX" = 0 ]; then
    build_sx
    load_ktls
fi
start_toolbox
if [ "$SKIP_SX" = 0 ]; then
    validate_sx || { log "benchmarking stops: validate.sh sx failed"; exit 1; }
fi
if [ "$MODE" = validate-only ]; then exit 0; fi

if [ "$MODE" = full ] && [ "$KEEP_RESULTS" = 1 ]; then
    clear_results $COMPETITORS
elif [ "$MODE" = full ]; then
    rm -rf "$HTTPARENA_DIR/results" "$IMAGE_DIGESTS"
fi
check_held_limits
if [ "$SKIP_SX" = 0 ]; then
    clear_results sx
    printf '%s\n' "$SX_COMMIT" > "$SX_COMMIT_FILE"
    bench_one sx
fi
if [ "$MODE" = full ]; then
    for fw in "${BUILT_COMPETITORS[@]}"; do bench_one "$fw"; done
fi
report
push_results
trigger_site_publish
