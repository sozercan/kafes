//! One private, full-duplex socket to the bundled TailcatKit helper per RDP
//! connection. A reconnect gets a new helper with the same client identity.
//! iOS cannot start programs, so there the app serves the socket the same way.

use std::io;
use std::net::{Ipv4Addr, SocketAddr};
#[cfg(target_os = "ios")]
use std::os::fd::IntoRawFd as _;
use std::os::fd::OwnedFd;
use std::os::unix::net::UnixStream as Socket;
use std::path::{Path, PathBuf};
use std::pin::Pin;
#[cfg(not(target_os = "ios"))]
use std::process::{Child, Command, Stdio};
use std::task::{Context, Poll};
use std::time::Duration;

use tokio::io::{AsyncRead, AsyncReadExt as _, AsyncWrite, AsyncWriteExt as _, ReadBuf};
use tokio::net::UnixStream;

#[derive(Clone)]
pub struct Tunnel {
    pub helper: PathBuf,
    /// Two lines: the secret server address and the Mac's private identity.
    pub input: String,
    /// This Mac may be new to the PC, whose user has to allow it first.
    pub pairing: bool,
}

/// Time to answer a question on the PC, which may be in another room.
const PAIRING: Duration = Duration::from_secs(180);
/// What TailcatKit allows by default, in this file for both sides of the pipe.
const CONNECTING: Duration = Duration::from_secs(15);

impl Tunnel {
    /// Whether both lead to the same PC as the same Mac, however long they wait.
    pub(crate) fn is_same_peer(&self, other: &Self) -> bool {
        self.helper == other.helper && self.input == other.input
    }

    pub(crate) async fn open(self, port: u16) -> io::Result<(Stream, SocketAddr)> {
        if !self.helper.is_absolute() || self.input.is_empty() {
            return Err(io::Error::other("missing Tailcat settings"));
        }
        let (local, remote) = Socket::pair()?;
        local.set_nonblocking(true)?;
        let socket = UnixStream::from_std(local)?;
        let limit = if self.pairing { PAIRING } else { CONNECTING };
        let mut stream = Stream {
            socket,
            _peer: Peer::start(&self.helper, remote, port, limit)?,
        };
        // Wait for the helper to finish reading its configuration before RDP
        // can write to the same stream. Never forward diagnostics as RDP data.
        let ready = tokio::time::timeout(limit + Duration::from_secs(5), async {
            stream.socket.write_all(self.input.as_bytes()).await?;
            stream.socket.read_u8().await
        })
        .await;
        ready_status(ready, &mac_number(&self.input))?;
        Ok((stream, SocketAddr::from((Ipv4Addr::LOCALHOST, 0))))
    }
}

/// Serves the other end of the socket until this is dropped.
#[cfg(not(target_os = "ios"))]
struct Peer(Child);

#[cfg(not(target_os = "ios"))]
impl Peer {
    fn start(helper: &Path, remote: Socket, port: u16, limit: Duration) -> io::Result<Self> {
        Command::new(helper)
            .arg("connect")
            .arg(port.to_string())
            .arg(limit.as_secs().to_string())
            .stdin(OwnedFd::from(remote.try_clone()?))
            .stdout(OwnedFd::from(remote))
            .stderr(Stdio::null())
            .spawn()
            .map(Self)
            .map_err(|_| io::Error::other("could not start the Tailcat helper"))
    }
}

#[cfg(not(target_os = "ios"))]
impl Drop for Peer {
    fn drop(&mut self) {
        // This also runs if the user cancels a pending connection.
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// The app takes over the descriptor, and stops once the stream closes its own.
#[cfg(target_os = "ios")]
pub(crate) type Handler = extern "C" fn(descriptor: i32, port: u16, seconds: u32);

#[cfg(target_os = "ios")]
pub(crate) static HANDLER: std::sync::OnceLock<Handler> = std::sync::OnceLock::new();

#[cfg(target_os = "ios")]
struct Peer;

#[cfg(target_os = "ios")]
impl Peer {
    fn start(_: &Path, remote: Socket, port: u16, limit: Duration) -> io::Result<Self> {
        let handler = HANDLER
            .get()
            .ok_or_else(|| io::Error::other("this build has no Tailcat"))?;
        let seconds = u32::try_from(limit.as_secs()).unwrap_or(u32::MAX);
        handler(OwnedFd::from(remote).into_raw_fd(), port, seconds);
        Ok(Self)
    }
}

/// The part of this Mac's public key that Kafes Helper shows on the PC.
fn mac_number(input: &str) -> String {
    let identity = input.lines().nth(1).unwrap_or_default();
    let digits = serde_json::from_str::<serde_json::Value>(identity)
        .ok()
        .and_then(|identity| {
            let key = identity["public_key"].as_str()?.strip_prefix("nodekey:")?;
            Some([key.get(..4)?, key.get(4..8)?, key.get(8..12)?].join(" "))
        });
    digits.unwrap_or_default()
}

fn ready_status(
    ready: Result<io::Result<u8>, tokio::time::error::Elapsed>,
    number: &str,
) -> io::Result<()> {
    match ready {
        Ok(Ok(0)) => Ok(()),
        Ok(Ok(1)) => Err(io::Error::other(format!(
            "Tailcat timed out waiting for the PC to respond. Open Kafes Helper on the PC to allow this Mac ({number}), or check that the Tailcat server is running, the address is current and this Mac key is allowed."
        ))),
        _ => Err(io::Error::other(
            "Tailcat could not connect. Check the address, the PC and its list of allowed Mac keys",
        )),
    }
}

pub(crate) struct Stream {
    socket: UnixStream,
    _peer: Peer,
}

impl AsyncRead for Stream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.socket).poll_read(cx, buf)
    }
}

impl AsyncWrite for Stream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        data: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.socket).poll_write(cx, data)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.socket).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.socket).poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn helper_reports_only_safe_tailcat_failure_reasons() {
        let input = format!(
            "tcsecret\n{{\"private_key\":\"secret\",\"public_key\":\"nodekey:884db9bb1b03{}\"}}\n",
            "0".repeat(52)
        );
        let number = mac_number(&input);
        assert!(ready_status(Ok(Ok(0)), &number).is_ok());
        let timeout = ready_status(Ok(Ok(1)), &number).unwrap_err().to_string();
        assert!(timeout.contains("allow this Mac (884d b9bb 1b03)"));
        assert!(timeout.contains("timed out waiting for the PC"));
        assert!(timeout.contains("Mac key"));
        assert!(!timeout.contains("secret"));
        for ready in [Ok(Ok(2)), Ok(Err(io::Error::other("secret")))] {
            let generic = ready_status(ready, "").unwrap_err().to_string();
            assert!(generic.contains("Tailcat could not connect"));
            assert!(!generic.contains("secret"));
        }
    }
}
