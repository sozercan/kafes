//! One private, full-duplex socket to the bundled TailcatKit helper per RDP
//! connection. A reconnect gets a new helper with the same client identity.
//! iOS cannot start programs, so there the app serves the socket the same way.

use std::io;
#[cfg(not(target_os = "ios"))]
use std::io::Read as _;
#[cfg(not(target_os = "ios"))]
use std::net::Shutdown;
use std::net::{Ipv4Addr, SocketAddr};
#[cfg(not(target_os = "ios"))]
use std::os::fd::AsFd as _;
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
#[cfg(not(target_os = "ios"))]
use std::time::Instant;

use tokio::io::{AsyncRead, AsyncReadExt as _, AsyncWrite, AsyncWriteExt as _, ReadBuf};
use tokio::net::UnixStream;

/// How long a helper can take to end. It gives the PC two seconds of this.
#[cfg(not(target_os = "ios"))]
const END_TIMEOUT: Duration = Duration::from_secs(if cfg!(test) { 1 } else { 4 });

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
            peer: Peer::start(&self.helper, remote, port, limit)?,
        };
        // Wait for the helper to finish reading its configuration before RDP
        // can write to the same stream. Never forward diagnostics as RDP data.
        let ready = tokio::time::timeout(limit + Duration::from_secs(5), async {
            stream.socket.write_all(self.input.as_bytes()).await?;
            stream.socket.read_u8().await
        })
        .await;
        ready_status(ready, &mac_number(&self.input))?;
        stream.peer.ready();
        Ok((stream, SocketAddr::from((Ipv4Addr::LOCALHOST, 0))))
    }
}

/// Serves the other end of the socket.
#[cfg(not(target_os = "ios"))]
struct Peer {
    child: Option<Child>,
    is_ready: bool,
}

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
            .map(|child| Self {
                child: Some(child),
                is_ready: false,
            })
            .map_err(|_| io::Error::other("could not start the Tailcat helper"))
    }

    fn ready(&mut self) {
        self.is_ready = true;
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

    fn ready(&mut self) {}
}

/// The part of this Mac's public key that Kafes Helper shows on the PC.
fn mac_number(input: &str) -> String {
    let identity = input.lines().nth(1).unwrap_or_default();
    let digits = serde_json::from_str::<serde_json::Value>(identity)
        .ok()
        .and_then(|identity| {
            let key = identity["public_key"].as_str()?.strip_prefix("nodekey:")?;
            let parts = [0, 4, 8, 12].map(|start| key.get(start..start + 4));
            Some(parts.into_iter().collect::<Option<Vec<_>>>()?.join(" "))
        });
    digits.unwrap_or_default()
}

/// What the app calls the device it runs on.
const DEVICE: &str = if cfg!(target_os = "ios") {
    "device"
} else {
    "Mac"
};

fn ready_status(
    ready: Result<io::Result<u8>, tokio::time::error::Elapsed>,
    number: &str,
) -> io::Result<()> {
    match ready {
        Ok(Ok(0)) => Ok(()),
        Ok(Ok(1)) => Err(io::Error::other(format!(
            "Tailcat timed out waiting for the PC to respond. Open Kafes Helper on the PC to allow this {DEVICE} ({number}), or check that the Tailcat server is running, the address is current and this {DEVICE} key is allowed."
        ))),
        _ => Err(io::Error::other(format!(
            "Tailcat could not connect. Check the address, the PC and its list of allowed {DEVICE} keys"
        ))),
    }
}

pub(crate) struct Stream {
    socket: UnixStream,
    peer: Peer,
}

#[cfg(not(target_os = "ios"))]
impl Drop for Stream {
    fn drop(&mut self) {
        let Some(mut child) = self.peer.child.take() else {
            return;
        };
        let socket = self.socket.as_fd().try_clone_to_owned();
        match socket {
            Ok(socket) if self.peer.is_ready => {
                // Whoever ends the connection must not wait for the PC. Without this thread, such
                // as after the user quit Kafes, the helper still ends by itself.
                let _ = std::thread::Builder::new()
                    .name("kafes-tailcat-end".to_owned())
                    .spawn(move || end(child, Socket::from(socket)));
            }
            // The user cancelled while it was connecting, so the PC has nothing to learn.
            _ => {
                let _ = child.kill();
                let _ = child.wait();
            }
        }
    }
}

