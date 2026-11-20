//! The load generator of the call benchmark. It keeps `conns * depth` calls in
//! flight on a bench.Bench server, first for a warmup and then for a measured
//! window, and prints one JSON line: the calls a second, the latency
//! percentiles, and the processor time and the memory that the server spends
//! on a call.
//!
//! A unary call is one stream. A streaming call is one message and its answer
//! on a stream that stays open: each slot keeps one stream and sends its next
//! message when the answer to the last one arrives.

use std::cell::RefCell;
use std::error::Error;
use std::fmt::Write as _;
use std::future::poll_fn;
use std::net::SocketAddr;
use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::{AtomicU8, Ordering};
use std::time::{Duration, Instant};

use bytes::{BufMut, Bytes, BytesMut};
use h2::RecvStream;
use h2::client::SendRequest;
use hdrhistogram::Histogram;
use http::{HeaderMap, Method, Request, StatusCode, Uri};
use tokio::net::TcpStream;
use tokio_rustls::TlsConnector;
use tokio_rustls::rustls;
use tokio_rustls::rustls::pki_types::pem::PemObject;
use tokio_rustls::rustls::pki_types::{CertificateDer, ServerName};

type Result<T> = std::result::Result<T, Box<dyn Error>>;

const WARMUP: u8 = 0;
const MEASURE: u8 = 1;
const STOP: u8 = 2;

#[derive(Clone, Copy, PartialEq)]
enum Kind {
    Unary,
    Stream,
}

struct Config {
    addr: SocketAddr,
    kind: Kind,
    conns: usize,
    depth: usize,
    threads: usize,
    warmup: Duration,
    seconds: Duration,
    tls_ca: Option<String>,
    server_pid: Option<u32>,
    alloc_file: Option<String>,
    msg: String,
    tags: Vec<(String, String)>,
}

const USAGE: &str = "usage: loadgen --msg <file> [--addr host:port] [--kind unary|stream] [--conns n] \
[--depth n] [--threads n] [--warmup s] [--seconds s] [--tls-ca pem] [--server-pid pid] \
[--alloc-file path] [--tag key=value]...";

fn parse_args() -> Result<Config> {
    let mut cfg = Config {
        addr: "127.0.0.1:50051".parse()?,
        kind: Kind::Unary,
        conns: 16,
        depth: 8,
        threads: std::thread::available_parallelism()?.get(),
        warmup: Duration::from_secs(3),
        seconds: Duration::from_secs(10),
        tls_ca: None,
        server_pid: None,
        alloc_file: None,
        msg: String::new(),
        tags: Vec::new(),
    };
    let mut args = std::env::args().skip(1);
    while let Some(flag) = args.next() {
        let value = args.next().ok_or(USAGE)?;
        match flag.as_str() {
            "--addr" => cfg.addr = value.parse()?,
            "--kind" => {
                cfg.kind = match value.as_str() {
                    "unary" => Kind::Unary,
                    "stream" => Kind::Stream,
                    _ => return Err(USAGE.into()),
                }
            }
            "--conns" => cfg.conns = value.parse()?,
            "--depth" => cfg.depth = value.parse()?,
            "--threads" => cfg.threads = value.parse()?,
            "--warmup" => cfg.warmup = Duration::from_secs_f64(value.parse()?),
            "--seconds" => cfg.seconds = Duration::from_secs_f64(value.parse()?),
            "--tls-ca" => cfg.tls_ca = Some(value),
            "--server-pid" => cfg.server_pid = Some(value.parse()?),
            "--alloc-file" => cfg.alloc_file = Some(value),
            "--msg" => cfg.msg = value,
            "--tag" => {
                let (k, v) = value.split_once('=').ok_or(USAGE)?;
                cfg.tags.push((k.to_string(), v.to_string()));
            }
            _ => return Err(USAGE.into()),
        }
    }
    if cfg.msg.is_empty() {
        return Err(USAGE.into());
    }
    Ok(cfg)
}

