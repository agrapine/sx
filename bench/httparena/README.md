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
- `sx/fortunes.sx`: the template of `GET /fortunes`.
- `sx/compose.gateway.yml` and `sx/compose.gateway-h3.yml`: the stacks of
  `gateway-64` and `gateway-h3`.
- `sx/compose.production-stack.yml`: the four services of `production-stack`.
- `toolbox.Dockerfile`: the container that runs the HttpArena scripts.
- `run-httparena-flow.sh`: the flow script.
- `report.py`: writes the report from HttpArena's result files.
- `test_report.py`: runs `report.py` on fixture files
  (`python3 bench/httparena/test_report.py`).

## The server

The server reads `/data/dataset.json` once at startup, into typed
`DatasetItem` values. `router.staticDir` keeps the files of `/data/static` in
memory, with their `br` and `gzip` versions and their ETags, and checks a file
again 1 second after its last check. It runs one `io.Evented` of
`--loops` workers (the Dockerfile passes `nproc`) and one `http.Server` on each
port. On 8080 and 8081 the server has `reusePort`, and each worker serves its
own listener. On 8082 and 8443 one listener gives the connections to the
workers in turn. The server of 8443 also serves HTTP/3 over QUIC on UDP 8443
through `Config.h3` and `std/http/h3.sx`: each worker has its own UDP socket
with `SO_REUSEPORT`, which takes datagrams in batches with `recvmmsg` and
`UDP_GRO`, and sends the packets of each connection with `sendmmsg` and
`UDP_SEGMENT`. The TCP responses of 8443 carry `alt-svc: h3=":8443"`.

| Port | Protocol | Routes |
|---|---|---|
| 8080 | HTTP/1.1, WebSocket, gRPC over h2c | `GET`/`POST /baseline11`, `GET /pipeline`, `GET /delay/{ms}`, `GET /json/{count}?m=`, `GET /ws`, `GET /async-db?min=&max=&limit=`, `GET /fortunes`, `POST /benchmark.BenchmarkService/{method}` |
| 8081 | HTTP/1.1 over TLS, ALPN `http/1.1` | `GET`/`POST /baseline11`, `GET /json/{count}?m=`, `POST /echo`, `GET /static/{name}` |
| 8082 | HTTP/2 over h2c | `GET /baseline2`, `GET /json/{count}?m=` |
| 8443 | HTTP/2 over TLS, ALPN `h2` | `GET /baseline2`, `GET /static/{name}`, `POST /benchmark.BenchmarkService/{method}` |
| UDP 8443 | HTTP/3 over QUIC, ALPN `h3` | the routes of 8443 |

The handlers of 8080, 8082 and 8443 run as tasks of an `io.Evented`, so
`/delay/{ms}` sleeps through `context.io` without blocking its loop. 8081 runs
its handlers inline.

A connection that waits for its next request holds its slot on the loop of
its worker, and over TLS its session, but no fiber and no read or write
buffer. The servers have no
connection limit, a keep-alive timeout of 120 s and a request timeout of
60 s, because `connections-1m` takes minutes to connect its million
connections, and each of them sends one request every 4 s. Fibers keep their
guard pages.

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

### PostgreSQL and the gateway stacks

`/async-db` and `/fortunes` query the PostgreSQL of `DATABASE_URL` through
`std/pg`, with a pool of `DATABASE_MAX_CONN` connections (256 where it is not
set). The pool has a shard of connections for each worker, and opens a
connection on its first query. Each connection prepares a statement once, and
the rows come in the binary format. `/async-db` gives `{"items":[],"count":0}`
where the query fails or `DATABASE_URL` is not set. `/fortunes` adds the row
`Additional fortune added at request time.` to the 200 rows of `fortune`,
sorts them by the bytes of their message, and renders `sx/fortunes.sx` with
`html.Template`, which escapes each message.

The gateway stacks run the server twice. The `server` service runs
`--backend 8080`: HTTP/1.1 on 8080 with `/baseline2`, `/json/{count}` and
`/async-db`, and `/baseline11`, which `benchmark.sh` probes on 8080 before it
measures a stack. The `proxy` service runs `--edge http://127.0.0.1:8080`: HTTP/2
over TLS on TCP 8443 and HTTP/3 on UDP 8443, `/static` from `/data/static`,
and the other routes through a `proxy.Upstream` of `std/http/proxy`, which
keeps HTTP/1.1 connections to 8080 for each worker. The proxy gets the CPUs
0 to 3 and the server 4 to 7 (`PROXY_CPUSET`, `SERVER_CPUSET`).

### production-stack

