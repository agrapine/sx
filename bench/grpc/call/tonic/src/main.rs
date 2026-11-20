//! Serves bench.Bench with tonic. Unary answers the message it receives.
//! Stream answers each message it receives with that message.

use std::pin::Pin;

use tonic::codegen::tokio_stream::Stream;
use tonic::transport::{Identity, Server, ServerTlsConfig};
use tonic::{Request, Response, Status, Streaming};

// bench.proto also holds the messages of the codec benchmark.
#[allow(dead_code)]
mod pb {
    tonic::include_proto!("bench");
}

use pb::Small;
use pb::bench_server::{Bench, BenchServer};

struct Echo;

#[tonic::async_trait]
impl Bench for Echo {
    async fn unary(&self, request: Request<Small>) -> Result<Response<Small>, Status> {
        Ok(Response::new(request.into_inner()))
    }

    type StreamStream = Pin<Box<dyn Stream<Item = Result<Small, Status>> + Send>>;

    async fn stream(
        &self,
        request: Request<Streaming<Small>>,
    ) -> Result<Response<Self::StreamStream>, Status> {
        Ok(Response::new(Box::pin(request.into_inner())))
    }
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut addr = "127.0.0.1:50051".to_string();
    let mut cert = None;
    let mut key = None;
    let mut args = std::env::args().skip(1);
    while let Some(flag) = args.next() {
        let value = args.next().ok_or("a flag needs a value")?;
        match flag.as_str() {
            "--addr" => addr = value,
            "--tls-cert" => cert = Some(value),
            "--tls-key" => key = Some(value),
            _ => return Err(format!("unknown flag {flag}").into()),
        }
    }
    let mut server = Server::builder().tcp_nodelay(true);
    if let (Some(cert), Some(key)) = (cert, key) {
        let identity = Identity::from_pem(std::fs::read(cert)?, std::fs::read(key)?);
        server = server.tls_config(ServerTlsConfig::new().identity(identity))?;
    }
    server
        .add_service(BenchServer::new(Echo))
        .serve(addr.parse()?)
        .await?;
    Ok(())
}
