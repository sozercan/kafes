//! Runs the mock host: `kafes-mockhost [port]`, 3390 by default.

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

    let port: u16 = match std::env::args().nth(1) {
        Some(port) => port.parse().context("the port must be a number")?,
        None => 3390,
    };
    let mut server = kafes_mockhost::build(port)?;
    info!(port, "Kafes mock host listening on 127.0.0.1");
    server.run().await.context("server")?;
    Ok(())
}
