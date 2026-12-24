//! Pairing from a script, without the window.

use std::fs;
use std::thread;
use std::time::Duration;

use crate::files::Files;
use crate::tunnel::MacKey;
use crate::{Result, install, window};

/// Prints the code that Kafes takes. Right after the setup, the tunnel still opens.
pub fn pairing_code() -> Result<()> {
    let files = installed()?;
    for _ in 0..60 {
        let address = fs::read_to_string(&files.address).unwrap_or_default();
        if !address.is_empty() {
            println!("{}", window::pairing_code(&address));
            return Ok(());
        }
        thread::sleep(Duration::from_secs(1));
    }
    let problem = fs::read_to_string(&files.problem).unwrap_or_default();
    Err(format!("The tunnel does not open. {problem}").into())
}

/// Allows a Mac that has not connected yet.
pub fn allow(key: &str) -> Result<()> {
    let key = MacKey::parse(key.trim())
        .ok_or("That is not the key of a Mac. In Kafes, choose Tailcat and click Copy Mac key.")?;
    Ok(installed()?.allow(key)?)
}

fn installed() -> Result<Files> {
    if !window::is_administrator() {
        return Err("Run this as an administrator.".into());
    }
    if !install::is_installed() {
        return Err("Kafes Helper is not set up on this PC.".into());
    }
    Files::new()
}