`compose.production-stack.yml` has four services on `SERVER_CPUS` (0-7),
the CPU budget of the profile:

| Service | CPUs | What it runs |
|---|---|---|
| `edge` | 0-5 | the server with `--edge http://127.0.0.1:8080 --auth http://127.0.0.1:9090`: HTTP/2 over TLS on 8443, `/static` from `/data/static`, `/public/*` to the server, and `/api/*` through `authsvc` |
| `authsvc` | 6 | the JWT verifier of HttpArena (`frameworks/_shared/authsvc`), as it is, on 9090 |
| `server` | 7 | the server with `--backend 8080`, `REDIS_URL=redis://127.0.0.1:6379` and `REDIS_MAX_CONN=6` |
| `cache` | 7 | `redis:7-alpine` with the seed entrypoint of HttpArena, on 6379 |

`EDGE_CPUSET`, `AUTHSVC_CPUSET`, `SERVER_CPUSET` and `CACHE_CPUSET` change the
CPUs. Under load the edge takes about 5 of its 6 CPUs, `authsvc` 0.85 CPU,
the server 0.5 and Redis 0.05. The server waits for a healthy `cache`, and
the edge for a healthy `authsvc`.

The seed entrypoint starts Redis with 4 I/O threads, which Redis runs while 8
or more of its clients wait for a reply. In the cache container on 1 or 2
CPUs of zen, `redis-benchmark` then gets under 3,000 GET/s, and with 7
clients about 115,000. The server thus keeps 6 connections to Redis
(`REDIS_MAX_CONN`). With 64, the stack gives about 8,000 requests per
second, and Redis takes its whole CPU.

For each `/api/*` request the edge sends `GET /_auth` with the
`Authorization` of the request to `authsvc`, through `Upstream.send` of
`std/http/proxy`. Where `authsvc` does not give 200, the edge answers 401
with `{"error":"unauthorized"}`. Else it forwards the request to the server
through `Upstream.forwardWith`, with the `X-User-Id` of `authsvc` in place of
an `X-User-Id` of the client.

The server serves `/public/baseline` and `/public/json/{count}` as
`/baseline11` and `/json/{count}`. `GET /api/items/{id}` and `GET /api/me`
(the user of `X-User-Id`) are cache-aside, with the key `item:{id}` or
`user:{id}`:

1. A `cache.Local` of `std/cache` for the items (1 s) and one for the users
   (30 s). Each worker has its own map.
2. The Redis of `REDIS_URL` through `std/redis`, with the same TTL.
3. PostgreSQL. The JSON of the row goes in Redis and in the `cache.Local`.

The response has `X-Cache: MISS` where its JSON came from PostgreSQL, and
`X-Cache: HIT` else. `POST /api/items/{id}` updates the name, price and
quantity of the item in PostgreSQL, removes `item:{id}` from Redis, then
drops it from the `cache.Local`, and answers 204. The drop moves the epoch of
the key, which every worker reads, so the entry of each worker becomes a
miss.

## Profiles

`sx/meta.json` subscribes to each profile that passes `./scripts/validate.sh sx`:
`baseline`, `pipelined`, `limited-conn`, `async`, `latency-10k`, `latency-1m`,
`json-comp`, `json-tls`, `8gbit`, `static-tls`, `baseline-h2`, `static-h2`,
`baseline-h3`, `static-h3`, `async-db`, `fortunes`, `gateway-64`,
`gateway-h3`, `production-stack`, `baseline-h2c`, `json-h2c`, `unary-grpc`,
`unary-grpc-tls`, `echo-ws`,
`echo-ws-pipeline`, `echo-ws-limited`, `connections-1m` and
`connections-1m-tls`.

`connections-1m` (8080, zrk) and `connections-1m-tls` (8081, gcannon) hold a
million connections over the loopback addresses 127.0.0.1 to 127.0.0.32, and
send 250,000 requests per second across them. They run only with `HELD=1`,
or when `PROFILES` names them. Before `benchmark.sh`, the script logs each
host limit that holds the fleet under a million:

- `fs.nr_open` under 2,097,152. A connection of 8081 takes a descriptor of
  the process. On 8080 io_uring gives each worker a table of up to 262,144
  direct descriptors, which count against no descriptor limit. A worker
  keeps 65,536 of them free (the backlog and one). With no more free slots
  than that, it accepts descriptors of the process until twice as many
  slots are free. A smaller table switches back when the reserve and half
  of its other slots are free. A burst of more connections than the
  reserve loses one connection: the kernel closes the connection that finds
  the table full.
- `ip_local_port_range` with fewer than 31,250 ports, the connections of
  one loopback address. zen gives 28,232.

