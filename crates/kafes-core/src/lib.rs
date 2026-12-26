//! The session core of Kafes: an RDP RemoteApp client that reports individual Windows
//! windows to the macOS and iOS apps through a C interface (see `include/kafes.h`).

#[cfg(not(target_os = "ios"))]
mod camera;
#[cfg(not(target_os = "ios"))]
mod clipboard;
mod device_thread;
#[cfg(not(target_os = "ios"))]
mod drives;
pub mod entra;
mod ffi;
mod input;
#[cfg(target_os = "ios")]
mod ios;
pub mod keymap;
pub mod notifications;
pub mod session;
pub mod tailcat;
pub mod trust;
mod video;
pub mod windows;

#[cfg(target_os = "ios")]
use ios::{clipboard, drives};
