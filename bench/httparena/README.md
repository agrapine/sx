# HttpArena on zen

`bench/httparena/` measures the sx HTTP server against the top 10 entries of
[HttpArena](https://github.com/MDA2AV/HttpArena) on one machine: the runner
host `zen` (Intel i9-12900K, hostname `be`). The `httparena` flow runs
`run-httparena-flow.sh`, which writes `results/REPORT.md` and
`results/latest.json`, pushes them, and can start the flow that publishes
sx-lang.org.

## Layout

- `sx/server.sx`: the HttpArena server in sx. `sx/benchmark.proto` is HttpArena's
  `requests/benchmark.proto`, and `sx/benchmark.pb.sx` is what `proto.refresh`
  emits from it.
- `sx/meta.json` and `sx/Dockerfile`: the HttpArena entry. The script builds the
  `server` binary on the host and copies it next to the Dockerfile.
- `toolbox.Dockerfile`: the container that runs the HttpArena scripts.
- `run-httparena-flow.sh`: the flow script.
- `report.py`: writes the report from HttpArena's result files.
- `test_report.py`: runs `report.py` on fixture files
  (`python3 bench/httparena/test_report.py`).

## The server

The server reads `/data/dataset.json` once at startup, into typed
`DatasetItem` values. `router.staticDir` keeps the files of `/data/static` in
memory, with their `br` and `gzip` versions and their ETags, and checks a file
again 2 seconds after its last check. It runs one `io.Evented` of
`--loops` workers (the Dockerfile passes `nproc`) and one `http.Server` on each
port. On 8080 and 8081 the server has `reusePort`, and each worker serves its
own listener. On 8082 and 8443 one listener gives the connections to the
workers in turn.

| Port | Protocol | Routes |
|---|---|---|
| 8080 | HTTP/1.1, WebSocket, gRPC over h2c | `GET`/`POST /baseline11`, `GET /pipeline`, `GET /delay/{ms}`, `GET /json/{count}?m=`, `GET /ws`, `POST /benchmark.BenchmarkService/{method}` |
| 8081 | HTTP/1.1 over TLS, ALPN `http/1.1` | `GET`/`POST /baseline11`, `GET /json/{count}?m=`, `POST /echo`, `GET /static/{name}` |
| 8082 | HTTP/2 over h2c | `GET /baseline2`, `GET /json/{count}?m=` |
| 8443 | HTTP/2 over TLS, ALPN `h2` | `GET /baseline2`, `GET /static/{name}`, `POST /benchmark.BenchmarkService/{method}` |

The handlers of 8080, 8082 and 8443 run as tasks of an `io.Evented`, so
`/delay/{ms}` sleeps through `context.io` without blocking its loop. 8081 runs
its handlers inline.

The `/json` routes of 8080 compress a response of 1024 bytes or more when the
request accepts it, through the `http.compress()` middleware of their group.
`Accept-Encoding` selects the coding of the highest weight among `br`, `gzip`
and `deflate`, and `br` when it has the same weight as another. Level 6 of the
`std.compress` scale is Brotli quality 4, and gzip and deflate level 6. The
`json-comp` requests of HttpArena send `Accept-Encoding: gzip, br`, so sx
answers them with Brotli.

`GET /json/{count}?m=` computes `total = price * quantity * m` for each of
the first `count` items, and serializes the whole response with
`json.stringify` of `std/json` on each request. `BenchmarkService` is served
by one `grpc.Server` of `std/grpc` with no port, which
`registerBenchmarkService` of `sx/benchmark.pb.sx` fills. The routers of 8080 and 8443 hand it the calls
of `/benchmark.BenchmarkService/{method}`.

## Profiles

`sx/meta.json` subscribes to each profile that passes `./scripts/validate.sh sx`:
`baseline`, `pipelined`, `limited-conn`, `async`, `latency-10k`, `latency-1m`,
`json-comp`, `json-tls`, `8gbit`, `static-tls`, `baseline-h2`, `static-h2`,
`baseline-h2c`, `json-h2c`, `unary-grpc` and `unary-grpc-tls`.

These profiles are not subscribed:

| Profile | Blocker |
|---|---|
| `echo-ws`, `echo-ws-pipeline`, `echo-ws-limited` | `websocket.Opts` has no callback for a binary message. HttpArena's `scripts/validate-ws.py` passes the upgrade, `Sec-WebSocket-Accept` and the text echo, then fails `binary echo: sent 256 bytes, got 2 bytes`: the server closes the connection. Each upgraded connection also runs on a thread of its own, and these profiles hold up to 16384 connections. |
| `connections-1m`, `connections-1m-tls` | Opt-in: they hold a million connections, so they run only when `PROFILES` names them. They are not validated yet. |
| `baseline-h3`, `static-h3`, `gateway-h3` | sx has no HTTP/3. |
| `async-db`, `fortunes`, `gateway-64`, `production-stack` | They need a Postgres client, templates and the compose stacks of HttpArena. |

## run-httparena-flow.sh

The script does these steps:

1. It keeps a copy of HttpArena at the commit `HTTPARENA_SHA` in
   `HTTPARENA_CACHE` (default `/home/zen/.cache/sx-httparena/HttpArena`).
2. It edits the scripts of that copy (see below), and it puts `sx/` into
   `frameworks/sx/`.
3. It builds the load generator images (`gcannon`, `h2load`, `wrk`, `zrk`), the
   toolbox, and each competitor image `httparena-<name>`, when the image is
   missing or `REBUILD_IMAGES=1`. A competitor that does not build is skipped,
   and the log says why.
4. It builds the sx compiler (`zig build -Doptimize=ReleaseFast`, or the
   compiler that `SX` names), compiles `sx/server.sx` with
   `--cpu x86-64-v3 --self-contained --opt 3` for `x86_64-linux-gnu`, and builds
   `httparena-sx` from `debian:bookworm-slim`.
5. When `/proc/sys/net/ipv4/tcp_available_ulp` has no `tls`, it loads the
   kernel module that sx needs for Linux kTLS: it runs `modprobe tls` in a
   privileged container of the pinned `alpine` image `MODPROBE_IMAGE`.
   When the kernel has no `tcp_available_ulp` or the module does not load,
   the run stops. Then it runs `./scripts/validate.sh sx`. A failure stops
   the run. With `SKIP_SX=1`, the run does neither step.
6. It removes `results/<profile>/*/sx.json` for each profile of the run, so
   that a profile that sx fails or skips has no sx result. It writes the sx
   commit to `sx-commit`, in the parent directory of `HTTPARENA_CACHE`. It runs
   `./scripts/benchmark.sh <framework> <profiles> --save` for sx and then for
   each competitor, and `report.py`. Before each `benchmark.sh`, it records the
   image ID of `httparena-<framework>` (`docker image inspect`) in
   `image-digests.json`, next to `sx-commit`. When the image has no ID, the
   file gets no entry for the framework, and the run continues.
   `benchmark.sh` writes its output to `bench-<framework>.log` of the log
   directory. Each `PROGRESS_EVERY` seconds the script logs the profile,
   connection count and run in progress. An image build of step 3 logs the
   last line of its log in the same way.
7. With `PUSH_RESULTS=1`, `FORGEJO_TOKEN` and `TARGET_BRANCH`, it pushes
   `results/latest.json` and `results/REPORT.md` to `TARGET_BRANCH`. It makes
   up to 3 attempts. Each attempt fetches `TARGET_BRANCH`, checks out its tip
   detached, puts the two files on it, commits
   `HttpArena results on <host> at <sx commit>`, and pushes. A merge on
   `TARGET_BRANCH` during the run thus causes one more attempt. When the files
   are the same as on the tip, the script pushes nothing.
8. With `PUSH_RESULTS=1` and `PUBLISH_SITE=1`, it starts the flow
   `SITE_PUBLISH_FLOW_ID` on the sak task `SITE_PUBLISH_TASK_ID`
   (`POST <SAK_URL>/api/tasks/<task>/flow-runs` with
   `{"flow_id":<flow>,"base":"master","at":"top"}`), and it logs the answer.
   When `SAK_TRACKER_TOKEN`, `SITE_PUBLISH_TASK_ID` or `SITE_PUBLISH_FLOW_ID`
   is empty, the script stops with an error that names each empty variable.

The log shows `***` in place of `FORGEJO_TOKEN` and `SAK_TRACKER_TOKEN`.

When the script exits, on `SIGINT` and `SIGTERM` too, it sends `SIGTERM` to
the image build or `benchmark.sh` that runs in the background, and to each of
its child processes. Then it removes the toolbox container.

`MODE` selects the steps: `images-only` (1 to 3), `validate-only` (1 to 5),
`sx-only` (1 to 8 for sx alone) and `full` (all steps, the default). `full`
removes the `results` directory of `HTTPARENA_CACHE` and `image-digests.json`
before step 6, unless `KEEP_RESULTS=1` (see below). In `sx-only` the report
takes the competitor rows from the result files of the last full run in
`HTTPARENA_CACHE`, and the script gives `report.py`
`--base-json results/latest.json` (see `report.py` below).

| Variable | Default | Effect |
|---|---|---|
| `SERVER_CPUS` | `0-7` | The cpuset of the server: 4 P-cores, 8 threads. |
| `LOADGEN_CPUS` | `8-15` | The cpuset of the load generators (`GCANNON_CPUS`): 4 P-cores, 8 threads. |
| `THREADS` | `8` | The load generator threads (`THREADS`, `H2THREADS`, `ASYNC_THREADS`). |
| `RUNS`, `DURATION` | `3`, `5s` | Each measurement keeps the best of `RUNS` runs of `DURATION`. |
| `PROFILES` | the core profiles | A comma-separated list of the profiles to run. |
| `COMPETITORS` | the 10 below | The HttpArena entries to run next to sx, separated by spaces or commas. |
| `ASYNC_CONNS` | `24000` | The connections of the `async` profile. |
| `PROGRESS_EVERY` | `60` | The seconds between two progress lines of `benchmark.sh` or of an image build. `0` gives no progress lines. |
| `KEEP_RESULTS` | `0` | With `1` and `MODE=full`, the run is one batch of a full run (see below). |
| `SKIP_SX` | `0` | With `1` (only with `MODE=full` and `KEEP_RESULTS=1`), the batch does not build, validate or measure sx. |
| `REPORT_COMPETITORS` | the 10 below | With `KEEP_RESULTS=1`, the competitors of the report, separated by spaces or commas. |
| `PUBLISH_SITE` | `0` | With `1` (and `PUSH_RESULTS=1`), the script starts the publish flow of sx-lang.org. |
| `SAK_URL` | `https://sak.swipelab.com` | The sak server that gets the flow run. |
| `SITE_PUBLISH_TASK_ID` | empty | The sak task of the publish flow run. |
| `SITE_PUBLISH_FLOW_ID` | empty | The id of the publish flow. |
| `SAK_TRACKER_TOKEN` | empty | The sak token of the request (`Authorization: Bearer`). |

The core profiles are `baseline`, `limited-conn`, `json-comp`, `json-tls`,
`8gbit`, `latency-10k`, `latency-1m`, `baseline-h2`, `static-h2`, `baseline-h2c`,
`json-h2c`, `unary-grpc`, `unary-grpc-tls`, `echo-ws`, `echo-ws-pipeline`,
`echo-ws-limited` and `async`. An entry runs only the profiles that its
`meta.json` subscribes to.

The competitors are `proa`, `cinatra`, `dusty-tuned`, `genhttp-ioxide`,
`fulmine`, `ntex`, `actix`, `cnetmod`, `okena` and `morojs`.

### A full run in batches

The `httparena` flow stops a run after 3600 s. When sx and all the
competitors do not fit in one run, run them in batches with `MODE=full`,
`KEEP_RESULTS=1` and the same `PROFILES` (the report reads only the profiles
of its run), for example:

1. `KEEP_RESULTS=1 COMPETITORS="proa cinatra dusty-tuned genhttp-ioxide fulmine"`
2. `KEEP_RESULTS=1 SKIP_SX=1 COMPETITORS="ntex actix cnetmod okena morojs"`

With `KEEP_RESULTS=1`, the script keeps the `results` directory and
`image-digests.json`. Before step 6 it removes, for each profile of the run,
only the result files of sx and of each framework of `COMPETITORS`. The result
files of the other frameworks stay from the earlier batches. The report reads
sx and each framework of `REPORT_COMPETITORS`, so each batch writes one
`latest.json` and `REPORT.md` with every framework that has a result file.

With `SKIP_SX=1`, the batch keeps the sx result files of an earlier batch, and
the report gives them the sx commit of `sx-commit`, which that batch wrote.
Without `sx-commit` the script stops before step 1.

### The edits to HttpArena

- `scripts/lib/profiles.sh` asks for the cpuset `0-31,64-95`. zen has 24 CPUs,
  so `framework_start` gave the server every CPU, the load generator's CPUs
  included. The script puts `SERVER_CPUS` in its place.
- `async` holds `ASYNC_CONNS` connections in place of 32000. zen's
  `ip_local_port_range` (32768 to 60999) holds 28232 ports, and the run does
  not tune the host (`SKIP_TUNE=true`).
- On zen a gitea container holds the host's port 8080. So every container of
  the run joins the network namespace of the toolbox container `sx-arena-net`
  (`--network container:sx-arena-net` in place of `--network host`), and
  `validate.sh` publishes no port. The HttpArena scripts run in the toolbox
  (`docker exec`), so their probes reach the server on `localhost`. The
  toolbox reads the cgroup files of the host for the CPU time of each container.
- `benchmark.sh` starts its Postgres sidecar only when the run has a profile
  that needs it. The unedited script starts one for each entry that subscribes
  to `async-db` or `fortunes`, whatever profiles run. That start fails on zen,
  where port 5432 is in use, and then the entry gets no result.
- A result file of `benchmark.sh` holds each valid run of the measurement in
  `runs`: the RPS, latencies, CPU, memory, bandwidth, status counts, cgroup
  CPU time, CPU time per request and rate ratio of the run. The unedited script
  writes only the run that it keeps.
- `framework_build` uses the image that exists, unless `REBUILD_IMAGES=1`.

## report.py

`report.py` reads HttpArena's `results/<profile>/<conns>/<framework>.json`
for each profile and framework of the run, and writes `results/latest.json`
and `results/REPORT.md`. `meta.measured_at` in `latest.json` is the UTC time
of the report in ISO 8601, for example `2026-11-29T07:58:19Z`. It skips a
result file that is not a JSON object, and logs the file. An `rps` of `null`
counts as 0.

### Ranks

Each summary entry of `latest.json` is one profile and connection count. It
gives `entries` (the rows), `scorable` (the rows that have a rank), `unranked`
(the rows that have no rank), the `leader`, and `sx_rank`, which counts only
the scorable rows.

- `latency-10k`, `latency-1m` and `8gbit` offer a fixed rate. A row ranks by
  its `score`, the formula of `scripts/latency_score.py` of the pinned
  HttpArena commit:
  `100 * min(1, rps / full rate) * (0.50 * cpu + 0.25 * p99 + 0.25 * mean)`.
  The full rate is 95% of the offered rate: 9,500, 950,000 and 47,500 RPS.
  `cpu` is the least `cpu_per_req_us` of the table divided by that of the row.
  `p99` is `1 - log10(p99 / least p99) / 3`, and `mean` is
  `1 - log10(mean / least mean)`, each clamped to 0..1. `sx_vs_leader` is the
  score of sx divided by the score of the leader. The tables also show the CPU
  time per request and the rate held.
- `json-comp` ranks by the effective RPS, `rps * (min bpr / bpr)^2`. `bpr`,
  the bytes per response, is the bandwidth of gcannon (`KB/s`, `MB/s` and
  `GB/s` in powers of 1024) divided by the RPS, and `min bpr` is the least
  `bpr` of the table. A row with no `bpr` is unranked: its result file gave no
  bandwidth, or it comes from a `latest.json` that did not record it.
  `REPORT.md` shows `unranked` in place of its rank, and gives the rank of sx
  as, for example, `2 of 2 scorable (8 unranked)`. `sx_vs_leader` is the
  effective RPS of sx divided by that of the leader.
- The other profiles rank by RPS.

### Provenance

A row from a result file records:

- `measured_at`: the UTC time in ISO 8601 when `benchmark.sh` wrote the file
  (the modification time of the file).
- `image_digest`: the image ID of the framework in `--image-digests`, a JSON
  object of framework names to image IDs.
- `sx_commit`: on an sx row, the commit of `--sx-commit`.
- `bandwidth`: the bandwidth text of the file.
- `runs`: each run of the measurement, with the numbers of a row, when the
  file has `runs`.

The tables of `REPORT.md` show the date of `measured_at` of each row.

`--base-json <path>` names an earlier `latest.json`. A competitor that has no
result file gets its row from that file, with the `measured_at`,
`image_digest` and `runs` of that row. A row from a result file stays. An sx
row never comes from `--base-json`, because it belongs to an earlier sx
commit. A profile where sx has no result file shows `not run` for sx.
