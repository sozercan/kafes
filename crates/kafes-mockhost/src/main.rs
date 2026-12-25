//! Runs the mock host: `kafes-mockhost [port]`, 3390 by default. With `KAFES_MOCK_GFX=1` each
//! window has a surface of its own, and with `KAFES_MOCK_KEEP=1` programs stay open for the next
//! connection.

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
    let graphics = std::env::var("KAFES_MOCK_GFX").as_deref() == Ok("1");
    let mut server = if graphics {
        kafes_mockhost::build_with_graphics(port)?
    } else {
        kafes_mockhost::build(port)?
    };
    info!(port, graphics, "Kafes mock host listening on 127.0.0.1");
    server.run().await.context("server")?;
    Ok(())
}
