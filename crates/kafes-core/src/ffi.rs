//! The C interface declared in `include/kafes.h`.
//!
//! C sees `Session` and `SignIn` as opaque handles. Constructors and destructors
//! transfer ownership; all other calls borrow for the duration of the call.
//! `Option<&mut Session>` has the ABI of a nullable pointer.

#![allow(unsafe_code)]

use core::ffi::{CStr, c_char, c_void};
use std::ffi::CString;

use anyhow::Context as _;
use ironrdp_rail::pdu::{NotifyEventMessage, SystemCommand};

use crate::entra::SignIn;
use crate::keymap::CommandKey;
use crate::notifications::Notification;
use crate::session::{
    ClipboardMode, Cursor, Launch, Mode, MoveSize, PicturePaint, Session, SessionState, Settings,
    Sharing, Sink, Touch, TouchPhase,
};
use crate::trust::ServerTrust;
use crate::windows::{Balloon, Icon, NotifyIcon, Rect, Window};

#[repr(C)]
pub struct KafesConfig {
    host: *const c_char,
    username: *const c_char,
    password: *const c_char,
    domain: *const c_char,
    desktop_width: u16,
    desktop_height: u16,
    scale_percent: u32,
    work_area: Rect,
    full_desktop: bool,
    command_as_control: bool,
    clipboard_mode: u32,
    audio: bool,
    video: bool,
    microphone: bool,
    remove_echo: bool,
    camera: bool,
    screen: bool,
    shared_folder: *const c_char,
    opened_files: *const c_char,
    printer: bool,
    print_failed: Option<extern "C" fn()>,
    notifications: bool,
    keyboard_layout: u32,
    insecure: bool,
    server_trust: u32,
    server_certificate_sha256: *const c_char,
    tailcat_helper: *const c_char,
    tailcat_input: *const c_char,
    tailcat_pairing: bool,
    entra: *const SignIn,
}

const TRUST_FIRST_USE: u32 = 0;
const TRUST_AUTHORITY: u32 = 1;
const TRUST_FINGERPRINT: u32 = 2;

/// The `kind` of a move_size callback for the end of a move or resize.
const MOVE_SIZE_ENDED: u32 = 0;

#[repr(C)]
pub struct KafesLaunch {
    program: *const c_char,
    arguments: *const c_char,
    working_directory: *const c_char,
    is_app_user_model_id: bool,
}

#[repr(C)]
pub struct KafesWindow {
    id: u32,
    owner_id: u32,
    style: u32,
    extended_style: u32,
    show_state: u32,
    title: *const c_char,
    frame: Rect,
    visible: Rect,
    is_visible: bool,
}

#[repr(C)]
#[derive(Default)]
pub struct KafesCursor {
    kind: u32,
    width: u16,
    height: u16,
    hotspot_x: u16,
    hotspot_y: u16,
    rgba: *const u8,
    rgba_len: usize,
}

#[repr(C)]
pub struct KafesNotifyIcon {
    window_id: u32,
    id: u32,
    version: u32,
    tooltip: *const c_char,
    width: u32,
    height: u32,
    rgba: *const u8,
    rgba_len: usize,
    hidden: bool,
}

#[repr(C)]
pub struct KafesBalloon {
    window_id: u32,
    icon_id: u32,
    title: *const c_char,
    text: *const c_char,
    flags: u32,
    timeout: u32,
}

#[repr(C)]
pub struct KafesNotification {
    id: u32,
    app_name: *const c_char,
    app_id: *const c_char,
    title: *const c_char,
    body: *const c_char,
}