zrk keeps about 41 KiB for each connection, so `connections-1m` needs about
41 GiB for the load generator alone.

These profiles are not subscribed:

| Profile | Blocker |
|---|---|
| `connections-5m` | Reference-only in HttpArena: it runs only for the entries of its allowlist. |

## run-httparena-flow.sh

The script does these steps:

1. It keeps a copy of HttpArena at the commit `HTTPARENA_SHA` in
   `HTTPARENA_CACHE` (default `/home/zen/.cache/sx-httparena/HttpArena`).
2. It edits the scripts of that copy (see below), and it puts `sx/` into
   `frameworks/sx/`.
3. It builds the load generator images (`gcannon`, `h2load`, `h2load-h3`, `wrk`, `zrk`), the
   toolbox, and each competitor image `httparena-<name>`, when the image is
   missing or `REBUILD_IMAGES=1`. A competitor that does not build is skipped,
   and the log says why.
4. It builds SX from the Linux bootstrap or uses the compiler that `SX`
   names. It compiles `sx/server.sx` with the checkout's library and
   `--cpu x86-64-v3 --no-self-contained --lflags -static --opt 3` for
   `x86_64-linux-gnu`. The static link lets `httparena-sx` run on
   `debian:bookworm-slim` when the host uses a newer glibc.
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
| `DB_SERVER_CPUS`, `DB_LOADGEN_CPUS`, `DB_POSTGRES_CPUS` | `0-5`, `6-11`, `12-17` | The cpusets of the server, the load generator and Postgres in `async-db` and `fortunes`. |
| `DB_THREADS` | `6` | The load generator threads of `async-db` and `fortunes`. |
| `RUNS`, `DURATION` | `3`, `5s` | Each measurement keeps the best of `RUNS` runs of `DURATION`. |
| `PROFILES` | the core profiles | A comma-separated list of the profiles to run. |
| `HELD` | `0` | With `1`, the core profiles include `connections-1m-tls` and `connections-1m`. |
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
`json-h2c`, `baseline-h3`, `static-h3`, `unary-grpc`, `unary-grpc-tls`, `echo-ws`, `echo-ws-pipeline`,
`echo-ws-limited`, `async-db`, `fortunes`, `gateway-64`, `gateway-h3`, `production-stack` and `async`. An entry runs only the profiles that its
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
  The compose files of the gateway stacks and of the production-stack say
  `network_mode: host`, and the script copies them into `frameworks/sx/` with
  `network_mode: "container:sx-arena-net"`.
- `scripts/lib/profiles.sh` gives the database profiles the CPUs 0 to 127.
  The script gives `DB_SERVER_CPUS`, `DB_LOADGEN_CPUS`, `DB_POSTGRES_CPUS`
  and `DB_THREADS` to the HttpArena scripts.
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

- `connections-1m` and `connections-1m-tls` offer 250,000 RPS. A row ranks
  by its `score`, the formula of `scripts/latency_score.py` for the held
  connections:
  `100 * min(1, rps / 237,500) * (0.25 * cpu + 0.25 * mem + 0.25 * p50 + 0.25 * p99)`.
  `mem` is the least peak RSS of the table divided by that of the row, and
  `p50` is `1 - log10(p50 / least p50) / 3`, clamped to 0..1. `cpu` and `p99`
  are as below. The tables show the p50 in place of the mean.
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

### Composite

`latest.json` holds `composite`: `families`, the composite of each framework
in H/1.1, H/2, H/3, gRPC and WebSocket, and `overall`, their sum. `REPORT.md`
shows them in the table `Composite`. The formula is that of the board of the
pinned HttpArena commit (`badge_composite` of
`scripts/gen_leaderboard_data.py`), on the profiles of the run:

- A profile counts where the type of the framework (`type` of its
  `meta.json`, `emerging` where it has none) is scored on it. A profile adds
  `1000 * value / best * weight`. `value` is the RPS, the effective RPS on
  `json-comp`, or the score on a fixed-rate profile, averaged over the
  connection counts that the board scores. `best` is the greatest `value` of
  the frameworks of the run in the same league (flagship and emerging are one
  league).
- `weight` is 1 over the scored profiles of a weight group
  (`connections-1m` and `connections-1m-tls`, `latency-10k` and `latency-1m`,
  `json-comp` and `json-tls`), and 1 for any other profile.
- On H/1.1, H/2 and H/3, each of `routing`, `middleware`, `request` and
  `response` that `completeness` of `meta.json` gives as `false` takes 2.5%
  off the family composite.

A family with no profile in the run adds 0.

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