fn tls_connector(ca: &str) -> Result<TlsConnector> {
    let mut roots = rustls::RootCertStore::empty();
    for cert in CertificateDer::pem_file_iter(ca)? {
        roots.add(cert?)?;
    }
    let mut provider = rustls::crypto::aws_lc_rs::default_provider();
    provider.cipher_suites = vec![rustls::crypto::aws_lc_rs::cipher_suite::TLS13_AES_128_GCM_SHA256];
    let mut config = rustls::ClientConfig::builder_with_provider(Arc::new(provider))
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .with_root_certificates(roots)
        .with_no_client_auth();
    config.alpn_protocols = vec![b"h2".to_vec()];
    Ok(TlsConnector::from(Arc::new(config)))
}

async fn connect(addr: SocketAddr, tls: Option<TlsConnector>) -> Result<SendRequest<Bytes>> {
    let tcp = TcpStream::connect(addr).await?;
    tcp.set_nodelay(true)?;
    let mut builder = h2::client::Builder::new();
    builder.initial_window_size(1 << 20).initial_connection_window_size(16 << 20);
    match tls {
        None => {
            let (send, conn) = builder.handshake(tcp).await?;
            tokio::task::spawn_local(conn);
            Ok(send)
        }
        Some(tls) => {
            let stream = tls.connect(ServerName::try_from("localhost")?, tcp).await?;
            if stream.get_ref().1.alpn_protocol() != Some(b"h2") {
                return Err("the server did not choose h2".into());
            }
            let (send, conn) = builder.handshake(stream).await?;
            tokio::task::spawn_local(conn);
            Ok(send)
        }
    }
}

struct Tally {
    hist: Histogram<u64>,
    calls: u64,
    errors: u64,
}

impl Tally {
    fn new() -> Tally {
        Tally { hist: Histogram::new_with_bounds(1, 60_000_000_000, 3).unwrap(), calls: 0, errors: 0 }
    }
}

struct Slot {
    send: SendRequest<Bytes>,
    uri: Uri,
    frame: Bytes,
    phase: Arc<AtomicU8>,
    tally: Rc<RefCell<Tally>>,
}

impl Slot {
    fn request(&self) -> Request<()> {
        Request::builder()
            .method(Method::POST)
            .uri(self.uri.clone())
            .header("content-type", "application/grpc")
            .header("te", "trailers")
            .body(())
            .unwrap()
    }

    fn stopped(&self) -> bool {
        self.phase.load(Ordering::Relaxed) == STOP
    }

    fn record(&self, start: Instant) {
        if self.phase.load(Ordering::Relaxed) == MEASURE {
            let mut tally = self.tally.borrow_mut();
            tally.hist.saturating_record(start.elapsed().as_nanos() as u64);
            tally.calls += 1;
        }
    }

    /// Reads one answer and checks that it holds the bytes of the message sent.
    async fn read_answer(&self, body: &mut RecvStream) -> Result<()> {
        let mut at = 0;
        while at < self.frame.len() {
            let chunk = body.data().await.ok_or("the stream ended inside an answer")??;
            let n = chunk.len();
            if at + n > self.frame.len() || chunk[..] != self.frame[at..at + n] {
                return Err("the answer differs from the message".into());
            }
            at += n;
            body.flow_control().release_capacity(n)?;
        }
        Ok(())
    }

    async fn unary(&mut self) -> Result<()> {
        while !self.stopped() {
            let start = Instant::now();
            poll_fn(|cx| self.send.poll_ready(cx)).await?;
            let (response, mut stream) = self.send.send_request(self.request(), false)?;
            stream.send_data(self.frame.clone(), true)?;
            let response = response.await?;
            check_headers(response.status(), response.headers())?;
            let mut body = response.into_body();
            self.read_answer(&mut body).await?;
            if body.data().await.is_some() {
                return Err("the answer holds more than one message".into());
            }
            check_status(&body.trailers().await?.ok_or("the answer has no trailers")?)?;
            self.record(start);
        }
        Ok(())
    }

