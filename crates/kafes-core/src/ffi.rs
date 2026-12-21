//! The C interface declared in `include/kafes.h`.

#![allow(unsafe_code)]

use core::ffi::{CStr, c_char, c_void};
use std::ffi::CString;

use ironrdp_rail::pdu::SystemCommand;

use crate::keymap::CommandKey;
use crate::session::{
    ClipboardMode, Cursor, Launch, MoveSize, Session, SessionState, Settings, Sharing, Sink,
};
use crate::trust::ServerTrust;
use crate::windows::{Icon, Rect, Window};

#[repr(C)]
#[derive(Clone, Copy)]
pub struct KafesRect {
    x: i32,
    y: i32,
    width: u32,
    height: u32,
}

impl From<Rect> for KafesRect {
    fn from(rect: Rect) -> Self {
        Self {
            x: rect.x,
            y: rect.y,
            width: rect.width,
            height: rect.height,
        }
    }
}

impl From<KafesRect> for Rect {
    fn from(rect: KafesRect) -> Self {
        Self {
            x: rect.x,
            y: rect.y,
            width: rect.width,
            height: rect.height,
        }
    }
}

#[repr(C)]
pub struct KafesConfig {
    host: *const c_char,
    username: *const c_char,
    password: *const c_char,
    domain: *const c_char,
    desktop_width: u16,
    desktop_height: u16,
    scale_percent: u32,
    work_area: KafesRect,
    full_desktop: bool,
    command_as_control: bool,
    clipboard_mode: u32,
    audio: bool,
    video: bool,
    microphone: bool,
    camera: bool,
    shared_folder: *const c_char,
    printer: bool,
    print_failed: Option<extern "C" fn()>,
    keyboard_layout: u32,
    insecure: bool,
    server_trust: u32,
    server_certificate_sha256: *const c_char,
    tailcat_helper: *const c_char,
    tailcat_input: *const c_char,
    entra: *const KafesEntra,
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
    frame: KafesRect,
    visible: KafesRect,
    is_visible: bool,
}

#[repr(C)]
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
#[derive(Clone, Copy, Default)]
pub struct KafesCallbacks {
    context: *mut c_void,
    state: Option<unsafe extern "C" fn(*mut c_void, u32, *const c_char)>,
    window_upserted: Option<unsafe extern "C" fn(*mut c_void, *const KafesWindow)>,
    window_deleted: Option<unsafe extern "C" fn(*mut c_void, u32)>,
    window_pixels:
        Option<unsafe extern "C" fn(*mut c_void, u32, u32, u32, KafesRect, *const u8, usize)>,
    window_icon: Option<unsafe extern "C" fn(*mut c_void, u32, bool, u32, u32, *const u8, usize)>,
    active_window: Option<unsafe extern "C" fn(*mut c_void, u32)>,
    z_order: Option<unsafe extern "C" fn(*mut c_void, *const u32, usize)>,
    text_input_area: Option<unsafe extern "C" fn(*mut c_void, bool, KafesRect)>,
    cursor: Option<unsafe extern "C" fn(*mut c_void, *const KafesCursor)>,
    application_id: Option<unsafe extern "C" fn(*mut c_void, u32, *const c_char)>,
    launch_result: Option<unsafe extern "C" fn(*mut c_void, *const c_char, bool, *const c_char)>,
    server_trusted: Option<unsafe extern "C" fn(*mut c_void, u32, *const c_char)>,
    move_size: Option<unsafe extern "C" fn(*mut c_void, u32, u32, u32, u32, u32, u32, i32, i32)>,
    window_pixels_owned:
        Option<unsafe extern "C" fn(*mut c_void, u32, u32, u32, KafesRect, *mut u8, usize)>,
    window_scroll:
        Option<unsafe extern "C" fn(*mut c_void, u32, u32, u32, KafesRect, *const u16, usize)>,
    desktop_reset: Option<unsafe extern "C" fn(*mut c_void)>,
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
        _: KafesRect,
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
// the session thread.
unsafe impl Send for KafesCallbacks {}

/// Text for a callback: interior NUL bytes, which C cannot carry, are dropped.
fn c_text(text: &str) -> CString {
    CString::new(text.replace('\0', "")).unwrap_or_default()
}

impl Sink for KafesCallbacks {
    fn state(&mut self, state: SessionState, message: &str) {
        let Some(callback) = self.state else { return };
        let state = match state {
            SessionState::Connected => 1,
            SessionState::Reconnecting => 2,
            SessionState::Ended => 3,
            SessionState::Failed => 4,
            SessionState::CertificateRefused => 5,
            SessionState::SignedOut => 6,
            SessionState::ResizeFallback => 7,
        };
        let message = c_text(message);
        // SAFETY: the pointer is valid for the call, as the header promises the callee.
        unsafe { callback(self.context, state, message.as_ptr()) }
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
            frame: window.frame.into(),
            visible: visible.unwrap_or_default().into(),
            is_visible: visible.is_some(),
        };
        // SAFETY: `info` and the title it points to outlive the call.
        unsafe { callback(self.context, &raw const info) }
    }

