//! Measures prost on the shapes of the codec benchmark. Prints one JSON line
//! for each shape and operation.

use std::hint::black_box;
use std::time::{Duration, Instant};

use prost::Message;

mod pb {
    include!(concat!(env!("OUT_DIR"), "/bench.rs"));
}

const BATCH_TARGET: Duration = Duration::from_millis(100);
const BATCHES: usize = 15;

fn time_it(run: &mut impl FnMut(u64), n: u64) -> Duration {
    let start = Instant::now();
    run(n);
    start.elapsed()
}

/// The median and the fastest time of one operation, over batches of about
/// `BATCH_TARGET` each.
fn measure(mut run: impl FnMut(u64)) -> (f64, f64, u64) {
    let mut n = 1;
    let mut t = time_it(&mut run, n);
    while t < BATCH_TARGET / 5 {
        n *= 2;
        t = time_it(&mut run, n);
    }
    n = (n as f64 * BATCH_TARGET.as_secs_f64() / t.as_secs_f64()) as u64;
    let mut per: Vec<f64> = (0..BATCHES)
        .map(|_| time_it(&mut run, n).as_nanos() as f64 / n as f64)
        .collect();
    per.sort_by(f64::total_cmp);
    (per[BATCHES / 2], per[0], n)
}

fn report(shape: &str, op: &str, data: &[u8], (median, fastest, n): (f64, f64, u64)) {
    println!(
        "{{\"impl\":\"prost\",\"shape\":\"{shape}\",\"op\":\"{op}\",\"ns\":{median:.2},\"min_ns\":{fastest:.2},\"bytes\":{},\"n\":{n}}}",
        data.len()
    );
}

fn cases<M: Message + Default>(shape: &str, data: &[u8]) {
    report(
        shape,
        "decode",
        data,
        measure(|n| {
            for _ in 0..n {
                black_box(M::decode(black_box(data)).unwrap());
            }
        }),
    );
    let m = M::decode(data).unwrap();
    let mut out = Vec::with_capacity(data.len());
    report(
        shape,
        "encode",
        data,
        measure(|n| {
            for _ in 0..n {
                out.clear();
                black_box(&m).encode(&mut out).unwrap();
                black_box(&out);
            }
        }),
    );
    if out != data {
        eprintln!("prost {shape}: the encoded bytes differ from the input");
        std::process::exit(1);
    }
}

fn main() {
    let dir = std::env::args().nth(1).expect("usage: codec-prost <data dir>");
    let read = |shape: &str| std::fs::read(format!("{dir}/{shape}.pb")).unwrap();
    cases::<pb::Small>("small", &read("small"));
    cases::<pb::Nested>("nested", &read("nested"));
    cases::<pb::Numbers>("numbers", &read("numbers"));
    cases::<pb::Strings>("strings", &read("strings"));
    cases::<pb::Large>("large", &read("large"));
}