    async fn stream(&mut self) -> Result<()> {
        poll_fn(|cx| self.send.poll_ready(cx)).await?;
        let (response, mut stream) = self.send.send_request(self.request(), false)?;
        let mut start = Instant::now();
        stream.send_data(self.frame.clone(), false)?;
        let response = response.await?;
        check_headers(response.status(), response.headers())?;
        let mut body = response.into_body();
        loop {
            self.read_answer(&mut body).await?;
            self.record(start);
            if self.stopped() {
                break;
            }
            start = Instant::now();
            stream.send_data(self.frame.clone(), false)?;
        }
        stream.send_data(Bytes::new(), true)?;
        Ok(())
    }
}

fn check_headers(status: StatusCode, headers: &HeaderMap) -> Result<()> {
    if status != StatusCode::OK {
        return Err(format!("HTTP status {status}").into());
    }
    if headers.contains_key("grpc-status") {
        check_status(headers)?;
        return Err("the server answered with trailers only".into());
    }
    Ok(())
}

fn check_status(trailers: &HeaderMap) -> Result<()> {
    match trailers.get("grpc-status").map(|v| v.as_bytes()) {
        Some(b"0") => Ok(()),
        Some(code) => Err(format!(
            "grpc-status {} {:?}",
            String::from_utf8_lossy(code),
            trailers.get("grpc-message")
        )
        .into()),
        None => Err("the answer has no grpc-status".into()),
    }
}

fn worker(cfg: &Config, conns: usize, frame: Bytes, phase: Arc<AtomicU8>, tls: Option<TlsConnector>) -> Tally {
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let local = tokio::task::LocalSet::new();
    let tally = Rc::new(RefCell::new(Tally::new()));
    let scheme = if tls.is_some() { "https" } else { "http" };
    let path = match cfg.kind {
        Kind::Unary => "/bench.Bench/Unary",
        Kind::Stream => "/bench.Bench/Stream",
    };
    let uri: Uri = format!("{scheme}://localhost:{}{path}", cfg.addr.port()).parse().unwrap();
    local.block_on(&rt, async {
        for _ in 0..conns {
            let send = match connect(cfg.addr, tls.clone()).await {
                Ok(send) => send,
                Err(e) => {
                    eprintln!("loadgen: connect: {e}");
                    tally.borrow_mut().errors += 1;
                    continue;
                }
            };
            for _ in 0..cfg.depth {
                let mut slot = Slot {
                    send: send.clone(),
                    uri: uri.clone(),
                    frame: frame.clone(),
                    phase: phase.clone(),
                    tally: tally.clone(),
                };
                let kind = cfg.kind;
                tokio::task::spawn_local(async move {
                    let result = match kind {
                        Kind::Unary => slot.unary().await,
                        Kind::Stream => slot.stream().await,
                    };
                    if let Err(e) = result {
                        if !slot.stopped() {
                            eprintln!("loadgen: {e}");
                            slot.tally.borrow_mut().errors += 1;
                        }
                    }
                });
            }
        }
        while phase.load(Ordering::Relaxed) != STOP {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    });
    drop(local);
    tally.replace(Tally::new())
}

fn cpu_seconds(pid: &str) -> Result<f64> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat"))?;
    let fields: Vec<&str> = stat[stat.rfind(')').ok_or("bad /proc stat")? + 2..].split_whitespace().collect();
    let ticks = fields[11].parse::<u64>()? + fields[12].parse::<u64>()?;
    Ok(ticks as f64 / unsafe { libc::sysconf(libc::_SC_CLK_TCK) } as f64)
}

fn status_kb(pid: u32, key: &str) -> Result<u64> {
    let status = std::fs::read_to_string(format!("/proc/{pid}/status"))?;
    let line = status.lines().find(|l| l.starts_with(key)).ok_or("no such /proc status line")?;
    Ok(line[key.len()..].trim().trim_end_matches("kB").trim().parse()?)
}