type TileCallback<T> = unsafe extern "C" fn(*mut c_void, u32, u32, u32, Rect, *const T, usize);

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct KafesCallbacks {
    context: *mut c_void,
    state: Option<unsafe extern "C" fn(*mut c_void, u32, *const c_char)>,
    window_upserted: Option<unsafe extern "C" fn(*mut c_void, *const KafesWindow)>,
    window_deleted: Option<unsafe extern "C" fn(*mut c_void, u32)>,
    window_pixels: Option<TileCallback<u8>>,
    window_icon: Option<unsafe extern "C" fn(*mut c_void, u32, bool, u32, u32, *const u8, usize)>,
    active_window: Option<unsafe extern "C" fn(*mut c_void, u32)>,
    z_order: Option<unsafe extern "C" fn(*mut c_void, *const u32, usize)>,
    text_input_area: Option<unsafe extern "C" fn(*mut c_void, bool, Rect)>,
    cursor: Option<unsafe extern "C" fn(*mut c_void, *const KafesCursor)>,
    application_id: Option<unsafe extern "C" fn(*mut c_void, u32, *const c_char)>,
    launch_result: Option<unsafe extern "C" fn(*mut c_void, *const c_char, bool, *const c_char)>,
    server_trusted: Option<unsafe extern "C" fn(*mut c_void, u32, *const c_char)>,
    move_size: Option<unsafe extern "C" fn(*mut c_void, u32, u32, u32, u32, u32, u32, i32, i32)>,
    window_pixels_owned:
        Option<unsafe extern "C" fn(*mut c_void, u32, u32, u32, Rect, *mut u8, usize)>,
    window_scroll: Option<TileCallback<u16>>,
    desktop_reset: Option<unsafe extern "C" fn(*mut c_void, u32, u32)>,
    notify_icon: Option<unsafe extern "C" fn(*mut c_void, *const KafesNotifyIcon)>,
    notify_icon_deleted: Option<unsafe extern "C" fn(*mut c_void, u32, u32)>,
    balloon: Option<unsafe extern "C" fn(*mut c_void, *const KafesBalloon)>,
    display_required: Option<unsafe extern "C" fn(*mut c_void, bool)>,
    clipboard_ready: Option<unsafe extern "C" fn(*mut c_void)>,
    notification: Option<unsafe extern "C" fn(*mut c_void, *const KafesNotification)>,
    notification_removed: Option<unsafe extern "C" fn(*mut c_void, u32)>,
    notifications_denied: Option<unsafe extern "C" fn(*mut c_void)>,
    touch_available: Option<unsafe extern "C" fn(*mut c_void, bool)>,
    desktop_crop: Option<TileCallback<u8>>,
    window_picture: Option<unsafe extern "C" fn(*mut c_void, *const KafesPicture)>,
    frame: Option<unsafe extern "C" fn(*mut c_void, bool)>,
}

/// See `include/kafes.h`.
#[repr(C)]
pub struct KafesPicture {
    window_id: u32,
    content_width: u32,
    content_height: u32,
    mapped_width: u32,
    mapped_height: u32,
    opaque: bool,
    regions: *const Rect,
    region_count: usize,
    pixel_buffer: *mut c_void,
}

/// See `include/kafes.h`.
#[repr(C)]
pub struct KafesTouch {
    id: u64,
    time: u64,
    x: i32,
    y: i32,
    phase: u32,
}

/// # Safety
/// Pass the original allocation from window_pixels_owned exactly once, after its last use.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_pixels_free(bgra: *mut u8, len: usize) {
    // SAFETY: rebuild the exact boxed slice handed to the callback.
    unsafe { drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(bgra, len))) }
}

#[test]
fn owned_pixels_keep_the_original_allocation_after_callback() {
    unsafe extern "C" fn receive(
        context: *mut c_void,
        _: u32,
        _: u32,
        _: u32,
        _: Rect,
        pixels: *mut u8,
        len: usize,
    ) {
        // SAFETY: context points to the test's result for the duration of the call.
        unsafe { *context.cast::<(*mut u8, usize)>() = (pixels, len) };
    }
    let mut result = (std::ptr::null_mut::<u8>(), 0_usize);
    let bytes = vec![42_u8; 256 * 256 * 4];
    let original = bytes.as_ptr();
    let mut callbacks = KafesCallbacks {
        context: std::ptr::from_mut(&mut result).cast(),
        window_pixels_owned: Some(receive),
        ..Default::default()
    };
    callbacks.window_pixels_owned(
        1,
        (256, 256),
        Rect {
            x: 0,
            y: 0,
            width: 256,
            height: 256,
        },
        bytes,
    );
    assert_eq!(result.0.cast_const(), original);
    assert_eq!(result.1, 256 * 256 * 4);
    // SAFETY: the sole owner reads the last byte then releases the original allocation.
    unsafe {
        assert_eq!(*result.0.add(result.1 - 1), 42);
        kafes_pixels_free(result.0, result.1);
    }
}

// SAFETY: the header requires callbacks, and the context they receive, to be usable from
// the session thread, and clipboard_ready from any thread.
unsafe impl Send for KafesCallbacks {}

/// Text for a callback: interior NUL bytes, which C cannot carry, are dropped.
fn c_text(text: &str) -> CString {
    CString::new(text.replace('\0', "")).unwrap_or_default()
}