/// Lets a helper send what is left and tell the PC that the connection is over. The PC would keep
/// the connection for a long time otherwise.
#[cfg(not(target_os = "ios"))]
fn end(mut child: Child, mut socket: Socket) {
    let deadline = Instant::now() + END_TIMEOUT;
    let _ = socket.shutdown(Shutdown::Write);
    // It could be waiting to write.
    let _ = socket.set_nonblocking(false);
    let mut rest = [0; 4096];
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() || socket.set_read_timeout(Some(left)).is_err() {
            break;
        }
        if !matches!(socket.read(&mut rest), Ok(length) if length > 0) {
            break;
        }
    }
    while Instant::now() < deadline {
        if !matches!(child.try_wait(), Ok(None)) {
            return;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let _ = child.kill();
    let _ = child.wait();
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
    use std::os::unix::fs::PermissionsExt as _;

    /// A script cannot start while another test, which starts its own, still has it open.
    static ONE_AT_A_TIME: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

    /// A tunnel to a shell script, which has the file `name` next to it for its answers.
    fn tunnel(name: &str, script: &str) -> (Tunnel, PathBuf) {
        let folder =
            std::env::temp_dir().join(format!("kafes-tailcat-{}-{name}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let helper = folder.join("helper");
        std::fs::write(
            &helper,
            format!("#!/bin/sh\nread address; read identity\n{script}\n"),
        )
        .unwrap();
        std::fs::set_permissions(&helper, std::fs::Permissions::from_mode(0o700)).unwrap();
        let tunnel = Tunnel {
            helper,
            input: "address\nidentity\n".to_owned(),
            pairing: false,
        };
        (tunnel, folder)
    }

    fn wait_for(what: &str, done: impl Fn() -> bool) {
        let deadline = Instant::now() + Duration::from_secs(10);
        while !done() {
            assert!(Instant::now() < deadline, "timed out waiting for {what}");
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    fn is_running(folder: &std::path::Path) -> bool {
        let id = std::fs::read_to_string(folder.join("id")).unwrap();
        let mut probe = Command::new("kill");
        probe.args(["-0", id.trim()]).stderr(Stdio::null());
        probe.status().unwrap().success()
    }

    #[tokio::test]
    async fn a_helper_can_tell_the_pc_that_the_connection_ended() {
        let _guard = ONE_AT_A_TIME.lock().await;
        let (tunnel, folder) = tunnel(
            "end",
            r#"cd "$(dirname "$0")"; printf '\0'; cat > rest; sleep 0.3; mv rest sent"#,
        );
        let (mut stream, _) = tunnel.open(3389).await.unwrap();
        stream.write_all(b"last words").await.unwrap();
        let start = Instant::now();
        drop(stream);
        assert!(start.elapsed() < Duration::from_millis(200), "nobody waits");
        wait_for("the helper to finish", || folder.join("sent").exists());
        assert_eq!(std::fs::read(folder.join("sent")).unwrap(), b"last words");
        std::fs::remove_dir_all(folder).unwrap();
    }

    #[tokio::test]
    async fn a_helper_that_does_not_end_is_killed() {
        let _guard = ONE_AT_A_TIME.lock().await;
        let (tunnel, folder) = tunnel(
            "stuck",
            r#"echo $$ > "$(dirname "$0")/id"; printf '\0'; exec sleep 60"#,
        );
        let (stream, _) = tunnel.open(3389).await.unwrap();
        assert!(is_running(&folder));
        drop(stream);
        wait_for("the helper to go", || !is_running(&folder));
        std::fs::remove_dir_all(folder).unwrap();
    }

    #[tokio::test]
    async fn a_helper_that_still_connects_goes_at_once() {
        let _guard = ONE_AT_A_TIME.lock().await;
        let (tunnel, folder) = tunnel(
            "cancelled",
            r#"echo $$ > "$(dirname "$0")/id"; exec sleep 60"#,
        );
        let id = folder.join("id");
        tokio::select! {
            _ = tunnel.open(3389) => panic!("it is not ready"),
            () = async { while !id.exists() { tokio::time::sleep(Duration::from_millis(10)).await } } => {}
        }
        assert!(!is_running(&folder));
        std::fs::remove_dir_all(folder).unwrap();
    }

    #[test]
    fn helper_reports_only_safe_tailcat_failure_reasons() {
        let input = format!(
            "tcsecret\n{{\"private_key\":\"secret\",\"public_key\":\"nodekey:884db9bb1b03{}\"}}\n",
            "0".repeat(52)
        );
        let number = mac_number(&input);
        assert!(ready_status(Ok(Ok(0)), &number).is_ok());
        let timeout = ready_status(Ok(Ok(1)), &number).unwrap_err().to_string();
        assert!(timeout.contains("allow this Mac (884d b9bb 1b03 0000)"));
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
