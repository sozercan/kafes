//! The session core of Kafes: an RDP RemoteApp client that reports individual Windows
//! windows to the macOS app through a C interface (see `include/kafes.h`).

mod camera;
mod clipboard;
mod ffi;
mod input;
pub mod keymap;
pub mod session;
pub mod trust;
mod video;
pub mod windows;