/// The allocations of the server and their bytes, as call/alloc/count.c and
/// call/go keep them.
fn alloc_counts(path: &str) -> Result<(u64, u64)> {
    let b = std::fs::read(path)?;
    Ok((u64::from_le_bytes(b[0..8].try_into()?), u64::from_le_bytes(b[8..16].try_into()?)))
}

struct Snapshot {
    server_cpu: Option<f64>,
    own_cpu: f64,
    allocs: Option<(u64, u64)>,
}

impl Snapshot {
    fn take(cfg: &Config) -> Result<Snapshot> {
        Ok(Snapshot {
            server_cpu: cfg.server_pid.map(|pid| cpu_seconds(&pid.to_string())).transpose()?,
            own_cpu: cpu_seconds("self")?,
            allocs: cfg.alloc_file.as_deref().map(alloc_counts).transpose()?,
        })
    }
}

fn main() -> Result<()> {
    let cfg = Arc::new(parse_args()?);
    let msg = std::fs::read(&cfg.msg)?;
    let mut frame = BytesMut::with_capacity(5 + msg.len());
    frame.put_u8(0);
    frame.put_u32(msg.len() as u32);
    frame.put_slice(&msg);
    let frame = frame.freeze();
    let tls = cfg.tls_ca.as_deref().map(tls_connector).transpose()?;
    let phase = Arc::new(AtomicU8::new(WARMUP));

    let workers: Vec<_> = (0..cfg.threads)
        .map(|t| {
            let conns = cfg.conns / cfg.threads + usize::from(t < cfg.conns % cfg.threads);
            let (cfg, frame, phase, tls) = (cfg.clone(), frame.clone(), phase.clone(), tls.clone());
            std::thread::spawn(move || worker(&cfg, conns, frame, phase, tls))
        })
        .collect();

    std::thread::sleep(cfg.warmup);
    let before = Snapshot::take(&cfg)?;
    let start = Instant::now();
    phase.store(MEASURE, Ordering::Relaxed);
    std::thread::sleep(cfg.seconds);
    phase.store(STOP, Ordering::Relaxed);
    let window = start.elapsed().as_secs_f64();
    let after = Snapshot::take(&cfg)?;

    let mut total = Tally::new();
    for w in workers {
        let t = w.join().map_err(|_| "a worker panicked")?;
        total.hist.add(&t.hist)?;
        total.calls += t.calls;
        total.errors += t.errors;
    }
    if total.calls == 0 {
        return Err("no call completed".into());
    }
    let calls = total.calls as f64;
    let us = |q: f64| total.hist.value_at_quantile(q) as f64 / 1e3;

    let mut out = String::from("{");
    for (k, v) in &cfg.tags {
        write!(out, "\"{k}\":\"{v}\",")?;
    }
    write!(
        out,
        "\"in_flight\":{},\"calls\":{},\"seconds\":{window:.3},\"calls_per_s\":{:.0},\"p50_us\":{:.1},\"p99_us\":{:.1},\"p999_us\":{:.1},\"errors\":{},\"loadgen_cpu_s\":{:.2}",
        cfg.conns * cfg.depth,
        total.calls,
        calls / window,
        us(0.5),
        us(0.99),
        us(0.999),
        total.errors,
        after.own_cpu - before.own_cpu,
    )?;
    if let (Some(a), Some(b), Some(pid)) = (after.server_cpu, before.server_cpu, cfg.server_pid) {
        write!(
            out,
            ",\"server_cpu_s\":{:.2},\"server_cpu_us_per_call\":{:.3},\"server_rss_kb\":{},\"server_hwm_kb\":{}",
            a - b,
            (a - b) * 1e6 / calls,
            status_kb(pid, "VmRSS:")?,
            status_kb(pid, "VmHWM:")?,
        )?;
    }
    if let (Some(a), Some(b)) = (after.allocs, before.allocs) {
        write!(
            out,
            ",\"allocs_per_call\":{:.2},\"alloc_bytes_per_call\":{:.0}",
            (a.0 - b.0) as f64 / calls,
            (a.1 - b.1) as f64 / calls,
        )?;
    }
    out.push('}');
    println!("{out}");
    Ok(())
}
