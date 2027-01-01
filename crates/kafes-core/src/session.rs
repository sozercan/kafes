//! One RemoteApp or desktop session. Runs IronRDP and delivers updates to the Mac.

pub use crate::clipboard::ClipboardMode;
use crate::clipboard::{ClipboardWaker, NativeClipboard};
use crate::input::{Input, InputQueue};
use core::num::NonZeroU16;
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::Context as _;
use ironrdp::client::config::{ClipboardType, Config, ConfigBuilder, Destination};
use ironrdp::client::output_channel::{OutputEventReceiver, output_channel};
use ironrdp::client::rail::{RailControlEvent, RailInputEvent};
use ironrdp::client::rdp::{
    AutoReconnectDecision, DisplayResizeFallbackReason, RdpClient, RdpInputEvent, RdpOutputEvent,
};

use ironrdp::input::{MouseButton, MousePosition, Operation};
use ironrdp::pdu::rdp::capability_sets::{MajorPlatformType, RailSupportLevel};
use ironrdp::pdu::rdp::server_error_info::{ErrorInfo, ProtocolIndependentCode};
use ironrdp::rdpei::contact::TouchFrameBuilder;
pub use ironrdp::rdpei::contact::TouchPhase;
use ironrdp::session::GracefulDisconnectReason;
use ironrdp_egfx::compositor::{
    WindowPicture, WindowPixelFormat, WindowScrollSubscription, WindowUpdate,
};
use ironrdp_rail::pdu::{
    ActivatePdu, ClientStatusPdu, ClientSystemParameter, ExecutePdu, ExecuteResult,
    GetApplicationIdRequestPdu, LanguageImeInfoPdu, LanguageProfileType, LocalMoveSizePdu,
    MinMaxInfoPdu, NotifyEventMessage, NotifyEventPdu, RailGuid, Rectangle, SystemCommand,
    SystemCommandPdu, SystemParameterRectangle, WindowMovePdu,
};
use tokio::sync::{mpsc, watch};
use tokio::time::Instant;
use tracing::{debug, info, warn};

pub use ironrdp_rail::pdu::MoveSizeType;

use crate::device_thread::DeviceThreads;
use crate::drives::Devices;
use crate::keymap::{self, CommandKey};
use crate::notifications::{self, Message, Notification};
use crate::trust::{ServerTrust, TrustGuard};
use crate::video::Picture;
use crate::windows::{
    Balloon, Change, Icon, Margins, NotifyIcon, Rect, ResizeMargins, Window, WindowModel,
};

/// How many times an interrupted session reconnects before giving up.
///
/// A refused sign-in counts as well, and Windows 11 locks an account after ten by default. So
/// rather wait longer than try more often.
const MAX_RECONNECT_ATTEMPTS: u32 = 5;

/// How many windows without an announcement Kafes keeps in mind.
const MAX_UNSEEN: usize = 1024;

/// How long to wait before a reconnection, on top of the second IronRDP waits itself. The
/// waits grow so that a PC has about a minute to come back.
fn reconnect_delay(attempt: u32) -> Duration {
    Duration::from_secs(match attempt {
        0 | 1 => 0,
        2 => 3,
        3 => 10,
        4 => 20,
        _ => 25,
    })
}

/// How long a network that just changed gets to settle, instead of a longer
/// `reconnect_delay`. A Mac that wakes up or joins a network reports several changes.
const NETWORK_SETTLE_TIME: Duration = Duration::from_secs(2);

/// How often an offline Mac looks for a local way to the PC.
const LOCAL_ROUTE_INTERVAL: Duration = Duration::from_secs(5);

/// What decides when an interrupted session reconnects.
struct Network {
    /// Whether the Mac is online. Also sent again when the Mac wakes up.
    online: watch::Receiver<bool>,
    /// The PC, unless a tunnel leads to it, which always needs the internet.
    pc: Option<(String, u16)>,
}

impl Network {
    /// Waits for the right time to reconnect. No attempt is made while the Mac is offline,
    /// so that they are not used up. A change during a failed attempt makes the next one
    /// start soon.
    async fn ready(&mut self, attempt: u32) {
        let mut ready = Instant::now() + reconnect_delay(attempt);
        loop {
            let online = *self.online.borrow();
            tokio::select! {
                biased;
                changed = self.online.changed() => {
                    if changed.is_err() {
                        return;
                    }
                    let settled = Instant::now() + NETWORK_SETTLE_TIME;
                    ready = if online { ready.min(settled) } else { settled };
                }
                () = tokio::time::sleep_until(ready), if online => return,
                () = local_route(self.pc.as_ref(), ready), if !online => return,
            }
        }
    }
}

/// Waits until the Mac can reach `pc` without a network that macOS considers online, such as
/// in a virtual machine or on the other end of a cable, but at least until `ready`.
async fn local_route(pc: Option<&(String, u16)>, ready: Instant) {
    let Some((host, port)) = pc else {
        return core::future::pending().await;
    };
    tokio::time::sleep_until(ready).await;
    while !has_route(host, *port).await {
        tokio::time::sleep(LOCAL_ROUTE_INTERVAL).await;
    }
}

/// Whether macOS knows a way to `host`. Connecting a UDP socket sends nothing.
async fn has_route(host: &str, port: u16) -> bool {
    let Ok(addresses) = tokio::net::lookup_host((host, port)).await else {
        return false;
    };
    for address in addresses {
        let any: std::net::IpAddr = if address.is_ipv4() {
            std::net::Ipv4Addr::UNSPECIFIED.into()
        } else {
            std::net::Ipv6Addr::UNSPECIFIED.into()
        };
        if let Ok(socket) = tokio::net::UdpSocket::bind((any, 0)).await
            && socket.connect(address).await.is_ok()
        {
            return true;
        }
    }
    false
}

/// How long one address of the server may take to answer. macOS would wait over a minute,
/// and a Mac that just woke up could spend that on a network it already left.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);

/// How long windows from before a reconnection may wait for the server to list them again.
const SYNCHRONIZE_TIMEOUT: Duration = Duration::from_secs(10);

/// Connection settings for one session.
#[derive(Clone)]
pub struct Settings {
    /// `host` or `host:port`.
    pub host: String,
    /// Optional tunnel to that same host. TLS and NLA still use its name.
    pub tailcat: Option<crate::tailcat::Tunnel>,
    /// A completed, host-bound Entra sign-in. Requires Tailcat.
    pub entra: Option<crate::entra::Authorization>,
    pub username: String,
    pub password: String,
    pub domain: Option<String>,
    pub mode: Mode,
    /// The session desktop in pixels: the Mac display at its backing resolution.
    pub desktop_width: u16,
    pub desktop_height: u16,
    /// Windows display scaling in percent, 100 to 500.
    pub scale_percent: u32,
    pub command_key: CommandKey,
    /// Share the clipboard with the Mac pasteboard. The session must then be started on the
    /// main thread, where the pasteboard lives.
    pub clipboard: ClipboardMode,
    pub audio: bool,
    /// Records the microphone without the sound of the default output device.
    pub remove_echo: bool,
    pub video: bool,
    /// Whether the sink paints large H.264 pictures itself. `Session::start` asks it.
    pub window_pictures: bool,
    pub sharing: Sharing,
    /// Windows keyboard layout or 0 to keep the server's choice.
    pub keyboard_layout: u32,
    /// Connect without NLA. Only for the mock host.
    pub insecure: bool,
    /// The server certificates to accept.
    pub server_trust: ServerTrust,
}

/// Only RemoteApp negotiates a work area and accepts a startup program.
#[derive(Clone)]
pub enum Mode {
    Desktop,
    Apps {
        work_area: Rect,
        launch: Option<Launch>,
    },
}

/// Local devices that the user chose to share with this PC.
#[derive(Default, Clone, Debug)]
pub struct Sharing {
    pub microphone: bool,
    pub camera: bool,
    /// Offers a window or screen that the user picks on the Mac as another camera.
    pub screen: bool,
    pub folder: Option<String>,
    /// Holds the Mac files opened in Windows apps, which reach them as `\\tsclient\Kafes`.
    pub files: Option<String>,
    pub printer: bool,
    /// Print jobs may finish after the RDP session and its sink have gone away.
    pub print_failed: Option<extern "C" fn()>,
    /// Listens to the helper on the PC, which tells of the notifications of Windows apps.
    pub notifications: bool,
}

impl Sharing {
    fn backend(&self) -> anyhow::Result<Option<Devices>> {
        use ironrdp_rdpdr_native::printer::PrintTarget;

        if self.folder.is_none() && self.files.is_none() && !self.printer {
            return Ok(None);
        }
        let mut devices = Devices::new(self.folder.as_deref(), self.files.as_deref())?;
        if self.printer {
            #[cfg(target_os = "ios")]
            {
                let target = PrintTarget::PdfHandler(Arc::new(crate::ffi::print));
                devices = devices.with_printer("Kafes Printer", target);
            }
            #[cfg(not(target_os = "ios"))]
            {
                let report = self.print_failed;
                let target = PrintTarget::DefaultPdfPrinter(Arc::new(move || {
                    if let Some(report) = report {
                        report();
                    }
                }));
                devices = devices.with_printer("Mac Printer", target);
            }
        }
        Ok(Some(devices))
    }
}

impl Settings {
    fn sharing(&self) -> Sharing {
        if self.insecure {
            // The helper hears nothing from this Mac.
            Sharing {
                notifications: self.sharing.notifications,
                ..Sharing::default()
            }
        } else {
            self.sharing.clone()
        }
    }
}

/// A program to start in the session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Launch {
    /// A path on the server, a published alias such as `||notepad`, or an app user model ID.
    pub program: String,
    pub arguments: String,
    pub working_directory: String,
    /// Whether `program` is an app user model ID rather than a path.
    pub is_app_user_model_id: bool,
}

/// Discriminants match KAFES_STATE_* in kafes.h.
#[repr(u32)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SessionState {
    Connected = 1,
    Reconnecting = 2,
    /// The session ended normally.
    Ended = 3,
    /// The connection could not be made or was lost.
    Failed = 4,
    /// The server presented a certificate the session does not trust, so the session
    /// ended before the password was sent. The message is the certificate's SHA-256
    /// fingerprint.
    CertificateRefused = 5,
    /// Windows signed the session out, so nothing is left running in it. It does that on
    /// its own about 20 seconds after the last RemoteApp program closes.
    SignedOut = 6,
    /// The replacement connection already requests the last submitted desktop dimensions.
    ResizeFallback = 7,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Cursor<'a> {
    Default,
    Hidden,
    /// RGBA8888 rows, top-down, with the hotspot in pixels.
    Bitmap {
        width: u16,
        height: u16,
        hotspot_x: u16,
        hotspot_y: u16,
        rgba: &'a [u8],
    },
}

/// A move or resize that Windows left to the Mac: the user pressed the mouse button on a
/// window's title bar or edge, and the Mac now moves the window with the pointer. When the
/// button comes up, the Mac sends the window's new frame with `Session::move_window` and
/// then the button release, which ends the move on the server.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MoveSize {
    /// The dragged edge or corner, or `MoveSizeType::Move` for the title bar.
    pub kind: MoveSizeType,
    /// The smallest whole-window size the window accepts, in desktop pixels.
    pub min_size: (u32, u32),
    /// The largest whole-window size the window accepts, in desktop pixels.
    pub max_size: (u32, u32),
    /// For a move, where the pointer holds the window: its offset from the window's
    /// top-left corner, in desktop pixels. Windows may resize the window as the move
    /// starts, such as when it restores a maximized window, so this places the window
    /// under the pointer where the frame from before the press would not. `(0, 0)` for a
    /// resize.
    pub grab: (i32, i32),
}

impl MoveSize {
    /// The move or resize a Move/Size Start PDU begins, with the sizes in the Min Max
    /// Info PDU Windows sends just before it.
    fn new(start: &LocalMoveSizePdu, limits: Option<&MinMaxInfoPdu>, margins: Margins) -> Self {
        // The Mac tracks the window order's frame. Windows counts the resize
        // margins in both track sizes, even when they have no pixels.
        let length = |limit: i16, start: u32, end: u32| {
            u32::try_from(limit)
                .unwrap_or(0)
                .saturating_sub(start.saturating_add(end))
        };
        let size = |width, height| {
            (
                length(width, margins.left, margins.right),
                length(height, margins.top, margins.bottom),
            )
        };
        // Minimum track size, then maximum track size.
        let (min_size, max_size) = limits.map_or(((0, 0), (u32::MAX, u32::MAX)), |info| {
            (
                size(info.values[4], info.values[5]),
                size(info.values[6], info.values[7]),
            )
        });
        let kind = start.move_size_type;
        let grab = if kind == MoveSizeType::Move {
            (i32::from(start.x), i32::from(start.y))
        } else {
            (0, 0)
        };
        Self {
            kind,
            min_size,
            max_size,
            grab,
        }
    }
}

/// Receives session events. Every method but `clipboard_waker` is called on the session's own
/// thread.
/// What `Sink::window_picture` paints. See `window_picture` in kafes.h.
pub struct PicturePaint<'a> {
    /// A CVPixelBuffer with 8-bit luma and interleaved chroma planes, valid for the call.
    pub image: *mut std::ffi::c_void,
    pub regions: &'a [Rect],
    pub mapped: (u32, u32),
    pub opaque: bool,
}