impl KafesCallbacks {
    /// Borrow either BGRA bytes or row indices for one call. The length counts elements.
    fn tile<T>(
        &self,
        callback: Option<TileCallback<T>>,
        id: u32,
        (width, height): (u32, u32),
        region: Rect,
        data: &[T],
    ) {
        if let Some(callback) = callback {
            // SAFETY: the slice outlives the call and the callback takes the same element type.
            unsafe {
                callback(
                    self.context,
                    id,
                    width,
                    height,
                    region,
                    data.as_ptr(),
                    data.len(),
                )
            }
        }
    }
}

// Only callbacks with identical, by-value arguments on both sides of the ABI.
// Ownership, string conversions and validation stay explicit.
macro_rules! forward {
    ($name:ident($($arg:ident: $ty:ty),*)) => {
        fn $name(&mut self, $($arg: $ty),*) {
            if let Some(callback) = self.$name {
                // SAFETY: the app keeps the context alive until the session stops.
                unsafe { callback(self.context, $($arg),*) }
            }
        }
    };
}

impl Sink for KafesCallbacks {
    forward!(window_deleted(id: u32));
    forward!(desktop_reset(width: u32, height: u32));
    forward!(notify_icon_deleted(window_id: u32, id: u32));
    forward!(display_required(required: bool));
    forward!(touch_available(available: bool));
    forward!(notification_removed(id: u32));
    forward!(notifications_denied());

    fn clipboard_waker(&self) -> Option<Box<dyn Fn() + Send>> {
        let callback = self.clipboard_ready?;
        let callbacks = *self;
        Some(Box::new(move || {
            // Borrowing the whole struct moves it into the closure, which makes that Send.
            let callbacks = &callbacks;
            // SAFETY: the session drops this closure before the context can go away.
            unsafe { callback(callbacks.context) }
        }))
    }

    fn state(&mut self, state: SessionState, message: &str) {
        let Some(callback) = self.state else { return };
        let message = c_text(message);
        // SAFETY: the pointer is valid for the call, as the header promises the callee.
        unsafe { callback(self.context, state as u32, message.as_ptr()) }
    }

    fn window_upserted(&mut self, window: &Window, visible: Option<Rect>) {
        let Some(callback) = self.window_upserted else {
            return;
        };
        let title = c_text(&window.title);
        let info = KafesWindow {
            id: window.id,
            owner_id: window.owner_id.unwrap_or(0),
            style: window.style,
            extended_style: window.extended_style,
            show_state: u32::from(window.show_state.as_u8()),
            title: title.as_ptr(),
            frame: window.frame,
            visible: visible.unwrap_or_default(),
            is_visible: visible.is_some(),
        };
        // SAFETY: `info` and the title it points to outlive the call.
        unsafe { callback(self.context, &raw const info) }
    }

    fn window_pixels(&mut self, id: u32, content: (u32, u32), region: Rect, bgra: &[u8]) {
        self.tile(self.window_pixels, id, content, region, bgra);
    }

    fn desktop_crop(&mut self, id: u32, content: (u32, u32), region: Rect, bgra: &[u8]) {
        self.tile(
            self.desktop_crop.or(self.window_pixels),
            id,
            content,
            region,
            bgra,
        );
    }

    fn window_pixels_owned(&mut self, id: u32, content: (u32, u32), region: Rect, bgra: Vec<u8>) {
        let Some(callback) = self.window_pixels_owned else {
            return self.window_pixels(id, content, region, &bgra);
        };
        let len = bgra.len();
        let pixels = Box::into_raw(bgra.into_boxed_slice()).cast::<u8>();
        // SAFETY: the receiver owns this independent allocation until kafes_pixels_free.
        unsafe { callback(self.context, id, content.0, content.1, region, pixels, len) }
    }

    fn accepts_window_pictures(&self) -> bool {
        self.window_picture.is_some() && self.window_pixels.is_some()
    }

    fn window_picture(&mut self, id: u32, content: (u32, u32), picture: &PicturePaint<'_>) {
        if let Some(callback) = self.window_picture {
            let picture = KafesPicture {
                window_id: id,
                content_width: content.0,
                content_height: content.1,
                mapped_width: picture.mapped.0,
                mapped_height: picture.mapped.1,
                opaque: picture.opaque,
                regions: picture.regions.as_ptr(),
                region_count: picture.regions.len(),
                pixel_buffer: picture.image,
            };
            // SAFETY: the regions and the pixel buffer are valid for the call.
            unsafe { callback(self.context, &raw const picture) }
        }
    }

    fn frame(&mut self, open: bool) {
        if let Some(callback) = self.frame {
            // SAFETY: the callback takes no pointers besides the context.
            unsafe { callback(self.context, open) }
        }
    }