    fn window_deleted(&mut self, id: u32) {
        let Some(callback) = self.window_deleted else {
            return;
        };
        // SAFETY: plain values only.
        unsafe { callback(self.context, id) }
    }

    fn desktop_reset(&mut self) {
        if let Some(callback) = self.desktop_reset {
            // SAFETY: plain values only.
            unsafe { callback(self.context) }
        }
    }

    fn window_pixels(&mut self, id: u32, content: (u32, u32), region: Rect, bgra: &[u8]) {
        let Some(callback) = self.window_pixels else {
            return;
        };
        // SAFETY: the slice is valid for the call.
        unsafe {
            callback(
                self.context,
                id,
                content.0,
                content.1,
                region.into(),
                bgra.as_ptr(),
                bgra.len(),
            )
        }
    }

    fn window_pixels_owned(&mut self, id: u32, content: (u32, u32), region: Rect, bgra: Vec<u8>) {
        let Some(callback) = self.window_pixels_owned else {
            return self.window_pixels(id, content, region, &bgra);
        };
        let len = bgra.len();
        let pixels = Box::into_raw(bgra.into_boxed_slice()).cast::<u8>();
        // SAFETY: the receiver owns this independent allocation until kafes_pixels_free.
        unsafe {
            callback(
                self.context,
                id,
                content.0,
                content.1,
                region.into(),
                pixels,
                len,
            )
        }
    }

    fn accepts_window_scrolls(&self) -> bool {
        self.window_scroll.is_some() && self.window_pixels.is_some()
    }

    fn window_scroll(&mut self, id: u32, content: (u32, u32), region: Rect, rows: &[u16]) {
        if let Some(callback) = self.window_scroll {
            // SAFETY: the immutable row list lives for the duration of the call.
            unsafe {
                callback(
                    self.context,
                    id,
                    content.0,
                    content.1,
                    region.into(),
                    rows.as_ptr(),
                    rows.len(),
                )
            }
        }
    }

    fn window_icon(&mut self, id: u32, big: bool, icon: &Icon) {
        let Some(callback) = self.window_icon else {
            return;
        };
        // SAFETY: the slice is valid for the call.
        unsafe {
            callback(
                self.context,
                id,
                big,
                icon.width,
                icon.height,
                icon.rgba.as_ptr(),
                icon.rgba.len(),
            )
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
            unsafe {
                callback(
                    self.context,
                    area.is_some(),
                    area.unwrap_or_default().into(),
                )
            }
        }
    }