pub trait Sink: Send + 'static {
    /// Called once as the session starts. The result runs on any thread when
    /// `Session::poll_clipboard` has something to do, and not again before that is called.
    /// It must not block.
    fn clipboard_waker(&self) -> Option<Box<dyn Fn() + Send>> {
        None
    }
    fn state(&mut self, state: SessionState, message: &str);
    /// The session connected, trusting the server as `trust` says. Called before
    /// `SessionState::Connected`, after every connection, reconnects included.
    fn server_trusted(&mut self, trust: &ServerTrust);
    /// A window is new or changed. `visible` is the part to show, in desktop pixels;
    /// `None` means the window is hidden or minimized.
    fn window_upserted(&mut self, window: &Window, visible: Option<Rect>);
    fn window_deleted(&mut self, id: u32);
    /// The graphics pipeline reset or reactivated, even if the resolution stayed the same.
    /// RemoteApp sessions report only a new resolution, before the windows on it.
    fn desktop_reset(&mut self, _width: u32, _height: u32) {}
    /// New pixels for `region` of a window's content. `content` is the size of the bitmap
    /// to fit to the whole window frame. `region` is in bitmap pixels, and `bgra` holds
    /// premultiplied BGRA8888 pixels, row-major. Full desktop sessions send the
    /// entire display as id 0, without any window orders.
    fn window_pixels(&mut self, id: u32, content: (u32, u32), region: Rect, bgra: &[u8]);
    /// A crop of the desktop may contain other windows. Never offer it as a private window capture.
    fn desktop_crop(&mut self, id: u32, content: (u32, u32), region: Rect, bgra: &[u8]) {
        self.window_pixels(id, content, region, bgra);
    }
    /// Whether `window_picture` can come in place of the pixels of large H.264 pictures.
    fn accepts_window_pictures(&self) -> bool {
        false
    }
    /// A decoded picture to paint into parts of a window. The sink can retain its CVPixelBuffer.
    fn window_picture(&mut self, _id: u32, _content: (u32, u32), _picture: &PicturePaint<'_>) {}
    /// A large standalone update. Asynchronous sinks can keep the allocation.
    fn window_pixels_owned(&mut self, id: u32, content: (u32, u32), region: Rect, bgra: Vec<u8>) {
        self.window_pixels(id, content, region, &bgra);
    }
    /// What comes until the call with `false` belongs to one frame, to be shown at once.
    fn frame(&mut self, _open: bool) {}
    /// Opt in only when the sink retains the window bitmap and processes every
    /// paint and row copy in order.
    fn accepts_window_scrolls(&self) -> bool {
        false
    }
    /// Copy the original rows at the same x coordinates into the region.
    fn window_scroll(&mut self, _id: u32, _content: (u32, u32), _region: Rect, _rows: &[u16]) {}
    fn window_icon(&mut self, id: u32, big: bool, icon: &Icon);
    fn active_window(&mut self, id: Option<u32>);
    fn z_order(&mut self, ids: &[u32]);
    fn cursor(&mut self, cursor: Cursor<'_>);
    fn text_input_area(&mut self, _area: Option<Rect>) {}
    fn application_id(&mut self, window_id: u32, application_id: &str);
    fn launch_result(&mut self, program: &str, failure: Option<String>);
    /// A notification area icon is new or changed.
    fn notify_icon(&mut self, _icon: &NotifyIcon) {}
    fn notify_icon_deleted(&mut self, _window_id: u32, _id: u32) {}
    fn balloon(&mut self, _balloon: &Balloon) {}
    /// The user started moving or resizing a window, which the Mac now does locally.
    fn move_size_started(&mut self, id: u32, move_size: MoveSize);
    /// The server ended a move or resize, after the button release or because it was
    /// cancelled, such as with Escape.
    fn move_size_ended(&mut self, id: u32);
    /// A program needs the display to stay on, such as for a video or a call, or no longer.
    fn display_required(&mut self, _required: bool) {}
    /// Whether Windows takes fingers now, or only a mouse.
    fn touch_available(&mut self, _available: bool) {}
    /// A Windows app posted a notification, on a PC with the helper.
    fn notification(&mut self, _notification: &Notification) {}
    /// It was dismissed on the PC, or its app took it back. Also called for ones from before.
    fn notification_removed(&mut self, _id: u32) {}
    /// Windows does not let the helper see notifications.
    fn notifications_denied(&mut self) {}
}

/// A finger on the screen, at a desktop position in pixels.
#[derive(Debug, Clone, Copy)]
pub struct Touch {
    /// Tells it from the other fingers for as long as it is down.
    pub id: u64,
    pub phase: TouchPhase,
    pub x: i32,
    pub y: i32,
    /// In microseconds, on any clock that does not go back.
    pub time: u64,
}

/// The handle the embedding app keeps. Dropping it ends the session.
pub struct Session {
    can_resize: Arc<AtomicBool>,
    full_desktop: bool,
    input: Arc<InputQueue>,
    resize_margins: ResizeMargins,
    work_area: Arc<Mutex<Rect>>,
    command_key: CommandKey,
    clipboard: Option<NativeClipboard>,
    clipboard_waker: ClipboardWaker,
    network: watch::Sender<bool>,
    touches: Mutex<TouchFrameBuilder>,
    /// Shared with `DeviceThreads`.
    closing: Arc<AtomicBool>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl Session {
    /// Starts connecting.
    pub fn start(mut settings: Settings, sink: impl Sink) -> anyhow::Result<Self> {
        settings.window_pictures = sink.accepts_window_pictures();
        let desktop = Rect {
            x: 0,
            y: 0,
            width: u32::from(settings.desktop_width),
            height: u32::from(settings.desktop_height),
        };
        let command_key = settings.command_key;
        let trust = TrustGuard::new(settings.server_trust.clone());
        let (notices, waiting_notices) = settings
            .sharing
            .notifications
            .then(|| mpsc::channel(notifications::WAITING))
            .unzip();
        let (config, devices) = build_config(&settings, &trust, notices)?;
        let (initial_work_area, launch) = match settings.mode {
            Mode::Apps { work_area, launch } => (Some(work_area), launch),
            Mode::Desktop => (None, None),
        };
        let full_desktop = initial_work_area.is_none();
        // Peer enrollment never reads or updates password-session certificate pins.
        let trust = settings.entra.is_none().then_some(trust);

        // A single graphics event can contain a full Retina frame. IronRDP
        // backpressures incremental updates, so keep only a few in flight.
        let (output_sender, output_receiver) = output_channel(4);
        let port = config.destination().port();
        let pc = settings
            .tailcat
            .is_none()
            .then(|| (config.destination().name().to_owned(), port));
        let mut client = RdpClient::new(config, output_sender)
            .with_auto_reconnect(MAX_RECONNECT_ATTEMPTS)
            // A Mac can be offline for hours. `Network` decides when to go on.
            .with_auto_reconnect_decision_timeout(Duration::MAX)
            .with_desktop_updates();
        let input = client.input_sender();
        let closing = Arc::new(AtomicBool::new(false));
        if let Some(factory) = devices {
            client = client.with_rdpdr_backend_factory(Box::new(DeviceThreads {
                factory,
                session: input.clone(),
                closing: closing.clone(),
            }));
        }
        if let Some(tunnel) = settings.tailcat {
            // A reconnect is not the time to wait for somebody at the PC.
            let pairing = AtomicBool::new(tunnel.pairing);
            client = client.with_direct_stream_factory(move || {
                let mut tunnel = tunnel.clone();
                tunnel.pairing = pairing.swap(false, Ordering::Relaxed);
                tunnel.open(port)
            });
        }

        let clipboard_waker = ClipboardWaker::new(sink.clipboard_waker());
        let opened =
            crate::clipboard::open(settings.clipboard, input.clone(), clipboard_waker.clone());
        let (client, clipboard) = match opened {
            Some((clipboard, factory)) => (
                client.with_cliprdr_backend_factory(factory),
                Some(clipboard),
            ),
            None => (client, None),
        };

        if let Some(launch) = launch {
            // The client holds the launch until the RemoteApp channel is ready.
            input
                .try_send_rail_execute(execute_pdu(&launch))
                .map_err(|_| anyhow::anyhow!("unable to queue the program launch"))?;
        }

        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("kafes-rdp")
            .enable_all()
            .build()
            .context("unable to start the session runtime")?;
        let input = Arc::new(InputQueue::new(input));
        runtime.spawn(input.clone().run());
        let mut router = Router::new(desktop, full_desktop, sink);
        router.notices = waiting_notices;
        let requests = input.clone();
        router.repaint = Box::new(move |window_id| {
            requests.push(Input::Event(RdpInputEvent::RepaintWindow { window_id }))
        });
        let resize_margins = router.model.resize_margins.clone();
        let work_area = router.model.work_area.clone();
        if let Some(area) = initial_work_area {
            *work_area.lock().expect("work area") = area;
        }
        let can_resize = router.can_resize.clone();
        let (network, online) = watch::channel(true);
        let reconnects = Network { online, pc };
        let thread = std::thread::Builder::new()
            .name("kafes-session".to_owned())
            .spawn(move || {
                let pump = runtime.spawn(pump(output_receiver, router, trust, reconnects));
                runtime.block_on(client.run());
                // The pump ends once it has delivered the final event.
                if let Err(error) = runtime.block_on(pump) {
                    warn!(%error, "Session event pump failed");
                }
            })
            .context("unable to start the session thread")?;

        Ok(Self {
            can_resize,
            full_desktop,
            input,
            resize_margins,
            work_area,
            command_key,
            clipboard,
            clipboard_waker,
            network,
            touches: Mutex::new(TouchFrameBuilder::new(
                ironrdp::client::rdp::RDPEI_MAX_TOUCH_CONTACTS,
            )),
            closing,
            thread: Some(thread),
        })
    }

    pub fn launch(&self, launch: &Launch) -> bool {
        self.remote_app(RdpInputEvent::RailExecute(execute_pdu(launch)))
    }

    /// Moves the pointer to a desktop position, in pixels.
    pub fn mouse_move(&self, x: u16, y: u16) {
        self.apply([Operation::MouseMove(MousePosition { x, y })]);
    }

    /// Presses or releases a button at a desktop position. Buttons: 0 left, 1 middle, 2 right,
    /// 3 back, 4 forward.
    pub fn mouse_button(&self, x: u16, y: u16, button: u8, pressed: bool) {
        let Some(button) = MouseButton::from_idx(usize::from(button)) else {
            return;
        };
        let position = Operation::MouseMove(MousePosition { x, y });
        let button = if pressed {
            Operation::MouseButtonPressed(button)
        } else {
            Operation::MouseButtonReleased(button)
        };
        self.apply([position, button]);
    }

    /// Sends fingers to Windows, which then acts as on a tablet. Every finger that stays down has
    /// to be sent again within a tenth of a second, or Windows takes it for gone.
    pub fn touch(&self, touches: &[Touch]) {
        let mut builder = self.touches.lock().expect("touch lock");
        for touch in touches {
            // A finger goes up where Windows last saw it, so first tell of the rest of its way.
            if touch.phase == TouchPhase::Ended {
                let phase = TouchPhase::Moved;
                builder.push(touch.id, phase, touch.x, touch.y, None, touch.time);
            }
            builder.push(touch.id, touch.phase, touch.x, touch.y, None, touch.time);
        }
        let now = touches.last().map_or(0, |touch| touch.time);
        if let Some(event) = builder.take_event(now) {
            self.input.push(Input::Event(RdpInputEvent::Touch(event)));
        }
    }

    /// Forgets all fingers, as a new connection does.
    pub fn forget_touches(&self) {
        self.touches.lock().expect("touch lock").reset();
    }

    /// Scrolls by `units`, where 120 is one wheel notch. Positive is up or right.
    pub fn mouse_wheel(&self, vertical: bool, units: i16) {
        self.input.wheel(vertical, units);
    }

    /// Presses or releases a key by its macOS virtual key code.
    pub fn key(&self, mac_key_code: u16, pressed: bool) {
        let Some(scancode) = keymap::scancode(mac_key_code, self.command_key) else {
            return;
        };
        self.apply([if pressed {
            Operation::KeyPressed(scancode)
        } else {
            Operation::KeyReleased(scancode)
        }]);
    }

    /// Types text that was composed on the Mac, such as input method output.
    pub fn text(&self, text: &str) {
        self.input.text(text);
    }

    pub fn keyboard_layout(&self, layout: u32) {
        if layout != 0 {
            self.rail(RailInputEvent::LanguageImeInfo(LanguageImeInfoPdu {
                profile_type: LanguageProfileType::KeyboardLayout,
                language_id: layout as u16,
                language_profile_clsid: RailGuid::NULL,
                profile_guid: RailGuid::NULL,
                keyboard_layout: layout,
            }));
        }
    }

    /// Releases every key and button the server still thinks is held.
    pub fn release_all(&self) {
        self.input.push(Input::Release);
    }

    pub fn activate_window(&self, id: u32, active: bool) {
        self.rail(RailInputEvent::Activate(ActivatePdu {
            window_id: id,
            enabled: active,
        }));
    }

    /// Sends a window a system command. A window is activated before it is closed: Windows
    /// apps may not ask whether to save changes while they are in the background.
    pub fn window_command(&self, id: u32, command: SystemCommand) {
        if command == SystemCommand::Close {
            self.activate_window(id, true);
        }
        self.rail(RailInputEvent::SystemCommand(SystemCommandPdu {
            window_id: id,
            command,
        }));
    }

    /// Tells the owner of a notification area icon what the user did with it.
    pub fn notify_event(&self, window_id: u32, icon_id: u32, message: NotifyEventMessage) {
        self.rail(RailInputEvent::NotifyEvent(NotifyEventPdu {
            window_id,
            notify_icon_id: icon_id,
            message,
        }));
    }

    /// Asks the server to move and resize a window to `frame`, in desktop pixels. The
    /// server answers with the frame it actually applied.
    pub fn move_window(&self, id: u32, frame: Rect) {
        debug!(id, ?frame, "Moving a window");
        self.rail(RailInputEvent::WindowMove(WindowMovePdu {
            window_id: id,
            rectangle: move_rectangle(frame, self.resize_margins.get(id)),
        }));
    }

    /// Asks the server which application owns a window. The answer arrives as
    /// `Sink::application_id`.
    pub fn request_application_id(&self, id: u32) {
        self.rail(RailInputEvent::GetApplicationId(
            GetApplicationIdRequestPdu { window_id: id },
        ));
    }

    /// Requests a new resolution over Display Control. A desktop session stops asking once
    /// that takes a new connection, which would sign in again for every window resize. For
    /// RemoteApp the size only follows the Mac's displays, and is worth a new connection.
    pub fn resize_desktop(&self, width: u16, height: u16, scale_percent: u32) -> bool {
        (!self.full_desktop || self.can_resize.load(Ordering::Relaxed))
            && width >= 200
            && height >= 200
            && self.input.push(Input::Event(RdpInputEvent::Resize {
                width,
                height,
                scale_factor: scale_percent,
                physical_size: None,
            }))
    }

    /// Tells the server which part of the desktop maximized windows may cover.
    pub fn set_work_area(&self, work_area: Rect) {
        *self.work_area.lock().expect("work area") = work_area;
        self.remote_app(RdpInputEvent::RailSystemParameters(vec![
            work_area_parameter(&work_area),
        ]));
    }

    /// Stops the pictures while nobody can see them, or asks for all of them again. Sound and
    /// shared devices go on.
    pub fn set_visible(&self, visible: bool) {
        self.input.set_visible(visible);
    }

    /// The Mac went online or offline, moved to another network, or woke up. An interrupted
    /// session then reconnects soon, or once the Mac is online.
    pub fn network_changed(&self, online: bool) {
        self.network.send_replace(online);
    }

    /// Exchanges clipboard changes with the Mac pasteboard. Call on the main thread, a few
    /// times a second and whenever the sink's `clipboard_waker` asks for it.
    pub fn poll_clipboard(&mut self) {
        self.clipboard_waker.rearm();
        if let Some(clipboard) = &mut self.clipboard {
            clipboard.poll();
        }
    }

    /// The app reads and writes the pasteboard of iOS itself. Call after `poll_clipboard`.
    #[cfg(target_os = "ios")]
    pub(crate) fn pasteboard(&mut self) -> Option<&mut NativeClipboard> {
        self.clipboard.as_mut()
    }

    fn rail(&self, event: RailInputEvent) {
        self.remote_app(RdpInputEvent::Rail(event));
    }

    fn remote_app(&self, event: RdpInputEvent) -> bool {
        !self.full_desktop && self.input.push(Input::Event(event))
    }

    fn apply<const N: usize>(&self, operations: [Operation; N]) {
        self.input.push(Input::Operations(operations.into()));
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        self.closing.store(true, Ordering::Relaxed);
        self.input.close();
        if let Some(thread) = self.thread.take() {
            // No event reaches the sink after this returns.
            let _ = thread.join();
        }
        // macOS can still ask for a copied file from a thread of its own.
        self.clipboard_waker.stop();
    }
}

/// Programs start in the user's profile folder unless the launch names another, as they do
/// from the Start menu. Otherwise they would start in the System32 folder.
const DEFAULT_WORKING_DIRECTORY: &str = "%USERPROFILE%";

fn execute_pdu(launch: &Launch) -> ExecutePdu {
    let (mut flags, working_directory) = if launch.is_app_user_model_id {
        (
            ExecutePdu::APP_USER_MODEL_ID,
            launch.working_directory.clone(),
        )
    } else if launch.working_directory.is_empty() {
        (0, DEFAULT_WORKING_DIRECTORY.to_owned())
    } else {
        (0, launch.working_directory.clone())
    };
    if working_directory.contains('%') {
        flags |= ExecutePdu::EXPAND_WORKING_DIRECTORY;
    }
    ExecutePdu {
        flags,
        executable: launch.program.clone(),
        working_directory,
        arguments: launch.arguments.clone(),
    }
}

/// Why Windows did not start a program, for the user ([MS-RDPERP] 2.2.2.3.2).
///
/// [MS-RDPERP]: https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdperp
fn launch_failure(result: ExecuteResult) -> Option<&'static str> {
    Some(match result {
        ExecuteResult::Ok => return None,
        ExecuteResult::HookNotLoaded => "Windows is not ready to start programs.",
        ExecuteResult::DecodeFailed => "Windows did not understand the request.",
        ExecuteResult::NotInAllowlist => {
            "The PC does not allow this program to be started remotely."
        }
        ExecuteResult::FileNotFound => "Windows could not find the program.",
        ExecuteResult::Fail => "Windows gave no reason.",
        ExecuteResult::SessionLocked => "The Windows session is locked.",
    })
}

/// Windows reports that it signs a RemoteApp session out after its last program closes as a
/// disconnection "initiated by an administrative tool on the server running in the user's
/// session". The same code also covers a disconnection run from inside the session, which
/// leaves programs running. Only RemoteApp has a window list to check for this.
fn is_sign_out(reason: &GracefulDisconnectReason, router: &Router<impl Sink>) -> bool {
    let GracefulDisconnectReason::Other(description) = reason else {
        return false;
    };
    let is = |code| *description == ErrorInfo::ProtocolIndependentCode(code).description();
    is(ProtocolIndependentCode::LogoffByUser)
        || (!router.full_desktop
            && is(ProtocolIndependentCode::RpcInitiatedDisconnectByuser)
            && !router
                .model
                .iter()
                .any(|window| window.is_open(&router.desktop.bounds)))
}

/// Client Window Move includes the resize margins omitted from the server's frame.
/// Sending the frame unchanged would shrink the window on every title bar drag.
fn move_rectangle(frame: Rect, margins: Margins) -> Rectangle {
    let clamp = |value: i64| {
        i16::try_from(value.clamp(i64::from(i16::MIN), i64::from(i16::MAX))).unwrap_or(0)
    };
    Rectangle {
        left: clamp(i64::from(frame.x) - i64::from(margins.left)),
        top: clamp(i64::from(frame.y) - i64::from(margins.top)),
        right: clamp(frame.right() + i64::from(margins.right)),
        bottom: clamp(frame.bottom() + i64::from(margins.bottom)),
    }
}

fn work_area_parameter(work_area: &Rect) -> ClientSystemParameter {
    let clamp = |value: i64| u16::try_from(value.clamp(0, i64::from(u16::MAX))).unwrap_or(u16::MAX);
    ClientSystemParameter::WorkArea(SystemParameterRectangle {
        left: clamp(i64::from(work_area.x)),
        top: clamp(i64::from(work_area.y)),
        right: clamp(work_area.right()),
        bottom: clamp(work_area.bottom()),
    })
}

pub(crate) fn build_config(
    settings: &Settings,
    trust: &TrustGuard,
    notices: Option<mpsc::Sender<Message>>,
) -> anyhow::Result<(Config, Option<Devices>)> {
    anyhow::ensure!(!settings.host.is_empty(), "the host is empty");
    anyhow::ensure!(
        settings.desktop_width != 0 && settings.desktop_height != 0,
        "the desktop size is empty"
    );
    let sharing = settings.sharing();
    let devices = sharing.backend()?;
    let playback = settings.audio && !settings.insecure;
    // The app drops a device it has no permission for, so record what is left.
    info!(
        playback,
        microphone = sharing.microphone,
        camera = sharing.camera,
        screen = sharing.screen,
        "Devices offered to the PC"
    );
    let mut builder = ConfigBuilder::new()
        .with_tcp_connect_attempt_timeout(CONNECT_TIMEOUT)
        .with_destination(Destination::new(settings.host.as_str()).context("invalid host")?)
        .with_username(settings.username.clone())
        .with_client_name("Kafes")
        .with_client_build(1)
        // Servers expect the path of the Windows client library here.
        .with_client_dir("C:\\Windows\\System32\\mstscax.dll")
        .with_platform(MajorPlatformType::MACINTOSH)
        .with_desktop_width(settings.desktop_width)
        .with_desktop_height(settings.desktop_height)
        .with_desktop_scale_factor(settings.scale_percent.clamp(100, 500))
        .with_remote_application_mode(matches!(settings.mode, Mode::Apps { .. }))
        // Windows 11 ends RemoteApp sessions that do not use the graphics pipeline.
        .with_graphics_pipeline(true)
        .with_background_graphics(true)
        // Core Graphics and IOSurface compose this format.
        .with_window_pixel_format(WindowPixelFormat::PremultipliedBgra)
        .with_window_pictures(settings.window_pictures)
        // The desktop then gets the pictures and scrolls of windows.
        .with_output_window(
            (!matches!(settings.mode, Mode::Apps { .. })).then_some(u64::from(DESKTOP_ID)),
        )
        .with_h264_decoder(if settings.video {
            crate::video::decoder_factory()
        } else {
            None
        })
        .with_sound(playback)
        .with_audio_latency(Duration::from_millis(60))
        .with_audio_capture(sharing.microphone)
        .with_voice_processing(settings.remove_echo)
        // Keep the Remote Audio handshake even for recording without playback.
        .with_rdpdr(playback || sharing.microphone || devices.is_some())
        .with_ports(false)
        .with_printers(sharing.printer)
        .with_keyboard_layout(settings.keyboard_layout)
        .with_text_input(true)
        .with_clipboard(if settings.clipboard != ClipboardMode::Off {
            ClipboardType::Enable
        } else {
            ClipboardType::Disable
        })
        // The Mac draws the pointer itself, from the shapes the server sends.
        .with_pointer_software_rendering(false);
    if let Mode::Apps { work_area, .. } = &settings.mode {
        builder = builder
            .with_rail_system_parameters(vec![work_area_parameter(work_area)])
            // Windows hands title bar and edge drags to the Mac, so a window follows the
            // pointer without a round trip to the server for every step.
            .with_rail_client_status_flags(
                ClientStatusPdu::ALLOW_LOCAL_MOVE_SIZE
                    | ClientStatusPdu::WINDOW_RESIZE_MARGIN
                    | ClientStatusPdu::Z_ORDER_SYNC
                    | ClientStatusPdu::POWER_DISPLAY_REQUEST
                    | ClientStatusPdu::BIDIRECTIONAL_CLOAK,
            )
            .with_rail_support_level(
                RailSupportLevel::SUPPORTED | RailSupportLevel::LANGUAGE_IME_SYNC_SUPPORTED,
            );
    }
    let (camera, screen) = (sharing.camera, sharing.screen);
    if camera || screen {
        builder = builder.with_dvc_setup(move |channels, sender| {
            crate::camera::attach(channels, sender, camera, screen);
        });
    }
    if let Some(notices) = notices {
        builder = builder.with_dvc_setup(move |channels, _| {
            notifications::attach(channels, notices.clone());
        });
    }
    if let Some(authorization) = &settings.entra {
        // Only RDS AAD. IronRDP requires TLS, checks the enrolled peer on every
        // connection, and rejects a server that negotiates any other mode.
        let config = builder
            .with_entra_auth(authorization.for_session(settings)?)
            .build()
            .context("invalid Entra connection settings")?;
        return Ok((config, devices));
    }
    builder = builder
        .with_password(settings.password.clone())
        .with_certificate_validation_callback(trust.certificate_check());
    if let Some(domain) = settings
        .domain
        .as_deref()
        .filter(|domain| !domain.is_empty())
    {
        builder = builder.with_domain(domain.to_owned());
    }
    if settings.insecure {
        builder = builder.with_credssp(false);
    } else {
        // Network Level Authentication only: the password is never typed into a remote
        // login screen, and the exchange is bound to the server's TLS key.
        builder = builder.with_tls(false);
    }
    let config = builder.build().context("invalid connection settings")?;
    Ok((config, devices))
}

/// What the sink calls the full desktop. No window has this ID.
const DESKTOP_ID: u32 = 0;

enum PaintSource {
    /// Last visible size. A move alone must not flash stale pixels from the desktop.
    Desktop(Option<(u32, u32)>),
    /// Only a retained full paint can support subsequent scroll deltas.
    Surface(Option<WindowScrollSubscription>),
}

struct DesktopFrame {
    bounds: Rect,
    pixels: Vec<[u8; 4]>,
}

impl DesktopFrame {
    /// Convert 0x00RRGGBB once even if several windows overlap.
    fn update(&mut self, size: (u32, u32), region: Rect, buffer: &[u32]) {
        let stride = size.0 as usize;
        if (self.bounds.width, self.bounds.height) != size || self.pixels.is_empty() {
            (self.bounds.width, self.bounds.height) = size;
            self.pixels = vec![[0, 0, 0, 255]; stride * size.1 as usize];
        }
        if self.bounds.intersect(&region) != Some(region) {
            return;
        }
        let start = region.y as usize * stride + region.x as usize;
        let rows = self.pixels[start..]
            .chunks_mut(stride)
            .take(region.height as usize);
        for (target, source) in rows.zip(buffer.chunks_exact(region.width as usize)) {
            for (dst, pixel) in target.iter_mut().zip(source) {
                *dst = (pixel | 0xFF00_0000).to_le_bytes();
            }
        }
    }

    /// `visible_frame` has already clipped `area` to this desktop and the window.
    fn paint(&self, window: &Window, area: Rect, scratch: &mut Vec<u8>, sink: &mut impl Sink) {
        if self.pixels.is_empty() {
            return;
        }
        let stride = self.bounds.width as usize;
        let start = area.y as usize * stride + area.x as usize;
        let (width, height) = (area.width as usize, area.height as usize);
        let pixels = if width == stride || height == 1 {
            self.pixels[start..start + width * height].as_flattened()
        } else {
            scratch.clear();
            scratch.reserve(width * height * 4);
            for row in self.pixels[start..].chunks(stride).take(height) {
                scratch.extend_from_slice(row[..width].as_flattened());
            }
            scratch.as_slice()
        };
        let region = Rect {
            x: area.x - window.frame.x,
            y: area.y - window.frame.y,
            ..area
        };
        let size = (window.frame.width, window.frame.height);
        sink.desktop_crop(window.id, size, region, pixels);
    }
}

/// Routes client output to the sink, keeping the window model and the desktop pixels.
struct Router<S> {
    sink: S,
    model: WindowModel,
    // Windows sends limits before a drag and runs only one move or resize at a time.
    move_limits: Option<MinMaxInfoPdu>,
    moving: Option<u32>,
    full_desktop: bool,
    can_resize: Arc<AtomicBool>,
    desktop: DesktopFrame,
    sources: BTreeMap<u32, PaintSource>,
    /// Windows that the sink does not know, although Windows drew them already. Pictures and the
    /// orders that announce windows come over different channels, in any order. Windows also
    /// lists its windows again when the desktop changes, and keeps what it drew.
    /// The one that was noted last is at the end.
    unseen: VecDeque<u32>,
    /// Asks the client for all of a window's picture, which Windows sends only once. Returns
    /// whether there was room for that.
    repaint: Box<dyn Fn(u32) -> bool + Send>,
    /// Windows that lack rows, until `repaint` takes the request.
    incomplete: BTreeSet<u32>,
    /// Windows from before an interruption. They stay with the sink until the server lists
    /// its windows again, so the Mac can keep showing them.
    stale: BTreeSet<u32>,
    /// Whether a program needs the display to stay on.
    display_required: bool,
    /// From the helper on the PC, if it may run.
    notices: Option<mpsc::Receiver<Message>>,
    scratch: Vec<u8>,
}

impl<S: Sink> Router<S> {
    fn new(desktop: Rect, full_desktop: bool, sink: S) -> Self {
        Self {
            sink,
            model: WindowModel::default(),
            move_limits: None,
            moving: None,
            full_desktop,
            can_resize: Arc::new(AtomicBool::new(full_desktop)),
            desktop: DesktopFrame {
                bounds: desktop,
                pixels: Vec::new(),
            },
            sources: full_desktop
                .then_some((DESKTOP_ID, PaintSource::Surface(None)))
                .into_iter()
                .collect(),
            unseen: VecDeque::new(),
            repaint: Box::new(|_| true),
            incomplete: BTreeSet::new(),
            stale: BTreeSet::new(),
            display_required: false,
            notices: None,
            scratch: Vec::new(),
        }
    }

    fn apply_notice(&mut self, notice: &Message) {
        match notice {
            Message::Posted(notification) => self.sink.notification(notification),
            Message::Removed(id) => self.sink.notification_removed(*id),
            Message::Denied => self.sink.notifications_denied(),
        }
    }

    fn apply_changes(&mut self, changes: impl IntoIterator<Item = Change>) {
        for change in changes {
            match change {
                Change::Upserted(id) => {
                    let Some(window) = self.model.get(id) else {
                        continue;
                    };
                    let visible = window.visible_frame(&self.desktop.bounds);
                    debug!(
                        id,
                        style = format_args!("{:#010x}", window.style),
                        state = ?window.show_state,
                        frame = ?window.frame,
                        ?visible,
                        "Window"
                    );
                    self.stale.remove(&id);
                    self.sink.window_upserted(window, visible);
                    // Otherwise the next change of the window tries again.
                    if self.unseen.contains(&id) && (self.repaint)(id) {
                        info!(id, "Window has a picture from before");
                        self.unseen.retain(|unseen| *unseen != id);
                    }
                    let source = self.sources.entry(id).or_insert(PaintSource::Desktop(None));
                    if let PaintSource::Desktop(previous) = source {
                        let size = visible.map(|r| (r.width, r.height));
                        if std::mem::replace(previous, size) != size
                            && let Some(area) = visible
                        {
                            self.desktop
                                .paint(window, area, &mut self.scratch, &mut self.sink);
                        }
                    }
                }
                Change::Deleted(id) => {
                    if let Some(PaintSource::Surface(_)) = self.sources.remove(&id) {
                        self.note_unseen(id);
                    }
                    self.sink.window_deleted(id);
                }
                Change::Active(id) => self.sink.active_window(id),
                Change::ZOrder(ids) => self.sink.z_order(&ids),
                Change::Synchronized => self.drop_stale_windows(),
                Change::Icon {
                    window_id,
                    big,
                    icon,
                } => self.sink.window_icon(window_id, big, &icon),
                Change::NotifyIcon(icon) => self.sink.notify_icon(&icon),
                Change::NotifyIconDeleted { window_id, id } => {
                    self.sink.notify_icon_deleted(window_id, id);
                }
                Change::Balloon(balloon) => self.sink.balloon(&balloon),
            }
        }
    }

    fn note_unseen(&mut self, id: u32) {
        self.unseen.retain(|unseen| *unseen != id);
        // Most of these are menus and such that are gone for good. A window that is open is noted
        // again when Windows starts to list them all, so the oldest can go.
        if self.unseen.len() >= MAX_UNSEEN {
            self.unseen.pop_front();
        }
        self.unseen.push_back(id);
    }

    fn clear_windows(&mut self) {
        self.move_limits = None;
        self.moving = None;
        let changes = self.model.clear();
        self.apply_changes(changes);
    }

    /// The connection is gone, but its windows are probably still open on the server. Forget
    /// what the server said about them without telling the sink to close them.
    fn interrupt(&mut self) {
        self.move_limits = None;
        if let Some(id) = self.moving.take() {
            self.sink.move_size_ended(id);
        }
        self.stale.extend(self.model.iter().map(|window| window.id));
        // Nothing shows a notification area icon whose app cannot be reached.
        let mut changes = self.model.clear();
        changes.retain(|change| matches!(change, Change::NotifyIconDeleted { .. }));
        self.apply_changes(changes);
        self.sources.clear();
        if self.full_desktop {
            self.stop_desktop_scrolls();
        }
        // The next connection starts with new pictures.
        self.unseen.clear();
        self.incomplete.clear();
        self.desktop.pixels.clear();
        self.sink.active_window(None);
        self.sink.z_order(&[]);
        self.sink.cursor(Cursor::Default);
        self.sink.text_input_area(None);
        self.require_display(false);
    }

    /// Closes the windows that went away while the connection was interrupted.
    fn drop_stale_windows(&mut self) {
        for id in std::mem::take(&mut self.stale) {
            self.sink.window_deleted(id);
        }
    }

    fn desktop_resized(&mut self, width: u32, height: u32) {
        // A full desktop can reset the graphics pipeline at the same resolution.
        if self.full_desktop {
            self.stop_desktop_scrolls();
            return self.sink.desktop_reset(width, height);
        }
        let bounds = &mut self.desktop.bounds;
        if (bounds.width, bounds.height) == (width, height) {
            return;
        }
        (bounds.width, bounds.height) = (width, height);
        self.desktop.pixels.clear();
        self.sink.desktop_reset(width, height);
        // The desktop clips each window's visible part.
        let ids: Vec<u32> = self.model.iter().map(|window| window.id).collect();
        self.apply_changes(ids.into_iter().map(Change::Upserted));
    }

    /// Until the next paint of the whole desktop.
    fn stop_desktop_scrolls(&mut self) {
        self.sources.insert(DESKTOP_ID, PaintSource::Surface(None));
    }

    fn desktop_update(
        &mut self,
        buffer: &[u32],
        width: NonZeroU16,
        height: NonZeroU16,
        region: Rect,
    ) {
        let size = (u32::from(width.get()), u32::from(height.get()));
        if self.full_desktop {
            // IronRDP has already composited the desktop. Send just the changed
            // pixels and let the Mac retain the only other copy of the frame.
            let bgra = buffer
                .iter()
                .map(|pixel| (pixel | 0xFF00_0000).to_le_bytes())
                .collect::<Vec<_>>()
                .into_flattened();
            self.sink
                .window_pixels_owned(DESKTOP_ID, size, region, bgra);
            // This is not in the surface whose rows move.
            self.stop_desktop_scrolls();
            return;
        }
        let desktop = &mut self.desktop;
        desktop.update(size, region, buffer);
        for window in self.model.iter() {
            if matches!(self.sources.get(&window.id), Some(PaintSource::Desktop(_)))
                && let Some(visible) = window.visible_frame(&desktop.bounds)
                && let Some(area) = visible.intersect(&region)
            {
                desktop.paint(window, area, &mut self.scratch, &mut self.sink);
            }
        }
    }

    fn window_picture(&mut self, id: u32, size: (u32, u32), update: &WindowPicture) {
        let Some(source) = self.sources.get_mut(&id) else {
            // Its window repaints once it is there, which includes the picture.
            self.note_unseen(id);
            return;
        };
        let Some(picture) = update.picture.as_any().downcast_ref::<Picture>() else {
            return;
        };
        if matches!(source, PaintSource::Desktop(_)) {
            *source = PaintSource::Surface(None);
        }
        let regions: Vec<_> = update.regions.iter().map(Rect::from).collect();
        self.sink.window_picture(
            id,
            size,
            &PicturePaint {
                image: picture.image(),
                regions: &regions,
                mapped: (update.mapped.0.into(), update.mapped.1.into()),
                opaque: update.opaque,
            },
        );
    }

    // IronRDP often delivers a frame as thousands of adjacent ~64px tiles.
    // Join only touching tiles in delivery order, never across frames or a
    // gap: there are no pixels to fill that gap in a delta update.
    fn surface_updates(&mut self, mut updates: &mut [WindowUpdate]) {
        while let Some(first) = updates.first() {
            let Ok(id) = u32::try_from(first.window_id) else {
                updates = &mut updates[1..];
                continue;
            };
            let size = (u32::from(first.width), u32::from(first.height));
            if !first.scroll_rows.is_empty() {
                match self.sources.get(&id) {
                    Some(PaintSource::Surface(Some(_))) => self.sink.window_scroll(
                        id,
                        size,
                        Rect::from(&first.region),
                        &first.scroll_rows,
                    ),
                    // It was on its way when the copies ended. Its rows come with all of the window instead.
                    Some(_) => {
                        self.incomplete.insert(id);
                    }
                    None => {}
                }
                updates = &mut updates[1..];
                continue;
            }
            if let Some(update) = &first.picture {
                self.window_picture(id, size, update);
                updates = &mut updates[1..];
                continue;
            }
            if !valid_tile(first) {
                updates = &mut updates[1..];
                continue;
            }
            let count = strip_length(updates);
            let (tiles, remaining) = updates.split_at_mut(count);
            updates = remaining;
            let first = &tiles[0];
            let Some(source) = self.sources.get_mut(&id) else {
                if !self.unseen.contains(&id) {
                    info!(id, ?size, "Picture came before its window");
                    self.note_unseen(id);
                }
                continue;
            };
            let region = Rect {
                width: u32::from(tiles[count - 1].region.right - first.region.left),
                ..Rect::from(&first.region)
            };
            let format = first.format;
            let bgra = if count == 1 {
                // Keep the common single-rectangle path in place.
                tiles[0].data.as_mut_slice()
            } else {
                let height = usize::from(first.region.bottom - first.region.top);
                self.scratch.clear();
                self.scratch.reserve(region.width as usize * height * 4);
                for row in 0..height {
                    for tile in tiles.iter() {
                        let stride = usize::from(tile.region.right - tile.region.left) * 4;
                        self.scratch
                            .extend_from_slice(&tile.data[row * stride..(row + 1) * stride]);
                    }
                }
                self.scratch.as_mut_slice()
            };
            if format == WindowPixelFormat::Rgba {
                premultiply_bgra(bgra);
            }
            if count == 1 && bgra.len() >= 64 << 10 {
                self.sink
                    .window_pixels_owned(id, size, region, std::mem::take(&mut tiles[0].data));
            } else {
                self.sink.window_pixels(id, size, region, bgra);
            }
            if region.width == size.0
                && region.height == size.1
                && self.sink.accepts_window_scrolls()
            {
                *source = PaintSource::Surface(tiles[0].track_scrolls());
            } else if matches!(source, PaintSource::Desktop(_)) {
                *source = PaintSource::Surface(None);
            }
        }
    }
}

fn valid_tile(tile: &WindowUpdate) -> bool {
    let r = &tile.region;
    r.left < r.right
        && r.right <= tile.width
        && r.top < r.bottom
        && r.bottom <= tile.height
        && tile.data.len() == usize::from(r.right - r.left) * usize::from(r.bottom - r.top) * 4
}

/// Count the horizontal run starting at a valid tile. Bound the scratch
/// allocation even for very tall or wide updates.
fn strip_length(updates: &[WindowUpdate]) -> usize {
    let first = &updates[0];
    let mut right = first.region.right;
    let mut bytes = first.data.len();
    for (index, tile) in updates.iter().enumerate().skip(1) {
        if tile.window_id != first.window_id
            || tile.width != first.width
            || tile.height != first.height
            || tile.region.top != first.region.top
            || tile.region.bottom != first.region.bottom
            || tile.region.left != right
            || bytes + tile.data.len() > 2 << 20
            || !valid_tile(tile)
        {
            return index;
        }
        right = tile.region.right;
        bytes += tile.data.len();
    }
    updates.len()
}

/// For window pixels that IronRDP did not compose itself. Core Graphics expects premultiplied BGRA.
fn premultiply_bgra(rgba: &mut [u8]) {
    // Check short runs of pixels: a block wider than a row can hit a
    // translucent window border every time, even with an opaque interior.
    for block in rgba.as_chunks_mut::<4>().0.chunks_mut(64) {
        if block[0][3] == 255
            && block
                .iter()
                .fold(u32::MAX, |bits, &p| bits & u32::from_le_bytes(p))
                >= 0xff00_0000
        {
            for pixel in block {
                // Reverse RGBA to ABGR, then move the alpha byte back to the end.
                *pixel = u32::from_le_bytes(*pixel)
                    .swap_bytes()
                    .rotate_right(8)
                    .to_le_bytes();
            }
            continue;
        }
        for pixel in block {
            let [r, g, b, a] = *pixel;
            // Exact rounded division by 255, expressed as shifts so LLVM can
            // vectorize this loop over the interleaved channels on arm64.
            let premultiply = |v: u8| {
                let t = u16::from(v) * u16::from(a) + 128;
                ((t + (t >> 8)) >> 8) as u8
            };
            *pixel = [premultiply(b), premultiply(g), premultiply(r), a];
        }
    }
}

impl<S: Sink> Router<S> {
    fn local_move(&mut self, pdu: &LocalMoveSizePdu) {
        let id = pdu.window_id;
        if !pdu.is_start {
            if self.moving == Some(id) {
                self.moving = None;
                self.sink.move_size_ended(id);
            }
            return;
        }
        // A move or resize started from the window menu follows the keyboard, which
        // Windows does itself.
        if matches!(
            pdu.move_size_type,
            MoveSizeType::KeyMove | MoveSizeType::KeySize
        ) {
            return;
        }
        // A start ends any move whose end never came.
        if let Some(previous) = self.moving.replace(id).filter(|&previous| previous != id) {
            self.sink.move_size_ended(previous);
        }
        let limits = self
            .move_limits
            .as_ref()
            .filter(|limits| limits.window_id == id);
        let margins = self.model.resize_margins.get(id);
        self.sink
            .move_size_started(id, MoveSize::new(pdu, limits, margins));
    }

    fn require_display(&mut self, required: bool) {
        if self.display_required != required {
            self.display_required = required;
            self.sink.display_required(required);
        }
    }

    fn rail_control(&mut self, control: RailControlEvent) {
        match control {
            RailControlEvent::ZOrderSync(sync) => debug!(?sync, "Server z-order marker"),
            RailControlEvent::Cloak(cloak) => {
                debug!(?cloak, "Window cloak");
                let change = self.model.set_cloaked(cloak.window_id, cloak.cloaked);
                self.apply_changes(change);
            }
            RailControlEvent::MinMaxInfo(info) => self.move_limits = Some(info),
            RailControlEvent::LocalMoveSize(pdu) => {
                debug!(?pdu, "Local move or resize");
                self.local_move(&pdu);
            }
            RailControlEvent::PowerDisplayRequest(request) => {
                debug!(?request, "Display power request");
                self.require_display(request.active);
            }
            other => debug!(event = ?core::mem::discriminant(&other), "Unhandled RAIL control"),
        }
    }

    fn output(&mut self, event: RdpOutputEvent) {
        use RdpOutputEvent as Event;
        match event {
            Event::WindowingOrders(orders) if !self.full_desktop => {
                tracing::trace!(?orders, "Windowing orders");
                let changes = self.model.apply(orders);
                self.apply_changes(changes);
            }
            Event::WindowSurfaceUpdates(mut updates) => {
                // A scroll moves its rows first. Without the paints after that, it shows some twice.
                self.sink.frame(true);
                self.surface_updates(&mut updates);
                self.sink.frame(false);
                self.incomplete.retain(|id| !(self.repaint)(*id));
            }
            Event::RdpeiInputState(state) => {
                self.sink.touch_available(state.touch && !state.suspended);
            }
            Event::DesktopSize(size) => {
                self.desktop_resized(u32::from(size.width), u32::from(size.height))
            }
            Event::DesktopUpdate(update) => {
                let (buffer, width, height, region) = update.into_parts();
                let region = Rect {
                    x: i32::from(region.left),
                    y: i32::from(region.top),
                    width: u32::from(region.right - region.left) + 1,
                    height: u32::from(region.bottom - region.top) + 1,
                };
                self.desktop_update(&buffer, width, height, region);
            }
            Event::TextInputArea(area) => self.sink.text_input_area(area.map(|area| Rect {
                x: area.x,
                y: area.y,
                width: area.width,
                height: area.height,
            })),
            Event::PointerDefault => self.sink.cursor(Cursor::Default),
            Event::PointerHidden => self.sink.cursor(Cursor::Hidden),
            Event::PointerBitmap(pointer) => self.sink.cursor(Cursor::Bitmap {
                width: pointer.width,
                height: pointer.height,
                hotspot_x: pointer.hotspot_x,
                hotspot_y: pointer.hotspot_y,
                rgba: &pointer.bitmap_data,
            }),
            Event::RailExecuteResult(result) => {
                let failure = launch_failure(result.result);
                if failure.is_some() {
                    warn!(result = ?result.result, code = result.raw_result, "Windows did not start a program");
                }
                self.sink
                    .launch_result(&result.executable, failure.map(str::to_owned));
            }
            Event::RailExecuteFailed {
                executable, reason, ..
            } => {
                warn!(?reason, "Could not ask Windows to start a program");
                let failure = "Kafes could not send the request to Windows.";
                self.sink
                    .launch_result(&executable, Some(failure.to_owned()));
            }
            Event::RailApplicationId {
                window_id,
                application_id,
                ..
            } => self.sink.application_id(window_id, &application_id),
            Event::RailControl(control) => self.rail_control(control),
            Event::LogonError(errors) => debug!(?errors, "Server logon notification"),
            other => debug!(event = ?core::mem::discriminant(&other), "Unhandled session event"),
        }
    }

    fn reconnect(
        &mut self,
        attempt: u32,
        maximum: u32,
        trust: Option<&TrustGuard>,
    ) -> AutoReconnectDecision {
        // Retrying cannot get past a refused certificate.
        if trust.and_then(TrustGuard::refused).is_some() {
            return AutoReconnectDecision::Stop;
        }
        info!(
            attempt,
            maximum_attempts = maximum,
            "Session interrupted; reconnecting"
        );
        self.interrupt();
        self.sink.state(
            SessionState::Reconnecting,
            &format!("attempt {attempt} of {maximum}"),
        );
        AutoReconnectDecision::Continue
    }

    fn finish(&mut self, state: SessionState, detail: &str) {
        self.require_display(false);
        self.clear_windows();
        self.drop_stale_windows();
        self.sink.state(state, detail);
    }

    fn failed(&mut self, trust: Option<&TrustGuard>, message: &str) {
        // The app needs the fingerprint, rather than a transport error, to ask about trust.
        match trust.and_then(TrustGuard::refused) {
            Some(fingerprint) => self.finish(SessionState::CertificateRefused, &fingerprint),
            None => self.finish(SessionState::Failed, message),
        }
    }
}

async fn pump<S: Sink>(
    mut events: OutputEventReceiver,
    mut router: Router<S>,
    trust: Option<TrustGuard>,
    network: Network,
) {
    let trust = trust.as_ref();
    let network = Arc::new(tokio::sync::Mutex::new(network));
    let mut resize_fallback_seen = false;
    let mut synchronize_by = None;
    loop {
        let next = async {
            match synchronize_by {
                Some(deadline) => tokio::time::timeout_at(deadline, events.recv()).await,
                None => Ok(events.recv().await),
            }
        };
        let event = tokio::select! {
            event = next => event,
            Some(notice) = async { router.notices.as_mut()?.recv().await } => {
                router.apply_notice(&notice);
                continue;
            }
        };
        let Ok(event) = event else {
            synchronize_by = None;
            router.drop_stale_windows();
            continue;
        };
        let Some(event) = event else { break };
        match event {
            RdpOutputEvent::Connected | RdpOutputEvent::AutoReconnected => {
                info!("Session connected");
                if let Some(trust) = trust {
                    router.sink.server_trusted(&trust.connected());
                }
                router.sink.state(SessionState::Connected, "");
                synchronize_by =
                    (!router.stale.is_empty()).then(|| Instant::now() + SYNCHRONIZE_TIMEOUT);
            }
            RdpOutputEvent::DisplayResizeFallback(reason) => {
                synchronize_by = None;
                // IronRDP reconnects at the requested size. Allow a later resize
                // after one slow reactivation, but don't keep forcing sign-ins
                // if the channel is unavailable or a second layout times out.
                let retry = !resize_fallback_seen
                    && reason == DisplayResizeFallbackReason::ReactivationTimedOut;
                resize_fallback_seen = true;
                router.can_resize.store(retry, Ordering::Relaxed);
                warn!(?reason, retry, "Desktop resize requires a new connection");
                if !router.full_desktop {
                    router.interrupt();
                }
                router
                    .sink
                    .state(SessionState::ResizeFallback, "resizing desktop");
            }
            RdpOutputEvent::AutoReconnecting {
                attempt,
                maximum_attempts,
                response,
                ..
            } => {
                synchronize_by = None;
                let decision = router.reconnect(attempt, maximum_attempts, trust);
                if decision == AutoReconnectDecision::Continue {
                    // Keep delivering events while waiting.
                    let network = network.clone();
                    tokio::spawn(async move {
                        network.lock().await.ready(attempt).await;
                        let _ = response.send(decision);
                    });
                } else {
                    let _ = response.send(decision);
                }
            }
            RdpOutputEvent::ConnectionFailure(error) => {
                let message = format!("{}", error.report());
                warn!(%message, "Connection failed");
                router.failed(trust, &message);
            }
            RdpOutputEvent::Terminated(Err(error)) => {
                router.failed(trust, &error.report().to_string())
            }
            RdpOutputEvent::Terminated(Ok(reason)) => {
                let state = if is_sign_out(&reason, &router) {
                    SessionState::SignedOut
                } else {
                    SessionState::Ended
                };
                router.finish(state, &reason.to_string());
            }
            event => router.output(event),
        }
    }
}

#[cfg(test)]
mod tests {
    mod scrolls;

    use ironrdp::client::output_channel::OutputEventSender;
    use ironrdp::pdu::geometry::ExclusiveRectangle;
    use ironrdp::pdu::window::{
        DesktopOrder, MonitoredDesktop, ShowState, WindowOrder, WindowOrderBody, WindowPoint,
        WindowSize, WindowState, WindowingOrder,
    };

    use super::*;

    #[test]
    fn connection_options_select_playback_layout_and_clipboard_channels() {
        let mut settings = Settings {
            host: "example.test".into(),
            tailcat: None,
            entra: None,
            username: "user".into(),
            password: String::new(),
            domain: None,
            mode: Mode::Apps {
                work_area: rect(0, 0, 1600, 1000),
                launch: None,
            },
            desktop_width: 1600,
            desktop_height: 1000,
            scale_percent: 200,
            command_key: CommandKey::Control,
            clipboard: ClipboardMode::Text,
            audio: true,
            remove_echo: true,
            video: false,
            window_pictures: false,
            sharing: Sharing::default(),
            keyboard_layout: 0x0407,
            insecure: false,
            server_trust: ServerTrust::FirstUse,
        };
        let trust = TrustGuard::new(ServerTrust::FirstUse);
        let (config, _) = build_config(&settings, &trust, None).unwrap();
        assert!(config.channels().sound);
        assert_eq!(
            config.channels().audio.latency,
            Some(Duration::from_millis(60))
        );
        let devices = &config.channels().rdpdr;
        assert!(devices.enabled);
        assert_eq!(devices.drives, Default::default());
        assert!(!devices.ports && !devices.printers);
        assert!(!config.channels().audio_capture);
        assert!(config.channels().text_input);
        assert!(matches!(config.channels().clipboard, ClipboardType::Enable));
        assert_eq!(config.connector().keyboard_layout, 0x0407);
        assert!(
            config
                .connector()
                .rail_support_level
                .contains(RailSupportLevel::LANGUAGE_IME_SYNC_SUPPORTED)
        );
        assert!(config.connector().remote_application_mode);
        let apps = std::mem::replace(&mut settings.mode, Mode::Desktop);
        let (desktop, _) = build_config(&settings, &trust, None).unwrap();
        assert!(!desktop.connector().remote_application_mode);
        assert!(desktop.channels().sound);
        assert!(desktop.connector().alternate_shell.is_empty());
        settings.mode = apps;
        settings.audio = false;
        let (config, _) = build_config(&settings, &trust, None).unwrap();
        assert!(!config.channels().rdpdr.enabled);
        assert!(matches!(config.channels().clipboard, ClipboardType::Enable));
        settings.sharing.microphone = true;
        let (capture, _) = build_config(&settings, &trust, None).unwrap();
        assert!(capture.channels().audio_capture && capture.channels().rdpdr.enabled);
        assert!(!capture.channels().sound);
        assert!(capture.channels().audio.voice_processing);
        settings.remove_echo = false;
        let (raw, _) = build_config(&settings, &trust, None).unwrap();
        assert!(raw.channels().audio_capture && !raw.channels().audio.voice_processing);
        assert!(settings.sharing().backend().unwrap().is_none());

        settings.sharing.camera = true;
        settings.sharing.printer = true;
        settings.insecure = true;
        let (mock, _) = build_config(&settings, &trust, None).unwrap();
        assert!(!mock.channels().audio_capture && !mock.channels().rdpdr.enabled);
        assert!(!mock.channels().rdpdr.printers && !settings.sharing().camera);
        assert!(settings.sharing().backend().unwrap().is_none());
        settings.insecure = false;
        settings.sharing = Sharing::default();
        settings.clipboard = ClipboardMode::Off;
        let (config, _) = build_config(&settings, &trust, None).unwrap();
        assert!(!config.channels().sound);
        assert!(!config.channels().audio_capture && !config.channels().rdpdr.enabled);
        assert!(matches!(
            config.channels().clipboard,
            ClipboardType::Disable
        ));
        // Opened files need the channel even when nothing else uses it.
        settings.sharing.files = Some(std::env::temp_dir().to_str().unwrap().to_owned());
        let (files, _) = build_config(&settings, &trust, None).unwrap();
        assert!(files.channels().rdpdr.enabled);
    }

    #[test]
    fn only_explicitly_shared_devices_are_announced() {
        use ironrdp::client::rdp::RdpdrBackendFactory;
        let mut sharing = Sharing::default();
        assert!(sharing.backend().unwrap().is_none());
        sharing.folder = Some("relative".into());
        assert!(sharing.backend().is_err());
        for (folder, printer) in [(false, true), (true, false), (true, true)] {
            sharing.folder = folder.then(|| std::env::temp_dir().to_str().unwrap().to_owned());
            sharing.printer = printer;
            let devices = sharing
                .backend()
                .unwrap()
                .unwrap()
                .build_rdpdr_backend()
                .unwrap();
            assert_eq!(devices.printers().len(), usize::from(printer));
            if let Some(queue) = devices.printer() {
                assert_eq!(queue.driver_name(), "Microsoft Print to PDF");
                assert!(queue.explicit_driver());
            }
            assert_eq!(devices.initial_drives().len(), usize::from(folder));
            if let Some(drive) = devices.initial_drives().first() {
                let name = if cfg!(target_os = "ios") {
                    "Files"
                } else {
                    "Mac"
                };
                assert_eq!(drive.name(), name);
            }
        }
    }

    #[derive(Debug, PartialEq, Eq)]
    enum Seen {
        Frame(bool),
        Upserted(u32, Option<Rect>),
        Deleted(u32),
        Pixels {
            id: u32,
            content: (u32, u32),
            region: Rect,
            bgra: Vec<u8>,
        },
        Scroll {
            id: u32,
            content: (u32, u32),
            region: Rect,
            rows: Vec<u16>,
        },
        MoveSizeStarted(u32, MoveSize),
        MoveSizeEnded(u32),
        DesktopReset,
        DisplayRequired(bool),
    }

    #[derive(Clone, Default)]
    struct Recorder(std::sync::Arc<Mutex<Vec<Seen>>>);

    impl Recorder {
        fn take(&self) -> Vec<Seen> {
            core::mem::take(&mut self.0.lock().unwrap())
        }
    }

    impl Sink for Recorder {
        fn state(&mut self, _: SessionState, _: &str) {}
        fn server_trusted(&mut self, _: &ServerTrust) {}
        fn window_upserted(&mut self, window: &Window, visible: Option<Rect>) {
            self.0
                .lock()
                .unwrap()
                .push(Seen::Upserted(window.id, visible));
        }
        fn window_deleted(&mut self, id: u32) {
            self.0.lock().unwrap().push(Seen::Deleted(id));
        }
        fn window_pixels(&mut self, id: u32, content: (u32, u32), region: Rect, bgra: &[u8]) {
            self.0.lock().unwrap().push(Seen::Pixels {
                id,
                content,
                region,
                bgra: bgra.to_vec(),
            });
        }
        fn frame(&mut self, open: bool) {
            self.0.lock().unwrap().push(Seen::Frame(open));
        }
        fn accepts_window_scrolls(&self) -> bool {
            true
        }
        fn window_scroll(&mut self, id: u32, content: (u32, u32), region: Rect, rows: &[u16]) {
            self.0.lock().unwrap().push(Seen::Scroll {
                id,
                content,
                region,
                rows: rows.to_vec(),
            });
        }
        fn desktop_reset(&mut self, _: u32, _: u32) {
            self.0.lock().unwrap().push(Seen::DesktopReset);
        }
        fn window_icon(&mut self, _: u32, _: bool, _: &Icon) {}
        fn active_window(&mut self, _: Option<u32>) {}
        fn z_order(&mut self, _: &[u32]) {}
        fn cursor(&mut self, _: Cursor<'_>) {}
        fn application_id(&mut self, _: u32, _: &str) {}
        fn move_size_started(&mut self, id: u32, move_size: MoveSize) {
            self.0
                .lock()
                .unwrap()
                .push(Seen::MoveSizeStarted(id, move_size));
        }
        fn move_size_ended(&mut self, id: u32) {
            self.0.lock().unwrap().push(Seen::MoveSizeEnded(id));
        }
        fn display_required(&mut self, required: bool) {
            self.0.lock().unwrap().push(Seen::DisplayRequired(required));
        }
        fn launch_result(&mut self, _: &str, _: Option<String>) {}
    }

    const DESKTOP: Rect = Rect {
        x: 0,
        y: 0,
        width: 4,
        height: 4,
    };

    fn rect(x: i32, y: i32, width: u32, height: u32) -> Rect {
        Rect {
            x,
            y,
            width,
            height,
        }
    }

    fn window_order(id: u32, is_new: bool, frame: Rect) -> WindowingOrder {
        WindowingOrder::Window(WindowOrder {
            window_id: id,
            is_new,
            body: WindowOrderBody::State(Box::new(WindowState {
                window_offset: Some(WindowPoint {
                    x: frame.x,
                    y: frame.y,
                }),
                window_size: Some(WindowSize {
                    width: frame.width,
                    height: frame.height,
                }),
                ..WindowState::default()
            })),
        })
    }

    fn router() -> (Router<Recorder>, Recorder) {
        let recorder = Recorder::default();
        (Router::new(DESKTOP, false, recorder.clone()), recorder)
    }

    fn full_desktop(router: &mut Router<Recorder>, pixels: [u32; 16]) {
        let four = NonZeroU16::new(4).unwrap();
        router.desktop_update(&pixels, four, four, DESKTOP);
    }

    #[tokio::test]
    async fn retry_only_the_first_resize_timeout_even_with_graphics_startup_resets() {
        use DisplayResizeFallbackReason::{
            CapabilitiesTimedOut, DisplayControlUnavailable, ReactivationTimedOut,
        };
        use ironrdp::connector::DesktopSize;

        for (reason, count, should_retry) in [
            (ReactivationTimedOut, 1, true),
            (ReactivationTimedOut, 2, false),
            (CapabilitiesTimedOut, 1, false),
            (DisplayControlUnavailable, 1, false),
        ] {
            let router = Router::new(Rect::default(), true, Recorder::default());
            let can_resize = router.can_resize.clone();
            let (tx, rx) = output_channel(8);
            for _ in 0..count {
                // Each new connection may report the size at negotiation and graphics startup.
                for _ in 0..2 {
                    tx.try_send(RdpOutputEvent::DesktopSize(DesktopSize {
                        width: 900,
                        height: 600,
                    }))
                    .unwrap();
                }
                tx.try_send(RdpOutputEvent::DisplayResizeFallback(reason))
                    .unwrap();
            }
            drop(tx);
            pump(rx, router, None, online()).await;
            assert_eq!(can_resize.load(Ordering::Relaxed), should_retry);
        }
    }

    fn reconnects(online: watch::Receiver<bool>, pc: Option<&str>) -> Network {
        Network {
            online,
            pc: pc.map(|host| (host.to_owned(), 3389)),
        }
    }

    fn online() -> Network {
        reconnects(watch::channel(true).1, None)
    }

    /// Asks for reconnection `attempt` and returns how long the answer took.
    async fn reconnection_wait(tx: &OutputEventSender, attempt: u32) -> Duration {
        let (response, decision) = tokio::sync::oneshot::channel();
        let asked = Instant::now();
        tx.try_send(RdpOutputEvent::AutoReconnecting {
            disconnect_reason: 0,
            attempt,
            maximum_attempts: MAX_RECONNECT_ATTEMPTS,
            response,
        })
        .unwrap();
        assert_eq!(decision.await.unwrap(), AutoReconnectDecision::Continue);
        asked.elapsed()
    }

    #[tokio::test(start_paused = true)]
    async fn an_offline_mac_reconnects_once_it_has_a_network() {
        let (tx, rx) = output_channel(8);
        let (network, changes) = watch::channel(true);
        let pump = tokio::spawn(pump(rx, router().0, None, reconnects(changes, None)));
        network.send_replace(false);
        let hour = Duration::from_secs(3600);
        let online = async {
            tokio::time::sleep(hour).await;
            network.send_replace(true);
        };
        let (waited, ()) = tokio::join!(reconnection_wait(&tx, 1), online);
        assert_eq!(waited, hour + NETWORK_SETTLE_TIME);
        // Without another change, the PC gets time to come back.
        assert_eq!(reconnection_wait(&tx, 4).await, reconnect_delay(4));
        drop(tx);
        pump.await.unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn an_offline_mac_still_reconnects_to_a_pc_it_has_a_route_to() {
        let (tx, rx) = output_channel(8);
        // macOS always has a route to itself, as it has to a virtual machine.
        let (_network, changes) = watch::channel(false);
        let reconnects = reconnects(changes, Some("127.0.0.1"));
        let pump = tokio::spawn(pump(rx, router().0, None, reconnects));
        assert_eq!(reconnection_wait(&tx, 1).await, Duration::ZERO);
        assert_eq!(reconnection_wait(&tx, 4).await, reconnect_delay(4));
        drop(tx);
        pump.await.unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn a_network_change_or_wake_cuts_the_wait_of_one_reconnection() {
        let (tx, rx) = output_channel(8);
        let (network, changes) = watch::channel(true);
        let pump = tokio::spawn(pump(rx, router().0, None, reconnects(changes, None)));
        let second = Duration::from_secs(1);
        let wake = async {
            // The settling time does not start over with every change.
            for _ in 0..2 {
                tokio::time::sleep(second).await;
                network.send_replace(true);
            }
        };
        let (waited, ()) = tokio::join!(reconnection_wait(&tx, 4), wake);
        assert_eq!(waited, second + NETWORK_SETTLE_TIME);
        // A change while that attempt is under way counts for the next one.
        network.send_replace(true);
        assert_eq!(reconnection_wait(&tx, 5).await, NETWORK_SETTLE_TIME);
        assert_eq!(reconnection_wait(&tx, 5).await, reconnect_delay(5));
        drop(tx);
        pump.await.unwrap();
    }

    #[test]
    fn a_refused_certificate_ends_the_reconnections() {
        let (mut router, recorder) = router();
        let changes = router
            .model
            .apply(vec![window_order(1, true, rect(0, 0, 2, 2))]);
        router.apply_changes(changes);
        recorder.take();
        let trust = TrustGuard::new(ServerTrust::Authority);
        assert!(!trust.check(b"another certificate"));
        assert_eq!(
            router.reconnect(1, 5, Some(&trust)),
            AutoReconnectDecision::Stop
        );
        // The session ends instead of being interrupted.
        assert!(router.model.get(1).is_some() && router.stale.is_empty());

        let trust = TrustGuard::new(ServerTrust::Authority);
        assert_eq!(
            router.reconnect(1, 5, Some(&trust)),
            AutoReconnectDecision::Continue
        );
        assert!(router.model.get(1).is_none() && router.stale.contains(&1));
    }

    #[test]
    fn a_failed_launch_is_explained_in_words() {
        assert_eq!(launch_failure(ExecuteResult::Ok), None);
        for result in [
            ExecuteResult::HookNotLoaded,
            ExecuteResult::DecodeFailed,
            ExecuteResult::NotInAllowlist,
            ExecuteResult::FileNotFound,
            ExecuteResult::Fail,
            ExecuteResult::SessionLocked,
        ] {
            let failure = launch_failure(result).unwrap();
            assert!(failure.contains(' ') && failure.ends_with('.'), "{failure}");
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_resize_reconnection_keeps_windows_past_the_last_deadline() {
        let (mut router, recorder) = router();
        let changes = router
            .model
            .apply(vec![window_order(1, true, rect(1, 1, 2, 2))]);
        router.apply_changes(changes);
        router.interrupt();
        recorder.take();
        let (tx, rx) = output_channel(8);
        tx.try_send(RdpOutputEvent::AutoReconnected).unwrap();
        tx.try_send(RdpOutputEvent::DisplayResizeFallback(
            DisplayResizeFallbackReason::ReactivationTimedOut,
        ))
        .unwrap();
        let pump = tokio::spawn(pump(rx, router, None, online()));
        tokio::time::sleep(SYNCHRONIZE_TIMEOUT * 2).await;
        assert!(!recorder.take().contains(&Seen::Deleted(1)));
        drop(tx);
        pump.await.unwrap();
    }

    #[test]
    fn full_desktop_delivers_unclipped_dirty_pixels_without_window_orders() {
        let recorder = Recorder::default();
        let mut router = Router::new(DESKTOP, true, recorder.clone());
        let region = rect(4, 1, 2, 1);
        router.desktop_update(
            &[0x0011_2233, 0x0044_5566],
            NonZeroU16::new(6).unwrap(),
            NonZeroU16::new(3).unwrap(),
            region,
        );
        assert_eq!(
            recorder.take(),
            [Seen::Pixels {
                id: 0,
                content: (6, 3),
                region,
                bgra: vec![0x33, 0x22, 0x11, 255, 0x66, 0x55, 0x44, 255],
            }]
        );
        assert!(router.desktop.pixels.is_empty());
    }

    /// IronRDP can have sent it before it knew that the copies ended.
    #[test]
    fn a_row_copy_that_comes_too_late_asks_for_the_whole_window() {
        let recorder = Recorder::default();
        let mut router = Router::new(DESKTOP, true, recorder.clone());
        let asked = std::sync::Arc::new(Mutex::new(Vec::new()));
        let requests = asked.clone();
        router.repaint = Box::new(move |id| {
            let mut requests = requests.lock().unwrap();
            requests.push(id);
            // The first finds the queue full.
            requests.len() > 1
        });
        full_desktop(&mut router, [0; 16]);
        recorder.take();
        let mut copy = tile(u64::from(DESKTOP_ID), (4, 4), (0, 0, 4, 3), &[]);
        copy.scroll_rows = vec![1, 2, 3];
        for updates in [vec![copy], vec![], vec![]] {
            router.output(RdpOutputEvent::WindowSurfaceUpdates(updates));
        }
        assert!(
            recorder
                .take()
                .iter()
                .all(|seen| matches!(seen, Seen::Frame(_)))
        );
        assert_eq!(*asked.lock().unwrap(), [DESKTOP_ID; 2]);
    }

    #[test]
    fn full_desktop_takes_the_updates_of_its_surface() {
        let recorder = Recorder::default();
        let mut router = Router::new(DESKTOP, true, recorder.clone());
        let whole = |id| tile(id, (2, 2), (0, 0, 2, 2), &[7; 16]);
        router.surface_updates(&mut [whole(u64::from(DESKTOP_ID)), whole(9)]);
        let seen = recorder.take();
        assert_eq!(seen.len(), 1, "it has no other windows");
        assert!(matches!(
            &seen[0],
            Seen::Pixels {
                id: 0,
                content: (2, 2),
                ..
            }
        ));

        // After an interruption, too.
        router.interrupt();
        recorder.take();
        router.output(RdpOutputEvent::WindowSurfaceUpdates(vec![whole(
            u64::from(DESKTOP_ID),
        )]));
        assert!(matches!(
            recorder.take()[..],
            [Seen::Frame(true), Seen::Pixels { .. }, Seen::Frame(false)]
        ));
    }

    #[test]
    fn desktop_update_paints_only_the_part_inside_a_window() {
        let (mut router, recorder) = router();
        let changes = router
            .model
            .apply(vec![window_order(1, true, rect(1, 1, 2, 2))]);
        router.apply_changes(changes);
        recorder.take();

        let mut pixels = [0; 16];
        pixels[5] = 0x0011_2233; // (1, 1)
        full_desktop(&mut router, pixels);

        assert_eq!(
            recorder.take(),
            [Seen::Pixels {
                id: 1,
                content: (2, 2),
                region: rect(0, 0, 2, 2),
                bgra: vec![
                    0x33, 0x22, 0x11, 0xFF, 0, 0, 0, 0xFF, 0, 0, 0, 0xFF, 0, 0, 0, 0xFF
                ],
            }]
        );
    }

    #[test]
    fn partial_desktop_update_is_cut_to_the_window_and_offset_into_it() {
        let (mut router, recorder) = router();
        full_desktop(&mut router, [0; 16]);
        let changes = router
            .model
            .apply(vec![window_order(1, true, rect(1, 1, 3, 3))]);
        router.apply_changes(changes);
        recorder.take();

        // One changed pixel at (2, 3), inside the window at window position (1, 2).
        let one = NonZeroU16::new(4).unwrap();
        router.desktop_update(&[0x00AA_BBCC], one, one, rect(2, 3, 1, 1));

        assert_eq!(
            recorder.take(),
            [Seen::Pixels {
                id: 1,
                content: (3, 3),
                region: rect(1, 2, 1, 1),
                bgra: vec![0xCC, 0xBB, 0xAA, 0xFF],
            }]
        );
    }

    #[test]
    fn new_window_is_painted_from_the_desktop_but_a_moved_one_is_not() {
        let (mut router, recorder) = router();
        full_desktop(&mut router, [0x0000_00FF; 16]);

        let changes = router
            .model
            .apply(vec![window_order(1, true, rect(0, 0, 2, 1))]);
        router.apply_changes(changes);
        assert_eq!(
            recorder.take(),
            [
                Seen::Upserted(1, Some(rect(0, 0, 2, 1))),
                Seen::Pixels {
                    id: 1,
                    content: (2, 1),
                    region: rect(0, 0, 2, 1),
                    bgra: vec![0xFF, 0, 0, 0xFF, 0xFF, 0, 0, 0xFF],
                }
            ]
        );

        let changes = router
            .model
            .apply(vec![window_order(1, false, rect(2, 2, 2, 1))]);
        router.apply_changes(changes);
        assert_eq!(recorder.take(), [Seen::Upserted(1, Some(rect(2, 2, 2, 1)))]);
    }

    #[test]
    fn window_hanging_off_the_desktop_gets_only_its_on_screen_part() {
        let (mut router, recorder) = router();
        full_desktop(&mut router, [0; 16]);
        let changes = router
            .model
            .apply(vec![window_order(1, true, rect(-1, -1, 3, 3))]);
        router.apply_changes(changes);

        let seen = recorder.take();
        assert_eq!(seen[0], Seen::Upserted(1, Some(rect(0, 0, 2, 2))));
        assert!(matches!(
            &seen[1],
            Seen::Pixels { content: (3, 3), region, .. } if *region == rect(1, 1, 2, 2)
        ));
    }

    fn tile(
        id: u64,
        (width, height): (u16, u16),
        (left, top, right, bottom): (u16, u16, u16, u16),
        data: &[u8],
    ) -> WindowUpdate {
        WindowUpdate::new(
            id,
            width,
            height,
            ExclusiveRectangle {
                left,
                top,
                right,
                bottom,
            },
            data.to_vec(),
        )
    }

    #[test]
    fn desktop_rows_remain_opaque_across_partial_updates() {
        let (mut router, recorder) = router();
        let four = NonZeroU16::new(4).unwrap();
        router.desktop_update(&[0x8033_2211], four, four, rect(3, 2, 1, 1));
        let changes = router
            .model
            .apply(vec![window_order(1, true, rect(0, 1, 4, 2))]);
        router.apply_changes(changes);
        let mut expected = [0, 0, 0, 255].repeat(7);
        expected.extend([0x11, 0x22, 0x33, 255]);
        assert_eq!(
            recorder.take(),
            [
                Seen::Upserted(1, Some(rect(0, 1, 4, 2))),
                Seen::Pixels {
                    id: 1,
                    content: (4, 2),
                    region: rect(0, 0, 4, 2),
                    bgra: expected
                }
            ]
        );
    }

    /// Windows sends a picture once, whether or not it announced the window yet.
    #[test]
    fn a_picture_from_before_its_window_is_asked_for_again() {
        let (mut router, _) = router();
        let asked = std::sync::Arc::new(Mutex::new(Vec::new()));
        let requests = asked.clone();
        router.repaint = Box::new(move |id| {
            requests.lock().unwrap().push(id);
            true
        });
        let picture = || [tile(1, (4, 4), (0, 0, 4, 4), &[1; 64])];
        let announce = |router: &mut Router<Recorder>, id| {
            let changes = router.model.apply(vec![window_order(id, true, DESKTOP)]);
            router.apply_changes(changes);
            std::mem::take(&mut *asked.lock().unwrap())
        };

        router.surface_updates(&mut picture());
        router.surface_updates(&mut picture());
        assert_eq!(announce(&mut router, 1), [1]);
        assert!(announce(&mut router, 2).is_empty(), "it has none yet");
        router.surface_updates(&mut picture());
        assert!(announce(&mut router, 1).is_empty(), "nothing is missing");

        // Windows lists its windows again.
        router.clear_windows();
        assert_eq!(announce(&mut router, 1), [1]);
        assert!(announce(&mut router, 2).is_empty());

        // Menus come and go all the time, and have newer numbers.
        for id in 0..2 * MAX_UNSEEN as u64 {
            router.surface_updates(&mut [tile(100 + id, (4, 4), (0, 0, 4, 4), &[1; 64])]);
        }
        router.surface_updates(&mut picture());
        router.clear_windows();
        assert_eq!(announce(&mut router, 1), [1]);

        // A new connection starts with new pictures.
        router.surface_updates(&mut picture());
        router.interrupt();
        assert!(announce(&mut router, 1).is_empty());
    }

    #[test]
    fn a_picture_is_asked_for_again_until_there_is_room() {
        let (mut router, _) = router();
        let answers = Mutex::new(vec![true, false]);
        let asked = std::sync::Arc::new(Mutex::new(0));
        let count = asked.clone();
        router.repaint = Box::new(move |_| {
            *count.lock().unwrap() += 1;
            answers.lock().unwrap().pop().unwrap()
        });
        router.surface_updates(&mut [tile(1, (4, 4), (0, 0, 4, 4), &[1; 64])]);
        for y in 0..3 {
            let order = window_order(1, y == 0, rect(0, y, 4, 4));
            let changes = router.model.apply(vec![order]);
            router.apply_changes(changes);
        }
        assert_eq!(*asked.lock().unwrap(), 2);
    }

    #[test]
    fn large_standalone_update_transfers_pixels_and_preserves_borrowing_sinks() {
        let (mut router, recorder) = router();
        let changes = router.model.apply(vec![window_order(1, true, DESKTOP)]);
        router.apply_changes(changes);
        recorder.take();
        let mut updates = [tile(
            1,
            (128, 128),
            (0, 0, 128, 128),
            &[10, 20, 30, 255].repeat(128 * 128),
        )];
        router.surface_updates(&mut updates);
        assert!(updates[0].data.is_empty());
        assert_eq!(
            recorder.take(),
            [Seen::Pixels {
                id: 1,
                content: (128, 128),
                region: rect(0, 0, 128, 128),
                bgra: [30, 20, 10, 255].repeat(128 * 128),
            }]
        );
    }

    #[test]
    fn surfaced_window_ignores_the_desktop_and_converts_rgba_to_bgra() {
        let (mut router, recorder) = router();
        let changes = router
            .model
            .apply(vec![window_order(1, true, rect(0, 0, 2, 2))]);
        router.apply_changes(changes);
        recorder.take();

        router.surface_updates(&mut [tile(
            1,
            (2, 2),
            (1, 0, 2, 2),
            &[10, 20, 30, 255, 40, 50, 60, 128],
        )]);
        assert_eq!(
            recorder.take(),
            [Seen::Pixels {
                id: 1,
                content: (2, 2),
                region: rect(1, 0, 1, 2),
                bgra: vec![30, 20, 10, 0xFF, 30, 25, 20, 128],
            }]
        );

        full_desktop(&mut router, [0x00FF_FFFF; 16]);
        assert!(recorder.take().is_empty());
    }

    #[test]
    fn surface_tiles_are_interleaved_by_row_and_keep_alpha() {
        let (mut router, recorder) = router();
        let changes = router.model.apply(vec![window_order(1, true, DESKTOP)]);
        router.apply_changes(changes);
        recorder.take();

        router.surface_updates(&mut [
            tile(1, (4, 4), (1, 1, 2, 3), &[10, 20, 30, 255, 40, 50, 60, 128]),
            tile(
                1,
                (4, 4),
                (2, 1, 4, 3),
                &[1, 0, 0, 255, 2, 0, 0, 255, 3, 0, 0, 255, 4, 0, 0, 255],
            ),
        ]);
        assert_eq!(
            recorder.take(),
            [Seen::Pixels {
                id: 1,
                content: (4, 4),
                region: rect(1, 1, 3, 2),
                bgra: vec![
                    30, 20, 10, 255, 0, 0, 1, 255, 0, 0, 2, 255, 30, 25, 20, 128, 0, 0, 3, 255, 0,
                    0, 4, 255,
                ],
            }]
        );
    }

    #[test]
    fn premultiplied_surface_tiles_keep_their_bytes() {
        let (mut router, recorder) = router();
        let changes = router.model.apply(vec![window_order(1, true, DESKTOP)]);
        router.apply_changes(changes);
        recorder.take();
        let bgra = |region, data: &[u8]| {
            let mut update = tile(1, (4, 4), region, data);
            update.format = WindowPixelFormat::PremultipliedBgra;
            update
        };
        let seen = |region, bgra: &[u8]| Seen::Pixels {
            id: 1,
            content: (4, 4),
            region,
            bgra: bgra.to_vec(),
        };

        router.surface_updates(&mut [bgra((0, 0, 2, 1), &[10, 20, 60, 128, 5, 0, 30, 64])]);
        assert_eq!(
            recorder.take(),
            [seen(rect(0, 0, 2, 1), &[10, 20, 60, 128, 5, 0, 30, 64])]
        );

        router.surface_updates(&mut [
            bgra((1, 1, 2, 3), &[10, 20, 60, 128, 7, 8, 90, 200]),
            bgra((2, 1, 3, 3), &[5, 0, 30, 64, 1, 2, 3, 4]),
        ]);
        assert_eq!(
            recorder.take(),
            [seen(
                rect(1, 1, 2, 2),
                &[10, 20, 60, 128, 5, 0, 30, 64, 7, 8, 90, 200, 1, 2, 3, 4]
            )]
        );
    }

    #[test]
    fn surface_tiles_keep_order_and_stop_at_gaps_resizes_and_other_windows() {
        let (mut router, recorder) = router();
        let changes = router.model.apply(vec![
            window_order(1, true, DESKTOP),
            window_order(2, true, DESKTOP),
        ]);
        router.apply_changes(changes);
        recorder.take();
        let pixel = |id, width, x, y| tile(id, (width, 4), (x, y, x + 1, y + 1), &[0, 0, 0, 255]);
        let mut short = pixel(1, 4, 0, 0);
        short.data.pop();
        router.surface_updates(&mut [
            short,
            pixel(1, 4, 1, 0),
            pixel(1, 4, 3, 0),
            pixel(1, 4, 3, 0),
            pixel(1, 4, 0, 0),
            pixel(1, 4, 1, 1),
            pixel(1, 5, 2, 1),
            pixel(2, 5, 3, 1),
        ]);
        let actual: Vec<_> = recorder
            .take()
            .into_iter()
            .map(|event| match event {
                Seen::Pixels {
                    id,
                    content,
                    region,
                    ..
                } => (id, content.0, region.x, region.y, region.width),
                _ => panic!("expected pixels"),
            })
            .collect();
        assert_eq!(
            actual,
            [
                (1, 4, 1, 0, 1),
                (1, 4, 3, 0, 1),
                (1, 4, 3, 0, 1),
                (1, 4, 0, 0, 1),
                (1, 4, 1, 1, 1),
                (1, 5, 2, 1, 1),
                (2, 5, 3, 1, 1),
            ]
        );
    }

    #[test]
    fn opaque_and_translucent_blocks_match_per_pixel_conversion() {
        let mut rgba = [10, 20, 30, 255].repeat(64 * 3 + 1);
        let mut expected = [30, 20, 10, 255].repeat(64 * 3 + 1);
        for index in [64 * 2 - 1, 64 * 2, 64 * 3] {
            rgba[index * 4 + 3] = 128;
            expected[index * 4..index * 4 + 4].copy_from_slice(&[15, 10, 5, 128]);
        }
        premultiply_bgra(&mut rgba);
        assert_eq!(rgba, expected);
    }

    #[test]
    fn premultiplication_rounds_each_channel_for_every_alpha() {
        for alpha in 0..=255_u8 {
            for channel in 0..=255_u8 {
                let mut pixel = [channel, 255, 0, alpha];
                premultiply_bgra(&mut pixel);
                let expected = ((u16::from(channel) * u16::from(alpha) + 127) / 255) as u8;
                assert_eq!(pixel, [0, alpha, expected, alpha]);
            }
        }
    }

    #[test]
    #[ignore = "run with --release --ignored --nocapture to measure the EGFX conversion alone"]
    fn measure_surface_conversion() {
        use std::{hint::black_box, time::Instant};

        for (width, height) in [(1600, 1000), (1920, 1080), (2880, 1800), (3840, 2160)] {
            for (case, interior, edge) in [
                ("opaque", 255, 255),
                ("border", 255, 128),
                ("translucent", 128, 128),
            ] {
                // Match the mock host's one-pixel border, with uniform windows as controls.
                let mut input = vec![[12_u8, 25, 37, interior]; width * height];
                for (y, row) in input.chunks_exact_mut(width).enumerate() {
                    if y == 0 || y == height - 1 {
                        row.fill([12, 25, 37, edge]);
                    } else {
                        row[0][3] = edge;
                        row[width - 1][3] = edge;
                    }
                }

                let mut output = input.clone();
                let mut samples = Vec::with_capacity(100);
                for i in 0..105 {
                    // Conversion is in place. Don't swap channels or multiply alpha twice.
                    output.copy_from_slice(&input);
                    let start = Instant::now();
                    premultiply_bgra(black_box(output.as_flattened_mut()));
                    black_box(&output);
                    let elapsed = start.elapsed();
                    if i >= 5 {
                        samples.push(elapsed);
                    }
                }
                for (src, dst) in input.iter().zip(&output) {
                    let expected = if src[3] == 255 {
                        [37, 25, 12, 255]
                    } else {
                        [19, 13, 6, 128]
                    };
                    assert_eq!(*dst, expected);
                }
                samples.sort_unstable();
                eprintln!(
                    "{width}x{height} {case} RGBA to premultiplied BGRA: p50 {:?}, p95 {:?}, p99 {:?}",
                    samples[49], samples[94], samples[98]
                );
            }
        }
    }

    #[test]
    fn surface_update_for_unknown_window_is_dropped() {
        let (mut router, recorder) = router();
        router.surface_updates(&mut [tile(9, (1, 1), (0, 0, 1, 1), &[1, 2, 3, 4])]);
        assert!(recorder.take().is_empty());
    }

    #[test]
    fn deleted_window_stops_receiving_pixels() {
        let (mut router, recorder) = router();
        let changes = router
            .model
            .apply(vec![window_order(1, true, rect(0, 0, 2, 2))]);
        router.apply_changes(changes);
        let changes = router.model.apply(vec![WindowingOrder::Window(WindowOrder {
            window_id: 1,
            is_new: false,
            body: WindowOrderBody::Deleted,
        })]);
        router.apply_changes(changes);
        recorder.take();

        full_desktop(&mut router, [0x00FF_FFFF; 16]);
        assert!(recorder.take().is_empty());
    }

    fn synchronized() -> WindowingOrder {
        WindowingOrder::Desktop(DesktopOrder::ActivelyMonitored(MonitoredDesktop {
            hooked: false,
            arc_began: false,
            arc_completed: true,
            active_window_id: None,
            z_order: None,
        }))
    }

    #[test]
    fn an_interruption_keeps_windows_until_the_server_lists_them_again() {
        let (mut router, recorder) = router();
        let changes = router.model.apply(vec![
            window_order(1, true, rect(0, 0, 2, 2)),
            window_order(2, true, rect(2, 2, 2, 2)),
        ]);
        router.apply_changes(changes);
        recorder.take();

        // Every attempt reports the interruption.
        router.interrupt();
        router.interrupt();
        assert!(recorder.take().is_empty());

        let changes = router
            .model
            .apply(vec![window_order(1, true, rect(0, 0, 2, 2))]);
        router.apply_changes(changes);
        assert_eq!(recorder.take(), [Seen::Upserted(1, Some(rect(0, 0, 2, 2)))]);
        let changes = router.model.apply(vec![synchronized()]);
        router.apply_changes(changes);
        assert_eq!(recorder.take(), [Seen::Deleted(2)]);
    }

    #[test]
    fn a_program_needs_the_display_only_while_connected() {
        let (mut router, recorder) = router();
        let request = |active| {
            RailControlEvent::PowerDisplayRequest(ironrdp_rail::pdu::PowerDisplayRequestPdu {
                active,
            })
        };
        for active in [false, true, true, false, true] {
            router.rail_control(request(active));
        }
        router.interrupt();
        router.interrupt();
        router.rail_control(request(true));
        router.finish(SessionState::Ended, "");
        assert_eq!(
            recorder.take(),
            [true, false, true, false, true, false].map(Seen::DisplayRequired)
        );
    }

    #[test]
    fn a_session_that_ends_while_interrupted_closes_its_windows() {
        let (mut router, recorder) = router();
        let changes = router
            .model
            .apply(vec![window_order(1, true, rect(0, 0, 2, 2))]);
        router.apply_changes(changes);
        router.interrupt();
        recorder.take();

        router.finish(SessionState::Failed, "gone");
        assert_eq!(recorder.take(), [Seen::Deleted(1)]);
    }

    #[tokio::test(start_paused = true)]
    async fn windows_the_server_never_lists_again_close_after_a_while() {
        let (mut router, recorder) = router();
        let changes = router
            .model
            .apply(vec![window_order(1, true, rect(0, 0, 2, 2))]);
        router.apply_changes(changes);
        router.interrupt();
        recorder.take();

        let (tx, rx) = output_channel(8);
        tx.try_send(RdpOutputEvent::AutoReconnected).unwrap();
        let pump = tokio::spawn(pump(rx, router, None, online()));
        tokio::time::sleep(SYNCHRONIZE_TIMEOUT - Duration::from_secs(1)).await;
        assert!(recorder.take().is_empty());
        tokio::time::sleep(Duration::from_secs(2)).await;
        assert_eq!(recorder.take(), [Seen::Deleted(1)]);
        drop(tx);
        pump.await.unwrap();
    }

    #[test]
    fn a_resized_desktop_shows_more_of_its_windows() {
        let (mut router, recorder) = router();
        let changes = router
            .model
            .apply(vec![window_order(1, true, rect(3, 0, 4, 2))]);
        router.apply_changes(changes);
        assert_eq!(recorder.take(), [Seen::Upserted(1, Some(rect(3, 0, 1, 2)))]);

        router.desktop_resized(4, 4);
        assert!(recorder.take().is_empty());
        router.desktop_resized(8, 4);
        assert_eq!(
            recorder.take(),
            [
                Seen::DesktopReset,
                Seen::Upserted(1, Some(rect(3, 0, 4, 2)))
            ]
        );
    }

    #[test]
    fn work_area_is_clamped_to_the_wire_range() {
        assert_eq!(
            work_area_parameter(&rect(-5, 50, 100_000, 100)),
            ClientSystemParameter::WorkArea(SystemParameterRectangle {
                left: 0,
                top: 50,
                right: u16::MAX,
                bottom: 150,
            })
        );
    }

    #[test]
    fn programs_start_in_the_profile_folder_unless_told_otherwise() {
        let launch = |working_directory: &str, is_app_user_model_id: bool| Launch {
            program: "notepad.exe".to_owned(),
            arguments: String::new(),
            working_directory: working_directory.to_owned(),
            is_app_user_model_id,
        };

        let pdu = execute_pdu(&launch("", false));
        assert_eq!(pdu.working_directory, "%USERPROFILE%");
        assert_eq!(pdu.flags, ExecutePdu::EXPAND_WORKING_DIRECTORY);

        let pdu = execute_pdu(&launch(r"C:\Work", false));
        assert_eq!(pdu.working_directory, r"C:\Work");
        assert_eq!(pdu.flags, 0);

        let pdu = execute_pdu(&launch("", true));
        assert_eq!(pdu.working_directory, "");
        assert_eq!(pdu.flags, ExecutePdu::APP_USER_MODEL_ID);
    }

    #[test]
    fn a_sign_out_is_told_apart_from_a_disconnection() {
        let reason = |code| {
            GracefulDisconnectReason::Other(ErrorInfo::ProtocolIndependentCode(code).description())
        };
        let by_tool = reason(ProtocolIndependentCode::RpcInitiatedDisconnectByuser);
        let logoff = reason(ProtocolIndependentCode::LogoffByUser);
        let (mut apps, _) = router();
        // Windows signs a RemoteApp session out this way once its last window is gone.
        assert!(is_sign_out(&by_tool, &apps));
        assert!(is_sign_out(&logoff, &apps));
        apps.model.apply(vec![window_order(1, true, DESKTOP)]);
        assert!(!is_sign_out(&by_tool, &apps));
        assert!(is_sign_out(&logoff, &apps));
        // A minimized window has nothing to show, but its program still runs.
        for (state, open) in [
            (ShowState::Hide, false),
            (ShowState::Minimized, true),
            (ShowState::Show, true),
        ] {
            apps.model.apply(vec![WindowingOrder::Window(WindowOrder {
                window_id: 1,
                is_new: false,
                body: WindowOrderBody::State(Box::new(WindowState {
                    show_state: Some(state),
                    ..WindowState::default()
                })),
            })]);
            assert_eq!(is_sign_out(&by_tool, &apps), !open);
        }
        let desktop = Router::new(DESKTOP, true, Recorder::default());
        assert!(!is_sign_out(&by_tool, &desktop));
        assert!(is_sign_out(&logoff, &desktop));
        assert!(!is_sign_out(
            &reason(ProtocolIndependentCode::IdleTimeout),
            &apps
        ));
        assert!(!is_sign_out(
            &GracefulDisconnectReason::UserInitiated,
            &apps
        ));
        assert!(!is_sign_out(
            &GracefulDisconnectReason::ServerInitiated,
            &apps
        ));
    }

    #[test]
    fn move_and_tracking_sizes_account_for_resize_margins_once() {
        let margins = Margins {
            left: 10,
            top: 0,
            right: 10,
            bottom: 10,
        };
        let frame = rect(0, 40, 2512, 1500);
        assert_eq!(
            move_rectangle(frame, margins),
            Rectangle {
                left: -10,
                top: 40,
                right: 2522,
                bottom: 1550,
            }
        );
        let limits = MinMaxInfoPdu {
            window_id: 7,
            values: [0, 0, 0, 0, 664, 404, 2532, 1510],
        };
        let start = LocalMoveSizePdu {
            window_id: 7,
            is_start: true,
            move_size_type: MoveSizeType::BottomRight,
            x: 0,
            y: 0,
        };
        let resize = MoveSize::new(&start, Some(&limits), margins);
        assert_eq!(resize.min_size, (644, 394));
        assert_eq!(resize.max_size, (frame.width, frame.height));
    }

    #[test]
    fn the_mac_moves_windows_unless_the_keyboard_does() {
        let pdu = |kind, is_start| LocalMoveSizePdu {
            window_id: 7,
            is_start,
            move_size_type: kind,
            x: 40,
            y: 12,
        };
        let (mut router, sink) = router();

        // Without size limits, any size goes.
        router.local_move(&pdu(MoveSizeType::Move, true));
        router.local_move(&pdu(MoveSizeType::Move, false));
        // A move says where the pointer holds the window.
        let unlimited = MoveSize {
            kind: MoveSizeType::Move,
            min_size: (0, 0),
            max_size: (u32::MAX, u32::MAX),
            grab: (40, 12),
        };
        assert_eq!(
            sink.take(),
            [Seen::MoveSizeStarted(7, unlimited), Seen::MoveSizeEnded(7)]
        );

        // The Min Max Info PDU before a resize sets its limits.
        router.rail_control(RailControlEvent::MinMaxInfo(MinMaxInfoPdu {
            window_id: 7,
            values: [2586, 1562, 0, 0, 664, 404, 2590, 1630],
        }));
        router.local_move(&pdu(MoveSizeType::BottomRight, true));
        router.local_move(&pdu(MoveSizeType::BottomRight, false));
        // A resize's start holds the pointer position, which the Mac does not need.
        let limited = MoveSize {
            kind: MoveSizeType::BottomRight,
            min_size: (664, 404),
            max_size: (2590, 1630),
            grab: (0, 0),
        };
        assert_eq!(
            sink.take(),
            [Seen::MoveSizeStarted(7, limited), Seen::MoveSizeEnded(7)]
        );

        // Limits for another window do not apply, and a start ends a move whose end never came.
        let mut other = pdu(MoveSizeType::Move, true);
        other.window_id = 8;
        router.local_move(&pdu(MoveSizeType::Move, true));
        router.local_move(&other);
        router.local_move(&pdu(MoveSizeType::Move, false));
        assert_eq!(
            sink.take(),
            [
                Seen::MoveSizeStarted(
                    7,
                    MoveSize {
                        min_size: (664, 404),
                        max_size: (2590, 1630),
                        ..unlimited
                    }
                ),
                Seen::MoveSizeEnded(7),
                Seen::MoveSizeStarted(8, unlimited),
            ]
        );
        let mut other_end = pdu(MoveSizeType::Move, false);
        other_end.window_id = 8;
        router.local_move(&other_end);
        assert_eq!(sink.take(), [Seen::MoveSizeEnded(8)]);

        // Windows itself moves a window with the keyboard, and the Mac hears of neither end.
        router.local_move(&pdu(MoveSizeType::KeyMove, true));
        router.local_move(&pdu(MoveSizeType::KeyMove, false));
        router.local_move(&pdu(MoveSizeType::KeySize, true));
        router.local_move(&pdu(MoveSizeType::KeySize, false));
        assert_eq!(sink.take(), []);
    }
}