    fn accepts_window_scrolls(&self) -> bool {
        self.window_scroll.is_some() && self.window_pixels.is_some()
    }

    fn window_scroll(&mut self, id: u32, content: (u32, u32), region: Rect, rows: &[u16]) {
        self.tile(self.window_scroll, id, content, region, rows);
    }

    fn window_icon(&mut self, id: u32, big: bool, icon: &Icon) {
        if let Some(callback) = self.window_icon {
            let (width, height, rgba) = (icon.width, icon.height, &icon.rgba);
            // SAFETY: the slice is valid for the call.
            unsafe {
                callback(
                    self.context,
                    id,
                    big,
                    width,
                    height,
                    rgba.as_ptr(),
                    rgba.len(),
                )
            }
        }
    }

    fn active_window(&mut self, id: Option<u32>) {
        let Some(callback) = self.active_window else {
            return;
        };
        // SAFETY: plain values only.
        unsafe { callback(self.context, id.unwrap_or(0)) }
    }

    fn z_order(&mut self, ids: &[u32]) {
        let Some(callback) = self.z_order else { return };
        // SAFETY: the slice is valid for the call.
        unsafe { callback(self.context, ids.as_ptr(), ids.len()) }
    }

    fn text_input_area(&mut self, area: Option<Rect>) {
        if let Some(callback) = self.text_input_area {
            // SAFETY: passed by value to a live callback.
            unsafe { callback(self.context, area.is_some(), area.unwrap_or_default()) }
        }
    }

    fn cursor(&mut self, cursor: Cursor<'_>) {
        let Some(callback) = self.cursor else { return };
        let info = match cursor {
            Cursor::Default | Cursor::Hidden => KafesCursor {
                kind: u32::from(cursor == Cursor::Hidden),
                ..KafesCursor::default()
            },
            Cursor::Bitmap {
                width,
                height,
                hotspot_x,
                hotspot_y,
                rgba,
            } => KafesCursor {
                kind: 2,
                width,
                height,
                hotspot_x,
                hotspot_y,
                rgba: rgba.as_ptr(),
                rgba_len: rgba.len(),
            },
        };
        // SAFETY: `info` and the pixels it points to outlive the call.
        unsafe { callback(self.context, &raw const info) }
    }

    fn notify_icon(&mut self, icon: &NotifyIcon) {
        let Some(callback) = self.notify_icon else {
            return;
        };
        let tooltip = c_text(&icon.tooltip);
        let image = icon.icon.as_ref();
        let info = KafesNotifyIcon {
            window_id: icon.window_id,
            id: icon.id,
            version: icon.version,
            tooltip: tooltip.as_ptr(),
            width: image.map_or(0, |image| image.width),
            height: image.map_or(0, |image| image.height),
            rgba: image.map_or(core::ptr::null(), |image| image.rgba.as_ptr()),
            rgba_len: image.map_or(0, |image| image.rgba.len()),
            hidden: icon.hidden,
        };
        // SAFETY: `info` and what it points to outlive the call.
        unsafe { callback(self.context, &raw const info) }
    }

    fn balloon(&mut self, balloon: &Balloon) {
        let Some(callback) = self.balloon else {
            return;
        };
        let (title, text) = (c_text(&balloon.title), c_text(&balloon.text));
        let info = KafesBalloon {
            window_id: balloon.window_id,
            icon_id: balloon.icon_id,
            title: title.as_ptr(),
            text: text.as_ptr(),
            flags: balloon.flags,
            timeout: balloon.timeout,
        };
        // SAFETY: `info` and the strings it points to outlive the call.
        unsafe { callback(self.context, &raw const info) }
    }

    fn notification(&mut self, notification: &Notification) {
        let Some(callback) = self.notification else {
            return;
        };
        let texts = [
            &notification.app_name,
            &notification.app_id,
            &notification.title,
            &notification.body,
        ]
        .map(|text| c_text(text));
        let [app_name, app_id, title, body] = texts.each_ref().map(|text| text.as_ptr());
        let info = KafesNotification {
            id: notification.id,
            app_name,
            app_id,
            title,
            body,
        };
        // SAFETY: `info` and the strings it points to outlive the call.
        unsafe { callback(self.context, &raw const info) }
    }

    fn application_id(&mut self, window_id: u32, application_id: &str) {
        let Some(callback) = self.application_id else {
            return;
        };
        let application_id = c_text(application_id);
        // SAFETY: the pointer is valid for the call.
        unsafe { callback(self.context, window_id, application_id.as_ptr()) }
    }