    fn cursor(&mut self, cursor: Cursor<'_>) {
        let Some(callback) = self.cursor else { return };
        let info = match cursor {
            Cursor::Default | Cursor::Hidden => KafesCursor {
                kind: if cursor == Cursor::Default { 0 } else { 1 },
                width: 0,
                height: 0,
                hotspot_x: 0,
                hotspot_y: 0,
                rgba: core::ptr::null(),
                rgba_len: 0,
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

    fn application_id(&mut self, window_id: u32, application_id: &str) {
        let Some(callback) = self.application_id else {
            return;
        };
        let application_id = c_text(application_id);
        // SAFETY: the pointer is valid for the call.
        unsafe { callback(self.context, window_id, application_id.as_ptr()) }
    }

    fn launch_result(&mut self, program: &str, ok: bool, detail: &str) {
        let Some(callback) = self.launch_result else {
            return;
        };
        let (program, detail) = (c_text(program), c_text(detail));
        // SAFETY: the pointers are valid for the call.
        unsafe { callback(self.context, program.as_ptr(), ok, detail.as_ptr()) }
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
        let (min, max) = (move_size.min_size, move_size.max_size);
        // SAFETY: plain values only.
        unsafe {
            callback(
                self.context,
                id,
                u32::from(move_size.kind as u16),
                min.0,
                min.1,
                max.0,
                max.1,
                move_size.grab.0,
                move_size.grab.1,
            );
        }
    }

    fn move_size_ended(&mut self, id: u32) {
        let Some(callback) = self.move_size else {
            return;
        };
        // SAFETY: plain values only.
        unsafe { callback(self.context, id, MOVE_SIZE_ENDED, 0, 0, 0, 0, 0, 0) }
    }
}

pub struct KafesSession(Session);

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

pub struct KafesEntra(crate::entra::SignIn);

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
    remember: bool,
    saved_profile: *const c_char,
    error: *mut c_char,
    error_len: usize,
) -> *mut KafesEntra {
    // SAFETY: all inputs are NUL-terminated as required by the header.
    match unsafe {
        crate::entra::SignIn::begin(
            text(host),
            text(username),
            &text(setup),
            text(redirect),
            broker,
            crate::tailcat::Tunnel {
                helper: text(tailcat_helper).into(),
                input: text(tailcat_input),
            },
            crate::entra::CacheOptions {
                remember,
                saved_profile: (!saved_profile.is_null())
                    .then(|| text(saved_profile))
                    .as_deref(),
            },
        )
    } {
        Ok(request) => Box::into_raw(Box::new(KafesEntra(request))),
        Err(failure) => {
            // SAFETY: forwarded from the caller.
            unsafe { write_error(error, error_len, &failure.to_string()) };
            core::ptr::null_mut()
        }
    }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_entra_setup(handle: *const KafesEntra) -> *const c_char {
    // SAFETY: the caller holds a live handle throughout the borrow.
    unsafe { (*handle).0.setup.as_ptr() }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_entra_url(handle: *const KafesEntra) -> *const c_char {
    // SAFETY: the caller holds a live handle throughout the borrow.
    unsafe { (*handle).0.url.as_ptr() }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_entra_complete(
    handle: *mut KafesEntra,
    callback: *const c_char,
    error: *mut c_char,
    error_len: usize,
) -> bool {
    // SAFETY: the caller holds exclusive access and the callback is a C string.
    match unsafe { (*handle).0.complete(&text(callback)) } {
        Ok(()) => true,
        Err(failure) => {
            // SAFETY: forwarded from the caller.
            unsafe { write_error(error, error_len, &failure.to_string()) };
            false
        }
    }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_entra_profile_id(handle: *const KafesEntra) -> *const c_char {
    // SAFETY: the caller holds a live handle throughout the borrow.
    unsafe { &(*handle).0.ready }
        .as_ref()
        .map_or(core::ptr::null(), |auth| auth.profile_id.as_ptr())
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_entra_is_current(handle: *const KafesEntra) -> bool {
    // SAFETY: the caller holds a live handle throughout the borrow.
    unsafe { &(*handle).0.ready }
        .as_ref()
        .is_some_and(|auth| auth.is_current())
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_entra_remember(handle: *mut KafesEntra) -> bool {
    // SAFETY: the caller owns the live sign-in until this call returns.
    unsafe { (*handle).0.remember() }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_entra_forget(host: *const c_char, username: *const c_char) -> bool {
    // SAFETY: both strings are NUL-terminated as required by the header.
    unsafe { crate::entra::SignIn::forget(&text(host), &text(username)) }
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
    unsafe { crate::entra::SignIn::forget_status(&text(host), &text(username)) }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_entra_free(handle: *mut KafesEntra) {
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
    config: *const KafesConfig,
    launch: *const KafesLaunch,
    callbacks: *const KafesCallbacks,
    error: *mut c_char,
    error_len: usize,
) -> *mut KafesSession {
    // SAFETY: the header requires valid pointers; NULL is checked.
    let (Some(config), Some(callbacks)) =
        (unsafe { config.as_ref() }, unsafe { callbacks.as_ref() })
    else {
        // SAFETY: forwarded from the caller.
        unsafe { write_error(error, error_len, "missing settings or callbacks") };
        return core::ptr::null_mut();
    };
    // SAFETY: the header requires the string to be NULL or NUL-terminated.
    let fingerprint = unsafe { text(config.server_certificate_sha256) };
    let server_trust = match config.server_trust {
        TRUST_FIRST_USE => Ok(ServerTrust::FirstUse),
        TRUST_AUTHORITY => Ok(ServerTrust::Authority),
        TRUST_FINGERPRINT => ServerTrust::fingerprint(&fingerprint),
        other => Err(anyhow::anyhow!("unknown server trust {other}")),
    };
    let server_trust = match server_trust {
        Ok(server_trust) => server_trust,
        Err(failure) => {
            // SAFETY: forwarded from the caller.
            unsafe { write_error(error, error_len, &format!("{failure:#}")) };
            return core::ptr::null_mut();
        }
    };
    // SAFETY: the handle is NULL or borrowed for the duration of session creation.
    let entra = if let Some(sign_in) = unsafe { config.entra.as_ref() } {
        let Some(authorization) = sign_in.0.ready.clone() else {
            // SAFETY: forwarded from the caller.
            unsafe { write_error(error, error_len, "Microsoft Entra sign-in is incomplete.") };
            return core::ptr::null_mut();
        };
        Some(authorization)
    } else {
        None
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
                })
            },
            username: text(config.username),
            password: text(config.password),
            domain: Some(text(config.domain)).filter(|domain| !domain.is_empty()),
            desktop_width: config.desktop_width,
            desktop_height: config.desktop_height,
            scale_percent: config.scale_percent,
            work_area: config.work_area.into(),
            full_desktop: config.full_desktop,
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
            video: config.video,
            sharing: Sharing {
                microphone: config.microphone,
                camera: config.camera,
                folder: Some(text(config.shared_folder)).filter(|path| !path.is_empty()),
                printer: config.printer,
                print_failed: config.print_failed,
            },
            keyboard_layout: config.keyboard_layout,
            insecure: config.insecure,
            server_trust,
        }
    };
    // SAFETY: `launch` is NULL or valid, as the header requires.
    let launch = unsafe { launch.as_ref().map(|launch| launch_from(launch)) }
        .filter(|launch| !launch.program.is_empty());
    match Session::start(settings, launch, *callbacks) {
        Ok(session) => Box::into_raw(Box::new(KafesSession(session))),
        Err(failure) => {
            // SAFETY: forwarded from the caller.
            unsafe { write_error(error, error_len, &format!("{failure:#}")) };
            core::ptr::null_mut()
        }
    }
}

/// # Safety
///
/// `session` is NULL or came from `kafes_session_new` and was not freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_session_free(session: *mut KafesSession) {
    if !session.is_null() {
        // SAFETY: guaranteed by the caller.
        drop(unsafe { Box::from_raw(session) });
    }
}

/// # Safety
///
/// `session` is NULL or a live session.
unsafe fn live<'a>(session: *mut KafesSession) -> Option<&'a mut Session> {
    // SAFETY: guaranteed by the caller; the header confines calls to one thread.
    unsafe { session.as_mut() }.map(|session| &mut session.0)
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_session_launch(
    session: *mut KafesSession,
    launch: *const KafesLaunch,
) -> bool {
    // SAFETY: guaranteed by the caller.
    let (Some(session), Some(launch)) = (unsafe { live(session) }, unsafe { launch.as_ref() })
    else {
        return false;
    };
    // SAFETY: `launch` is valid.
    let launch = unsafe { launch_from(launch) };
    !launch.program.is_empty() && session.launch(&launch)
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_mouse_move(session: *mut KafesSession, x: u16, y: u16) {
    // SAFETY: guaranteed by the caller.
    if let Some(session) = unsafe { live(session) } {
        session.mouse_move(x, y);
    }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_mouse_button(
    session: *mut KafesSession,
    x: u16,
    y: u16,
    button: u8,
    pressed: bool,
) {
    // SAFETY: guaranteed by the caller.
    if let Some(session) = unsafe { live(session) } {
        session.mouse_button(x, y, button, pressed);
    }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_mouse_wheel(session: *mut KafesSession, vertical: bool, units: i16) {
    // SAFETY: guaranteed by the caller.
    if let Some(session) = unsafe { live(session) } {
        session.mouse_wheel(vertical, units);
    }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_key(session: *mut KafesSession, mac_key_code: u16, pressed: bool) {
    // SAFETY: guaranteed by the caller.
    if let Some(session) = unsafe { live(session) } {
        session.key(mac_key_code, pressed);
    }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_text(session: *mut KafesSession, utf8: *const c_char) {
    // SAFETY: guaranteed by the caller.
    if let Some(session) = unsafe { live(session) } {
        // SAFETY: `utf8` is NULL or NUL-terminated.
        session.text(&unsafe { text(utf8) });
    }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_release_all(session: *mut KafesSession) {
    // SAFETY: guaranteed by the caller.
    if let Some(session) = unsafe { live(session) } {
        session.release_all();
    }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_window_activate(
    session: *mut KafesSession,
    window_id: u32,
    active: bool,
) {
    // SAFETY: guaranteed by the caller.
    if let Some(session) = unsafe { live(session) } {
        session.activate_window(window_id, active);
    }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_window_command(
    session: *mut KafesSession,
    window_id: u32,
    command: u32,
) {
    // SAFETY: guaranteed by the caller.
    let Some(session) = (unsafe { live(session) }) else {
        return;
    };
    if let Some(command) = u16::try_from(command)
        .ok()
        .and_then(|command| SystemCommand::try_from(command).ok())
    {
        session.window_command(window_id, command);
    }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_window_request_application_id(
    session: *mut KafesSession,
    window_id: u32,
) {
    // SAFETY: guaranteed by the caller.
    if let Some(session) = unsafe { live(session) } {
        session.request_application_id(window_id);
    }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_window_move(
    session: *mut KafesSession,
    window_id: u32,
    frame: KafesRect,
) {
    // SAFETY: guaranteed by the caller.
    if let Some(session) = unsafe { live(session) } {
        session.move_window(window_id, frame.into());
    }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_resize_desktop(
    session: *mut KafesSession,
    width: u16,
    height: u16,
    scale_percent: u32,
) -> bool {
    // SAFETY: guaranteed by the caller.
    unsafe { live(session) }
        .is_some_and(|session| session.resize_desktop(width, height, scale_percent))
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_set_work_area(session: *mut KafesSession, work_area: KafesRect) {
    // SAFETY: guaranteed by the caller.
    if let Some(session) = unsafe { live(session) } {
        session.set_work_area(work_area.into());
    }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_keyboard_layout(session: *mut KafesSession, layout: u32) {
    // SAFETY: guaranteed by the caller.
    if let Some(session) = unsafe { live(session) } {
        session.keyboard_layout(layout);
    }
}

/// # Safety
///
/// See `include/kafes.h`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kafes_poll_clipboard(session: *mut KafesSession) {
    // SAFETY: guaranteed by the caller.
    if let Some(session) = unsafe { live(session) } {
        session.poll_clipboard();
    }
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
