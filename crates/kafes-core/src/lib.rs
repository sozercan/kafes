//! The session core of Kafes: an RDP RemoteApp client that reports individual Windows
//! windows to the macOS and iOS apps through a C interface (see `include/kafes.h`).

mod camera;
mod clipboard;
mod device_thread;
mod drives;
pub mod entra;
mod ffi;
mod input;
pub mod keymap;
pub mod notifications;
pub mod session;
pub mod tailcat;
pub mod trust;
mod video;
pub mod windows;