    fn launch_result(&mut self, program: &str, failure: Option<String>) {
        let Some(callback) = self.launch_result else {
            return;
        };
        let program = c_text(program);
        let detail = c_text(failure.as_deref().unwrap_or_default());
        // SAFETY: the pointers are valid for the call.
        unsafe {
            callback(
                self.context,
                program.as_ptr(),
                failure.is_none(),
                detail.as_ptr(),
            )
        }
    }

    fn server_trusted(&mut self, trust: &ServerTrust) {
        let Some(callback) = self.server_trusted else {
            return;
        };
        let (kind, fingerprint) = match trust {
            ServerTrust::FirstUse => (TRUST_FIRST_USE, None),
            ServerTrust::Authority => (TRUST_AUTHORITY, None),
            ServerTrust::Fingerprint(fingerprint) => (TRUST_FINGERPRINT, Some(c_text(fingerprint))),
        };
        let fingerprint = fingerprint
            .as_ref()
            .map_or(core::ptr::null(), |fingerprint| fingerprint.as_ptr());
        // SAFETY: the pointer is NULL or valid for the call.
        unsafe { callback(self.context, kind, fingerprint) }
    }

    fn move_size_started(&mut self, id: u32, move_size: MoveSize) {
        let Some(callback) = self.move_size else {
            return;
        };
        let kind = u32::from(move_size.kind as u16);
        let ((min_w, min_h), (max_w, max_h)) = (move_size.min_size, move_size.max_size);
        let (x, y) = move_size.grab;
        // SAFETY: plain values only.
        unsafe { callback(self.context, id, kind, min_w, min_h, max_w, max_h, x, y) }
    }

    fn move_size_ended(&mut self, id: u32) {
        let Some(callback) = self.move_size else {
            return;
        };
        // SAFETY: plain values only.
        unsafe { callback(self.context, id, MOVE_SIZE_ENDED, 0, 0, 0, 0, 0, 0) }
    }
}

/// Copies a C string, treating NULL and invalid UTF-8 as empty.
///
/// # Safety
///
/// `text` is NULL or points to a NUL-terminated string.
unsafe fn text(text: *const c_char) -> String {
    if text.is_null() {
        return String::new();
    }
    // SAFETY: guaranteed by the caller.
    unsafe { CStr::from_ptr(text) }
        .to_str()
        .unwrap_or_default()
        .to_owned()
}

/// # Safety
///
/// `launch` points to a valid `KafesLaunch`.
unsafe fn launch_from(launch: &KafesLaunch) -> Launch {
    // SAFETY: the header requires each string to be NULL or NUL-terminated.
    unsafe {
        Launch {
            program: text(launch.program),
            arguments: text(launch.arguments),
            working_directory: text(launch.working_directory),
            is_app_user_model_id: launch.is_app_user_model_id,
        }
    }
}

