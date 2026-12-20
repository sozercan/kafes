//! One private, full-duplex socket to the bundled TailcatKit helper per RDP
//! connection. A reconnect gets a new helper with the same client identity.

use std::io;
use std::net::{Ipv4Addr, SocketAddr};
use std::os::fd::OwnedFd;
use std::os::unix::net::UnixStream as Socket;
use std::path::PathBuf;
use std::pin::Pin;
use std::process::{Child, Command, Stdio};
use std::task::{Context, Poll};
use std::time::Duration;

use tokio::io::{AsyncRead, AsyncReadExt as _, AsyncWrite, AsyncWriteExt as _, ReadBuf};
use tokio::net::UnixStream;

#[derive(Clone, PartialEq, Eq)]
pub struct Tunnel {
    pub helper: PathBuf,
    /// Two lines: the secret server address and the Mac's private identity.
    pub input: String,
}

impl Tunnel {
    pub(crate) async fn open(self, port: u16) -> io::Result<(Stream, SocketAddr)> {
        if !self.helper.is_absolute() || self.input.is_empty() {
            return Err(io::Error::other("missing Tailcat settings"));
        }
        let (local, remote) = Socket::pair()?;
        local.set_nonblocking(true)?;
        let socket = UnixStream::from_std(local)?;
        let child = Command::new(self.helper)
            .arg("connect")
            .arg(port.to_string())
            .stdin(OwnedFd::from(remote.try_clone()?))
            .stdout(OwnedFd::from(remote))
            .stderr(Stdio::null())
            .spawn()
            .map_err(|_| io::Error::other("could not start the Tailcat helper"))?;
        let mut stream = Stream { socket, child };
        // Wait for the helper to finish reading its configuration before RDP
        // can write to the same stream. Never forward diagnostics as RDP data.
        let ready = tokio::time::timeout(Duration::from_secs(20), async {
            stream.socket.write_all(self.input.as_bytes()).await?;
            stream.socket.read_u8().await
        })
        .await;
        ready_status(ready)?;
        Ok((stream, SocketAddr::from((Ipv4Addr::LOCALHOST, 0))))
    }
}

fn ready_status(ready: Result<io::Result<u8>, tokio::time::error::Elapsed>) -> io::Result<()> {
    match ready {
        Ok(Ok(0)) => Ok(()),
        Ok(Ok(1)) => Err(io::Error::other(
            "Tailcat timed out waiting for the PC to respond. Check that the Tailcat server is running, the address is current and this Mac key is allowed.",
        )),
        _ => Err(io::Error::other(
            "Tailcat could not connect. Check the address, the PC and its list of allowed Mac keys",
        )),
    }
}

pub(crate) struct Stream {
    socket: UnixStream,
    child: Child,
}

impl Drop for Stream {
    fn drop(&mut self) {
        // This also runs if the user cancels a pending connection.
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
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
        assert!(ready_status(Ok(Ok(0))).is_ok());
        let timeout = ready_status(Ok(Ok(1))).unwrap_err().to_string();
        assert!(timeout.contains("timed out waiting for the PC"));
        assert!(timeout.contains("Mac key"));
        assert!(!timeout.contains("secret"));
        for ready in [Ok(Ok(2)), Ok(Err(io::Error::other("secret")))] {
            let generic = ready_status(ready).unwrap_err().to_string();
            assert!(generic.contains("Tailcat could not connect"));
            assert!(!generic.contains("secret"));
        }
    }
}
