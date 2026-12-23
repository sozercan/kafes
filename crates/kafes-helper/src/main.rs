//! Runs in the user's Windows session and tells Kafes about the notifications of all apps. It
//! only reads them, and ends with the connection.

// A console program would open a window on the Mac.
#![windows_subsystem = "windows"]

#[cfg(windows)]
mod channel;
#[cfg(windows)]
mod notifications;

#[cfg(windows)]
fn main() -> std::process::ExitCode {
    match run() {
        Ok(()) => std::process::ExitCode::SUCCESS,
        // Kafes shows the code when the helper does not start.
        Err(error) => std::process::ExitCode::from(error),
    }
}

#[cfg(windows)]
fn run() -> Result<(), u8> {
    use kafes_helper::protocol::Message;
    use std::sync::mpsc::RecvTimeoutError;
    use std::time::Duration;

    const NO_CHANNEL: u8 = 2;
    const NO_NOTIFICATIONS: u8 = 3;
    /// Windows only announces new notifications to apps that it installed.
    const POLL: Duration = Duration::from_secs(1);

    let kafes = channel::Channel::open().map_err(|_| NO_CHANNEL)?;
    let closed = kafes.closed();
    // Those that Kafes showed before this connection. The user can have dismissed them since.
    let shown = std::env::args().skip(1).filter_map(|id| id.parse().ok());
    let mut notifications =
        notifications::Notifications::new(shown.collect()).map_err(|_| NO_NOTIFICATIONS)?;
    let mut denied = false;
    loop {
        let messages = match notifications.changes() {
            Some(changes) => {
                denied = false;
                changes
            }
            // The user can allow it at any time.
            None if denied => Vec::new(),
            None => {
                denied = true;
                vec![Message::Denied]
            }
        };
        for message in messages {
            // Without a connection, nobody needs the helper any more.
            if kafes.send(&message.encode()).is_err() {
                return Ok(());
            }
        }
        if closed.recv_timeout(POLL) != Err(RecvTimeoutError::Timeout) {
            return Ok(());
        }
    }
}

#[cfg(not(windows))]
fn main() {
    eprintln!("KafesHelper runs on the PC. Kafes starts it there.");
}