/// # Safety
///
/// `error` is NULL or points to `error_len` writable bytes.
unsafe fn write_error(error: *mut c_char, error_len: usize, message: &str) {
    if error.is_null() || error_len == 0 {
        return;
    }
    let bytes = message.as_bytes();
    let count = bytes.len().min(error_len - 1);
    // SAFETY: `count + 1 <= error_len`, and the caller guarantees the buffer.
    unsafe {
        core::ptr::copy_nonoverlapping(bytes.as_ptr(), error.cast::<u8>(), count);
        *error.add(count) = 0;
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn kafes_entra_default_client_id() -> *const c_char {
    static ID: std::sync::LazyLock<CString> = std::sync::LazyLock::new(|| {
        CString::new(crate::entra::CLIENT_ID.to_string()).expect("UUID contains no NUL")
    });
    ID.as_ptr()
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_entra_begin(
    host: *const c_char,
    username: *const c_char,
    setup: *const c_char,
    redirect: *const c_char,
    broker: bool,
    tailcat_helper: *const c_char,
    tailcat_input: *const c_char,
    tailcat_pairing: bool,
    remember: bool,
    saved_profile: *const c_char,
    error: *mut c_char,
    error_len: usize,
) -> *mut SignIn {
    // SAFETY: all inputs are NUL-terminated as required by the header.
    match unsafe {
        SignIn::begin(
            text(host),
            text(username),
            &text(setup),
            text(redirect),
            broker,
            crate::tailcat::Tunnel {
                helper: text(tailcat_helper).into(),
                input: text(tailcat_input),
                pairing: tailcat_pairing,
            },
            crate::entra::CacheOptions {
                remember,
                saved_profile: (!saved_profile.is_null())
                    .then(|| text(saved_profile))
                    .as_deref(),
            },
        )
    } {
        Ok(request) => Box::into_raw(Box::new(request)),
        Err(failure) => {
            // SAFETY: forwarded from the caller.
            unsafe { write_error(error, error_len, &failure.to_string()) };
            core::ptr::null_mut()
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn kafes_entra_setup(handle: &SignIn) -> *const c_char {
    handle.setup.as_ptr()
}

#[unsafe(no_mangle)]
pub extern "C" fn kafes_entra_url(handle: &SignIn) -> *const c_char {
    handle.url.as_ptr()
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_entra_complete(
    handle: &mut SignIn,
    callback: *const c_char,
    error: *mut c_char,
    error_len: usize,
) -> bool {
    // SAFETY: the caller holds exclusive access and the callback is a C string.
    match handle.complete(&unsafe { text(callback) }) {
        Ok(()) => true,
        Err(failure) => {
            // SAFETY: forwarded from the caller.
            unsafe { write_error(error, error_len, &failure.to_string()) };
            false
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn kafes_entra_profile_id(handle: &SignIn) -> *const c_char {
    handle
        .ready()
        .map_or(core::ptr::null(), |auth| auth.profile_id.as_ptr())
}

#[unsafe(no_mangle)]
pub extern "C" fn kafes_entra_is_current(handle: &SignIn) -> bool {
    handle
        .ready()
        .is_some_and(crate::entra::Authorization::is_current)
}

#[unsafe(no_mangle)]
pub extern "C" fn kafes_entra_remember(handle: &mut SignIn) -> bool {
    handle.remember()
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_entra_forget(host: *const c_char, username: *const c_char) -> bool {
    // SAFETY: both strings are NUL-terminated as required by the header.
    unsafe { kafes_entra_forget_status(host, username) == 0 }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_entra_forget_status(
    host: *const c_char,
    username: *const c_char,
) -> i32 {
    // SAFETY: both strings are NUL-terminated as required by the header.
    unsafe { crate::entra::forget_status(&text(host), &text(username)) }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_entra_free(handle: *mut SignIn) {
    if !handle.is_null() {
        // SAFETY: the caller returns the handle exactly once.
        drop(unsafe { Box::from_raw(handle) });
    }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_session_new(
    config: Option<&KafesConfig>,
    launch: Option<&KafesLaunch>,
    callbacks: Option<&KafesCallbacks>,
    error: *mut c_char,
    error_len: usize,
) -> *mut Session {
    // SAFETY: all inputs are valid for this call by the header's contract.
    match unsafe { start_session(config, launch, callbacks) } {
        Ok(session) => Box::into_raw(Box::new(session)),
        Err(failure) => {
            // SAFETY: forwarded from the caller.
            unsafe { write_error(error, error_len, &format!("{failure:#}")) };
            core::ptr::null_mut()
        }
    }
}

/// # Safety
/// Same input requirements as `kafes_session_new`.
unsafe fn start_session(
    config: Option<&KafesConfig>,
    launch: Option<&KafesLaunch>,
    callbacks: Option<&KafesCallbacks>,
) -> anyhow::Result<Session> {
    let (Some(config), Some(callbacks)) = (config, callbacks) else {
        anyhow::bail!("missing settings or callbacks");
    };
    // SAFETY: the header requires the string to be NULL or NUL-terminated.
    let fingerprint = unsafe { text(config.server_certificate_sha256) };
    let server_trust = match config.server_trust {
        TRUST_FIRST_USE => ServerTrust::FirstUse,
        TRUST_AUTHORITY => ServerTrust::Authority,
        TRUST_FINGERPRINT => ServerTrust::fingerprint(&fingerprint)?,
        other => anyhow::bail!("unknown server trust {other}"),
    };
    // SAFETY: the handle is NULL or borrowed for the duration of session creation.
    let entra = unsafe { config.entra.as_ref() }
        .map(|sign_in| {
            sign_in
                .ready()
                .cloned()
                .context("Microsoft Entra sign-in is incomplete.")
        })
        .transpose()?;
    // SAFETY: `launch` is NULL or valid, as the header requires.
    let launch = unsafe { launch.map(|launch| launch_from(launch)) }
        .filter(|launch| !launch.program.is_empty());
    let mode = match (config.full_desktop, launch) {
        (true, Some(_)) => anyhow::bail!("program launches require RemoteApp"),
        (true, None) => Mode::Desktop,
        (false, launch) => Mode::Apps {
            work_area: config.work_area,
            launch,
        },
    };
    // SAFETY: the header requires each string to be NULL or NUL-terminated.
    let settings = unsafe {
        Settings {
            host: text(config.host),
            entra,
            tailcat: if config.tailcat_helper.is_null() && config.tailcat_input.is_null() {
                None
            } else {
                Some(crate::tailcat::Tunnel {
                    helper: text(config.tailcat_helper).into(),
                    input: text(config.tailcat_input),
                    pairing: config.tailcat_pairing,
                })
            },
            username: text(config.username),
            password: text(config.password),
            domain: Some(text(config.domain)).filter(|domain| !domain.is_empty()),
            desktop_width: config.desktop_width,
            desktop_height: config.desktop_height,
            scale_percent: config.scale_percent,
            mode,
            command_key: if config.command_as_control {
                CommandKey::Control
            } else {
                CommandKey::Windows
            },
            clipboard: match config.clipboard_mode {
                1 => ClipboardMode::Text,
                2 => ClipboardMode::Full,
                _ => ClipboardMode::Off,
            },
            audio: config.audio,
            remove_echo: config.remove_echo,
            video: config.video,
            window_pictures: false,
            sharing: Sharing {
                microphone: config.microphone,
                camera: config.camera,
                screen: config.screen,
                folder: Some(text(config.shared_folder)).filter(|path| !path.is_empty()),
                files: Some(text(config.opened_files)).filter(|path| !path.is_empty()),
                printer: config.printer,
                print_failed: config.print_failed,
                notifications: config.notifications,
            },
            keyboard_layout: config.keyboard_layout,
            insecure: config.insecure,
            server_trust,
        }
    };
    Session::start(settings, *callbacks)
}

/// # Safety
///
/// `session` is NULL or came from `kafes_session_new` and was not freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_session_free(session: *mut Session) {
    if !session.is_null() {
        // SAFETY: guaranteed by the caller.
        drop(unsafe { Box::from_raw(session) });
    }
}

/// # Safety
///
/// `touches` has `count` entries.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_touch(
    session: Option<&mut Session>,
    touches: *const KafesTouch,
    count: usize,
) {
    let Some(session) = session else { return };
    if touches.is_null() {
        return;
    }
    // SAFETY: guaranteed by the caller.
    let touches = unsafe { std::slice::from_raw_parts(touches, count) };
    let touches: Vec<Touch> = touches
        .iter()
        .map(|touch| Touch {
            id: touch.id,
            phase: match touch.phase {
                0 => TouchPhase::Started,
                1 => TouchPhase::Moved,
                2 => TouchPhase::Ended,
                _ => TouchPhase::Canceled,
            },
            x: touch.x,
            y: touch.y,
            time: touch.time,
        })
        .collect();
    session.touch(&touches);
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_session_launch(
    session: Option<&mut Session>,
    launch: Option<&KafesLaunch>,
) -> bool {
    let (Some(session), Some(launch)) = (session, launch) else {
        return false;
    };
    // SAFETY: `launch` is valid.
    let launch = unsafe { launch_from(launch) };
    !launch.program.is_empty() && session.launch(&launch)
}

// Only plain, by-value arguments. Pointer and command validation stay explicit below.
macro_rules! session_call {
    ($name:ident($($arg:ident: $ty:ty),*) => $method:ident) => {
        #[unsafe(no_mangle)]
        pub extern "C" fn $name(session: Option<&mut Session>, $($arg: $ty),*) {
            if let Some(session) = session {
                session.$method($($arg),*);
            }
        }
    };
}

session_call!(kafes_mouse_move(x: u16, y: u16) => mouse_move);
session_call!(kafes_mouse_button(x: u16, y: u16, button: u8, pressed: bool) => mouse_button);
session_call!(kafes_mouse_wheel(vertical: bool, units: i16) => mouse_wheel);
session_call!(kafes_touches_forget() => forget_touches);
session_call!(kafes_key(mac_key_code: u16, pressed: bool) => key);
session_call!(kafes_keyboard_layout(layout: u32) => keyboard_layout);
session_call!(kafes_release_all() => release_all);
session_call!(kafes_window_activate(window_id: u32, active: bool) => activate_window);
session_call!(kafes_window_request_application_id(window_id: u32) => request_application_id);
session_call!(kafes_window_move(window_id: u32, frame: Rect) => move_window);
session_call!(kafes_set_work_area(work_area: Rect) => set_work_area);
session_call!(kafes_set_visible(visible: bool) => set_visible);
session_call!(kafes_network_changed(online: bool) => network_changed);
session_call!(kafes_poll_clipboard() => poll_clipboard);

/// # Safety
///
/// See `include/kafes.h`.
#[cfg(target_os = "ios")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_clipboard_next(
    session: Option<&mut Session>,
    context: *mut c_void,
    body: extern "C" fn(*mut c_void, *const u8, usize),
) -> u32 {
    use crate::clipboard::pasteboard::{Event, Kind};
    match session
        .and_then(Session::pasteboard)
        .and_then(|pasteboard| pasteboard.next())
    {
        None => 0,
        Some(Event::Wanted(Kind::Text)) => 1,
        Some(Event::Wanted(Kind::Image)) => 2,
        Some(Event::Copied(kind, data)) => {
            body(context, data.as_ptr(), data.len());
            if kind == Kind::Text { 3 } else { 4 }
        }
    }
}

/// # Safety
///
/// `data` is NULL or valid for `len` bytes. See `include/kafes.h`.
#[cfg(target_os = "ios")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_clipboard_answer(
    session: Option<&mut Session>,
    data: *const u8,
    len: usize,
) {
    if let Some(pasteboard) = session.and_then(Session::pasteboard) {
        // SAFETY: guaranteed by the caller.
        let data = (!data.is_null()).then(|| unsafe { std::slice::from_raw_parts(data, len) });
        pasteboard.answer(data);
    }
}

#[cfg(target_os = "ios")]
static PRINT: std::sync::OnceLock<extern "C" fn(*const c_char)> = std::sync::OnceLock::new();

#[cfg(target_os = "ios")]
#[unsafe(no_mangle)]
pub extern "C" fn kafes_set_print_handler(print: extern "C" fn(*const c_char)) {
    let _ = PRINT.set(print);
}

#[cfg(target_os = "ios")]
#[unsafe(no_mangle)]
pub extern "C" fn kafes_set_tunnel_handler(connect: crate::tailcat::Handler) {
    let _ = crate::tailcat::HANDLER.set(connect);
}

/// Hands a document from Windows to the app, which copies it before this returns.
#[cfg(target_os = "ios")]
pub(crate) fn print(document: &std::path::Path) {
    use std::os::unix::ffi::OsStrExt as _;
    let path = CString::new(document.as_os_str().as_bytes());
    if let (Some(print), Ok(path)) = (PRINT.get(), path) {
        print(path.as_ptr());
    }
}

#[cfg(target_os = "ios")]
#[unsafe(no_mangle)]
pub extern "C" fn kafes_clipboard_offer(session: Option<&mut Session>, text: bool, image: bool) {
    if let Some(pasteboard) = session.and_then(Session::pasteboard) {
        pasteboard.offer(text, image);
    }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_text(session: Option<&mut Session>, utf8: *const c_char) {
    if let Some(session) = session {
        // SAFETY: `utf8` is NULL or NUL-terminated.
        session.text(&unsafe { text(utf8) });
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn kafes_window_command(
    session: Option<&mut Session>,
    window_id: u32,
    command: u32,
) {
    if let Some(session) = session
        && let Ok(value) = u16::try_from(command)
        && let Ok(command) = SystemCommand::try_from(value)
    {
        session.window_command(window_id, command);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn kafes_notify_event(
    session: Option<&mut Session>,
    window_id: u32,
    icon_id: u32,
    message: u32,
) {
    if let Some(session) = session
        && let Ok(message) = NotifyEventMessage::try_from(message)
    {
        session.notify_event(window_id, icon_id, message);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn kafes_resize_desktop(
    session: Option<&mut Session>,
    width: u16,
    height: u16,
    scale_percent: u32,
) -> bool {
    session.is_some_and(|session| session.resize_desktop(width, height, scale_percent))
}

#[unsafe(no_mangle)]
pub extern "C" fn kafes_prepare_connection() {
    // A connection loads the roots itself if this fails, and reports why it can't.
    let _ = std::thread::Builder::new()
        .name("kafes-roots".to_owned())
        .spawn(ironrdp_tls::platform_root_certificates);
}

/// # Safety
///
/// `level` is NULL or NUL-terminated.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_init_logging(level: *const c_char) {
    use tracing_subscriber::EnvFilter;
    use tracing_subscriber::prelude::*;

    // SAFETY: guaranteed by the caller.
    let level = unsafe { text(level) };
    let filter = EnvFilter::try_new(if level.is_empty() {
        "warn"
    } else {
        level.as_str()
    })
    .unwrap_or_else(|_| EnvFilter::new("warn"));
    let _ = tracing_subscriber::registry()
        .with(filter)
        .with(
            tracing_subscriber::fmt::layer()
                .with_writer(std::io::stderr)
                .compact(),
        )
        .try_init();
}
