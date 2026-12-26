//! Kafes Helper: a program for the PC. It turns on what Kafes needs, and keeps a private tunnel
//! open so that the Macs its user allows can reach the PC from anywhere.

// A console program would open a second window.
#![windows_subsystem = "windows"]

#[cfg(windows)]
mod commands;
#[cfg(windows)]
mod files;
#[cfg_attr(not(windows), allow(dead_code))]
mod hosts;
#[cfg(windows)]
mod install;
#[cfg(windows)]
mod service;
#[cfg_attr(not(windows), allow(dead_code))]
mod tunnel;
#[cfg(windows)]
mod window;

#[cfg(windows)]
type Result<T, E = Box<dyn std::error::Error>> = std::result::Result<T, E>;

#[cfg(windows)]
const NAME: &str = "Kafes Helper";

#[cfg(windows)]
fn main() -> std::process::ExitCode {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let arguments: Vec<&str> = arguments.iter().map(String::as_str).collect();
    // Without an argument, a person opened it.
    let quiet = !matches!(arguments[..], [] | ["uninstall"]);
    let result = match arguments[..] {
        [] | ["uninstall"] if !window::is_administrator() => {
            window::open_as_administrator(arguments.first().copied().unwrap_or_default())
        }
        [] => window::open(),
        ["uninstall"] => window::uninstall(),
        ["install", "--quiet"] => install::install(),
        ["uninstall", "--quiet"] => install::uninstall(),
        ["pairing-code"] => commands::pairing_code(),
        ["allow", key] => commands::allow(key),
        ["service"] => service::run(),
        _ => Err("Unknown argument.".into()),
    };
    match result {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(error) => {
            if quiet {
                eprintln!("{error}");
            } else {
                window::failed(&error.to_string());
            }
            std::process::ExitCode::FAILURE
        }
    }
}

#[cfg(not(windows))]
fn main() {
    eprintln!("Kafes Helper runs on the PC.");
}
