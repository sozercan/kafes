//! Runs the mock host: `kafes-mockhost [port | address:port]`, `127.0.0.1:3390` by default. With
//! `KAFES_MOCK_GFX=1` each window has a surface of its own, and with `KAFES_MOCK_KEEP=1` programs
//! stay open for the next connection.

use std::net::SocketAddr;

use anyhow::Context as _;
use tracing::info;

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    use tracing_subscriber::EnvFilter;
    use tracing_subscriber::prelude::*;

    tracing_subscriber::registry()
        .with(EnvFilter::try_from_env("KAFES_LOG").unwrap_or_else(|_| EnvFilter::new("info")))
        .with(tracing_subscriber::fmt::layer().compact())
        .init();

    let address = std::env::args().nth(1).unwrap_or_else(|| "3390".into());
    let address: SocketAddr = match address.parse::<u16>() {
        Ok(port) => ([127, 0, 0, 1], port).into(),
        Err(_) => address.parse().context("expected a port or address:port")?,
    };
    let graphics = std::env::var("KAFES_MOCK_GFX").as_deref() == Ok("1");
    let mut server = kafes_mockhost::build_at(address, graphics)?;
    info!(%address, graphics, "Kafes mock host listening");
    server.run().await.context("server")?;
    Ok(())
}
