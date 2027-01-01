//! Runs in the user's Windows session, as the user, and does what Kafes asks for: it lists the
//! installed apps and the user's other sessions, puts files on the clipboard, and tells of the
//! notifications of all apps. Kafes starts it with one command, and it answers in a file of the
//! folder that Kafes shares. An administrator installs it, as Kafes puts no program on a PC.

// A console program would open a window on the Mac.
#![windows_subsystem = "windows"]

#[cfg(windows)]
mod apps;
#[cfg(windows)]
mod channel;
#[cfg(windows)]
mod clipboard;
#[cfg(windows)]
mod notifications;
#[cfg(windows)]
mod sessions;

#[cfg(windows)]
type Result<T, E = Box<dyn std::error::Error>> = std::result::Result<T, E>;

#[cfg(windows)]
fn main() -> std::process::ExitCode {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let arguments: Vec<&str> = arguments.iter().map(String::as_str).collect();
    let [command, file, rest @ ..] = &arguments[..] else {
        return std::process::ExitCode::FAILURE;
    };
    let answer = |text: &[u8]| std::fs::write(file, text);
    let result = match *command {
        "apps" => apps::list(rest == ["large"]),
        "sessions" => sessions::list(),
        "sign-out" => sessions::sign_out(rest),
        "sign-out-here" => sessions::sign_out_here(),
        "clipboard" => clipboard::copy(file).map(|()| b"OK".to_vec()),
        "notifications" => match notifications::Watch::start(rest) {
            Ok(watch) => {
                return match answer(b"OK") {
                    Ok(()) => {
                        watch.run();
                        std::process::ExitCode::SUCCESS
                    }
                    Err(_) => std::process::ExitCode::FAILURE,
                };
            }
            Err(error) => Err(error),
        },
        _ => Err("This version of Kafes Helper does not know that command. Update it.".into()),
    };
    match result.or_else(|error| Ok::<_, std::io::Error>(error.to_string().into_bytes())) {
        Ok(text) if answer(&text).is_ok() => std::process::ExitCode::SUCCESS,
        _ => std::process::ExitCode::FAILURE,
    }
}

#[cfg(not(windows))]
fn main() {
    eprintln!("KafesHelper runs on the PC. Kafes starts it there.");
}
