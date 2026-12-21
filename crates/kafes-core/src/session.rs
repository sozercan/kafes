//! One RemoteApp or desktop session. Runs IronRDP and delivers updates to the Mac.

pub use crate::clipboard::ClipboardMode;
use crate::input::{Input, InputQueue};
use core::num::NonZeroU16;
use std::collections::BTreeMap;
use std::sync::Arc;
#[cfg(test)]
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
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
use ironrdp::session::GracefulDisconnectReason;
use ironrdp_cliprdr_native::MacClipboard;
use ironrdp_egfx::compositor::{WindowScrollSubscription, WindowUpdate};
use ironrdp_rail::pdu::{
    ActivatePdu, ClientStatusPdu, ClientSystemParameter, ExecutePdu, ExecuteResult,
    GetApplicationIdRequestPdu, LanguageImeInfoPdu, LanguageProfileType, LocalMoveSizePdu,
    MinMaxInfoPdu, RailGuid, Rectangle, SystemCommand, SystemCommandPdu, SystemParameterRectangle,
    WindowMovePdu,
};
use ironrdp_rdpdr_native::{backend::NixRdpdrBackendFactory, printer::PrintTarget};
use tracing::{debug, info, warn};

pub use ironrdp_rail::pdu::MoveSizeType;

use crate::keymap::{self, CommandKey};
use crate::trust::{ServerTrust, TrustGuard};
use crate::windows::{Change, Icon, Margins, Rect, ResizeMargins, Window, WindowModel};

/// How many times an interrupted session reconnects before giving up.
const MAX_RECONNECT_ATTEMPTS: u32 = 5;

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
    /// Request the Windows shell and one desktop framebuffer instead of RemoteApp.
    pub full_desktop: bool,
    /// The session desktop in pixels: the Mac display at its backing resolution.
    pub desktop_width: u16,
    pub desktop_height: u16,
    /// Windows display scaling in percent, 100 to 500.
    pub scale_percent: u32,
    /// The part of the desktop windows may cover when maximized, in desktop pixels.
    pub work_area: Rect,
    pub command_key: CommandKey,
    /// Share the clipboard with the Mac pasteboard. The session must then be started on the
    /// main thread, where the pasteboard lives.
    pub clipboard: ClipboardMode,
    pub audio: bool,
    pub video: bool,
    pub sharing: Sharing,
    /// Windows keyboard layout or 0 to keep the server's choice.
    pub keyboard_layout: u32,
    /// Connect without NLA. Only for the mock host.
    pub insecure: bool,
    /// The server certificates to accept.
    pub server_trust: ServerTrust,
}

/// Local devices that the user chose to share with this PC.
#[derive(Default, Clone, Debug)]
pub struct Sharing {
    pub microphone: bool,
    pub camera: bool,
    pub folder: Option<String>,
    pub printer: bool,
    /// Print jobs may finish after the RDP session and its sink have gone away.
    pub print_failed: Option<extern "C" fn()>,
}

impl Sharing {
    fn backend(&self) -> anyhow::Result<Option<NixRdpdrBackendFactory>> {
        if self.folder.is_none() && !self.printer {
            return Ok(None);
        }
        // No drive is announced for a printer-only connection.
        let mut factory = NixRdpdrBackendFactory::new(self.folder.clone().unwrap_or_default());
        if let Some(folder) = &self.folder {
            let path = std::path::Path::new(folder);
            anyhow::ensure!(
                path.is_absolute() && path.is_dir(),
                "the shared folder is unavailable"
            );
            factory = factory.with_drive(1, "Mac".to_owned());
        }
        if self.printer {
            let report = self.print_failed;
            let target = PrintTarget::DefaultPdfPrinter(Arc::new(move || {
                if let Some(report) = report {
                    report();
                }
            }));
            factory = factory.with_printer("Mac Printer".to_owned(), target);
        }
        Ok(Some(factory))
    }
}

impl Settings {
    fn sharing(&self) -> Sharing {
        if self.insecure {
            Sharing::default()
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SessionState {
    Connected,
    Reconnecting,
    /// The replacement connection already requests the last submitted desktop dimensions.
    ResizeFallback,
    /// The session ended normally.
    Ended,
    /// Windows signed the session out, so nothing is left running in it. It does that on
    /// its own about 20 seconds after the last RemoteApp program closes.
    SignedOut,
    /// The connection could not be made or was lost.
    Failed,
    /// The server presented a certificate the session does not trust, so the session
    /// ended before the password was sent. The message is the certificate's SHA-256
    /// fingerprint.
    CertificateRefused,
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
        let (min_size, max_size) = match limits {
            // Minimum track size, then maximum track size.
            Some(info) => (
                size(info.values[4], info.values[5]),
                size(info.values[6], info.values[7]),
            ),
            None => ((0, 0), (u32::MAX, u32::MAX)),
        };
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

/// Receives session events. Every method is called on the session's own thread.
pub trait Sink: Send + 'static {
    fn state(&mut self, state: SessionState, message: &str);
    /// The session connected, trusting the server as `trust` says. Called before
    /// `SessionState::Connected`, after every connection, reconnects included.
    fn server_trusted(&mut self, trust: &ServerTrust);
    /// A window is new or changed. `visible` is the part to show, in desktop pixels;
    /// `None` means the window is hidden or minimized.
    fn window_upserted(&mut self, window: &Window, visible: Option<Rect>);
    fn window_deleted(&mut self, id: u32);
    /// The graphics pipeline reset or reactivated, even if the resolution stayed the same.
    fn desktop_reset(&mut self) {}
    /// New pixels for `region` of a window's content. `content` is the size of the bitmap
    /// to fit to the whole window frame. `region` is in bitmap pixels, and `bgra` holds
    /// premultiplied BGRA8888 pixels, row-major. Full desktop sessions send the
    /// entire display as id 0, without any window orders.
    fn window_pixels(&mut self, id: u32, content: (u32, u32), region: Rect, bgra: &[u8]);
    /// A large standalone update. Asynchronous sinks can keep the allocation.
    fn window_pixels_owned(&mut self, id: u32, content: (u32, u32), region: Rect, bgra: Vec<u8>) {
        self.window_pixels(id, content, region, &bgra);
    }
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
    fn launch_result(&mut self, program: &str, ok: bool, detail: &str);
    /// The user started moving or resizing a window, which the Mac now does locally.
    fn move_size_started(&mut self, id: u32, move_size: MoveSize);
    /// The server ended a move or resize, after the button release or because it was
    /// cancelled, such as with Escape.
    fn move_size_ended(&mut self, id: u32);
}

/// The handle the embedding app keeps. Dropping it ends the session.
pub struct Session {
    can_resize: Arc<AtomicBool>,
    full_desktop: bool,
    input: Arc<InputQueue>,
    resize_margins: ResizeMargins,
    command_key: CommandKey,
    clipboard: Option<MacClipboard>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl Session {
    /// Starts connecting.
    pub fn start(
        settings: Settings,
        launch: Option<Launch>,
        sink: impl Sink,
    ) -> anyhow::Result<Self> {
        let full_desktop = settings.full_desktop;
        anyhow::ensure!(
            !full_desktop || launch.is_none(),
            "program launches require RemoteApp"
        );
        let desktop = Rect {
            x: 0,
            y: 0,
            width: u32::from(settings.desktop_width),
            height: u32::from(settings.desktop_height),
        };
        let command_key = settings.command_key;
        let trust = TrustGuard::new(settings.server_trust.clone());
        let config = build_config(&settings, &trust)?;
        // Peer enrollment never reads or updates password-session certificate pins.
        let trust = settings.entra.is_none().then_some(trust);

        // A single graphics event can contain a full Retina frame. IronRDP
        // backpressures incremental updates, so keep only a few in flight.
        let (output_sender, output_receiver) = output_channel(4);
        let port = config.destination().port();
        let mut client = RdpClient::new(config, output_sender)
            .with_auto_reconnect(MAX_RECONNECT_ATTEMPTS)
            .with_desktop_updates();
        if let Some(factory) = settings.sharing().backend()? {
            client = client.with_rdpdr_backend_factory(Box::new(factory));
        }
        if let Some(tunnel) = settings.tailcat {
            client = client.with_direct_stream_factory(move || tunnel.clone().open(port));
        }
        let input = client.input_sender();

        let (client, clipboard) = match crate::clipboard::open(settings.clipboard, input.clone()) {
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
        let router = Router::new(desktop, full_desktop, sink);
        let resize_margins = router.model.resize_margins.clone();
        let can_resize = router.can_resize.clone();
        let thread = std::thread::Builder::new()
            .name("kafes-session".to_owned())
            .spawn(move || {
                let pump = runtime.spawn(pump(output_receiver, router, trust));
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
            command_key,
            clipboard,
            thread: Some(thread),
        })
    }

    pub fn launch(&self, launch: &Launch) -> bool {
        !self.full_desktop
            && self
                .input
                .push(Input::Event(RdpInputEvent::RailExecute(execute_pdu(
                    launch,
                ))))
    }

    /// Moves the pointer to a desktop position, in pixels.
    pub fn mouse_move(&self, x: u16, y: u16) {
        self.apply([Operation::MouseMove(MousePosition { x, y })]);
    }

    /// Presses or releases a button at a desktop position. Buttons: 0 left, 1 middle, 2 right,
    /// 3 back, 4 forward.
    pub fn mouse_button(&self, x: u16, y: u16, button: u8, pressed: bool) {
        let button = match button {
            0 => MouseButton::Left,
            1 => MouseButton::Middle,
            2 => MouseButton::Right,
            3 => MouseButton::X1,
            4 => MouseButton::X2,
            _ => return,
        };
        let position = Operation::MouseMove(MousePosition { x, y });
        let button = if pressed {
            Operation::MouseButtonPressed(button)
        } else {
            Operation::MouseButtonReleased(button)
        };
        self.apply([position, button]);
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

    /// Asks the server to move and resize a window to `frame`, in desktop pixels. The
    /// server answers with the frame it actually applied.
    pub fn move_window(&self, id: u32, frame: Rect) {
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

    /// Request a new resolution on the desktop session's Display Control channel.
    pub fn resize_desktop(&self, width: u16, height: u16, scale_percent: u32) -> bool {
        self.can_resize.load(Ordering::Relaxed)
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
        if self.full_desktop {
            return;
        }
        self.input
            .push(Input::Event(RdpInputEvent::RailSystemParameters(vec![
                work_area_parameter(&work_area),
            ])));
    }

    /// Exchanges clipboard changes with the Mac pasteboard. Call on the main thread, a few
    /// times a second.
    pub fn poll_clipboard(&mut self) {
        if let Some(clipboard) = &mut self.clipboard {
            clipboard.poll();
        }
    }

    fn rail(&self, event: RailInputEvent) {
        if self.full_desktop {
            return;
        }
        self.input.push(Input::Event(RdpInputEvent::Rail(event)));
    }

    fn apply<const N: usize>(&self, operations: [Operation; N]) {
        self.input.push(Input::Operations(operations.into()));
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        self.input.close();
        if let Some(thread) = self.thread.take() {
            // No event reaches the sink after this returns.
            let _ = thread.join();
        }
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
                .any(|window| window.visible_frame(&router.desktop).is_some()))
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

pub(crate) fn build_config(settings: &Settings, trust: &TrustGuard) -> anyhow::Result<Config> {
    anyhow::ensure!(!settings.host.is_empty(), "the host is empty");
    anyhow::ensure!(
        settings.desktop_width != 0 && settings.desktop_height != 0,
        "the desktop size is empty"
    );
    let sharing = settings.sharing();
    let playback = settings.audio && !settings.insecure;
    // The app drops a device it has no permission for, so record what is left.
    info!(
        playback,
        microphone = sharing.microphone,
        camera = sharing.camera,
        "Devices offered to the PC"
    );
    let mut builder = ConfigBuilder::new()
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
        .with_remote_application_mode(!settings.full_desktop)
        // Windows 11 ends RemoteApp sessions that do not use the graphics pipeline.
        .with_graphics_pipeline(true)
        .with_background_graphics(true)
        .with_h264_decoder(if settings.video {
            crate::video::decoder_factory()
        } else {
            None
        })
        .with_sound(playback)
        .with_audio_latency(Duration::from_millis(60))
        .with_audio_capture(sharing.microphone)
        // Keep the Remote Audio handshake even for recording without playback.
        .with_rdpdr(playback || sharing.microphone || sharing.printer || sharing.folder.is_some())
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
    if !settings.full_desktop {
        builder = builder
            .with_rail_system_parameters(vec![work_area_parameter(&settings.work_area)])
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
    if sharing.camera {
        builder = builder.with_dvc_setup(crate::camera::attach);
    }
    if let Some(authorization) = &settings.entra {
        // Only RDS AAD. IronRDP requires TLS, checks the enrolled peer on every
        // connection, and rejects a server that negotiates any other mode.
        return builder
            .with_entra_auth(authorization.for_session(settings)?)
            .build()
            .context("invalid Entra connection settings");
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
    builder.build().context("invalid connection settings")
}

/// Routes client output to the sink, keeping the window model and the desktop pixels.
struct Router<S> {
    sink: S,
    model: WindowModel,
    full_desktop: bool,
    can_resize: Arc<AtomicBool>,
    desktop: Rect,
    /// Opaque BGRA for windows the server has not given their own surface.
    frame: Vec<[u8; 4]>,
    /// Windows painted from their own graphics pipeline surface.
    /// A subscription is valid only for the lifetime of a retained full paint.
    surfaced: BTreeMap<u32, Option<WindowScrollSubscription>>,
    /// The visible frame each window was last painted from the desktop at.
    painted: BTreeMap<u32, Rect>,
    scratch: Vec<u8>,
}

impl<S: Sink> Router<S> {
    fn new(desktop: Rect, full_desktop: bool, sink: S) -> Self {
        Self {
            sink,
            model: WindowModel::default(),
            full_desktop,
            can_resize: Arc::new(AtomicBool::new(full_desktop)),
            desktop,
            frame: Vec::new(),
            surfaced: BTreeMap::new(),
            painted: BTreeMap::new(),
            scratch: Vec::new(),
        }
    }

    fn apply_changes(&mut self, changes: Vec<Change>) {
        for change in changes {
            match change {
                Change::Upserted(id) => {
                    let Some(window) = self.model.get(id) else {
                        continue;
                    };
                    let visible = window.visible_frame(&self.desktop);
                    self.sink.window_upserted(window, visible);
                    self.paint_from_desktop_if_resized(id);
                }
                Change::Deleted(id) => {
                    self.surfaced.remove(&id);
                    self.painted.remove(&id);
                    self.sink.window_deleted(id);
                }
                Change::Active(id) => self.sink.active_window(id),
                Change::ZOrder(ids) => self.sink.z_order(&ids),
                Change::Icon {
                    window_id,
                    big,
                    icon,
                } => self.sink.window_icon(window_id, big, &icon),
            }
        }
    }

    /// Paints a window from the desktop when it first shows or its visible size changed.
    ///
    /// A window that only moved keeps its pixels: the server repaints the desktop where
    /// the window now is, and painting earlier would flash whatever was there before.
    fn paint_from_desktop_if_resized(&mut self, id: u32) {
        if self.surfaced.contains_key(&id) {
            return;
        }
        let Some(visible) = self
            .model
            .get(id)
            .and_then(|window| window.visible_frame(&self.desktop))
        else {
            self.painted.remove(&id);
            return;
        };
        let previous = self.painted.insert(id, visible);
        if previous.is_none_or(|previous| {
            (previous.width, previous.height) != (visible.width, visible.height)
        }) {
            self.paint_from_desktop(id, visible);
        }
    }

    /// Sends `area` of the desktop, in desktop pixels, as content of window `id`.
    fn paint_from_desktop(&mut self, id: u32, area: Rect) {
        let Some(window) = self.model.get(id) else {
            return;
        };
        let Some(area) = area.intersect(&self.desktop) else {
            return;
        };
        let frame_width = usize::try_from(self.desktop.width).unwrap_or(0);
        if self.frame.len() < frame_width * usize::try_from(self.desktop.height).unwrap_or(0) {
            return;
        }
        // INVARIANT: `area` lies inside the desktop, so its edges are not negative.
        let (left, top) = (
            usize::try_from(area.x).unwrap_or(0),
            usize::try_from(area.y).unwrap_or(0),
        );
        let (width, height) = (
            usize::try_from(area.width).unwrap_or(0),
            usize::try_from(area.height).unwrap_or(0),
        );
        let pixels = if width == frame_width || height == 1 {
            let start = top * frame_width + left;
            self.frame[start..start + width * height].as_flattened()
        } else {
            self.scratch.clear();
            self.scratch.reserve(width * height * 4);
            for row in top..top + height {
                let start = row * frame_width + left;
                self.scratch
                    .extend_from_slice(self.frame[start..start + width].as_flattened());
            }
            &self.scratch
        };
        let region = Rect {
            x: area.x - window.frame.x,
            y: area.y - window.frame.y,
            width: area.width,
            height: area.height,
        };
        self.sink.window_pixels(
            id,
            (window.frame.width, window.frame.height),
            region,
            pixels,
        );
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
            self.sink.window_pixels_owned(0, size, region, bgra);
            return;
        }
        let pixel_count = usize::from(width.get()) * usize::from(height.get());
        if (self.desktop.width, self.desktop.height) != size || self.frame.len() != pixel_count {
            self.desktop.width = size.0;
            self.desktop.height = size.1;
            self.frame = vec![[0, 0, 0, 255]; pixel_count];
        }
        let frame_width = usize::from(width.get());
        let (left, top) = (
            usize::try_from(region.x).unwrap_or(0),
            usize::try_from(region.y).unwrap_or(0),
        );
        let region_width = usize::try_from(region.width).unwrap_or(0);
        for (row, source) in buffer.chunks_exact(region_width.max(1)).enumerate() {
            let start = (top + row) * frame_width + left;
            let Some(target) = self.frame.get_mut(start..start + region_width) else {
                break;
            };
            // Convert 0x00RRGGBB once even if several windows overlap.
            for (dst, pixel) in target.iter_mut().zip(source) {
                *dst = (pixel | 0xFF00_0000).to_le_bytes();
            }
        }

        let targets: Vec<(u32, Rect)> = self
            .model
            .iter()
            .filter(|window| !self.surfaced.contains_key(&window.id))
            .filter_map(|window| {
                Some((
                    window.id,
                    window.visible_frame(&self.desktop)?.intersect(&region)?,
                ))
            })
            .collect();
        for (id, area) in targets {
            self.paint_from_desktop(id, area);
        }
    }

    // IronRDP often delivers a frame as thousands of adjacent ~64px tiles.
    // Join only touching tiles in delivery order, never across frames or a
    // gap: there are no pixels to fill that gap in a delta update.
    fn surface_updates(&mut self, mut updates: &mut [WindowUpdate]) {
        while let Some(first) = updates.first() {
            if !first.scroll_rows.is_empty() {
                if let Ok(id) = u32::try_from(first.window_id)
                    && let Some(Some(_)) = self.surfaced.get(&id)
                {
                    let r = &first.region;
                    self.sink.window_scroll(
                        id,
                        (u32::from(first.width), u32::from(first.height)),
                        Rect {
                            x: i32::from(r.left),
                            y: i32::from(r.top),
                            width: u32::from(r.right - r.left),
                            height: u32::from(r.bottom - r.top),
                        },
                        &first.scroll_rows,
                    );
                }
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
            let Ok(id) = u32::try_from(first.window_id) else {
                continue;
            };
            if self.model.get(id).is_none() {
                continue;
            }
            let subscription = self.surfaced.entry(id).or_default();
            self.painted.remove(&id);
            let region = Rect {
                x: i32::from(first.region.left),
                y: i32::from(first.region.top),
                width: u32::from(tiles[count - 1].region.right - first.region.left),
                height: u32::from(first.region.bottom - first.region.top),
            };
            let size = (u32::from(first.width), u32::from(first.height));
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
            premultiply_bgra(bgra);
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
                *subscription = tiles[0].track_scrolls();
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

/// IronRDP supplies straight RGBA. Core Graphics expects premultiplied BGRA.
fn premultiply_bgra(rgba: &mut [u8]) {
    // Most window content is opaque. Check alpha in cache-sized blocks so
    // translucent edges don't force a multiply on every pixel in a window.
    for block in rgba.as_chunks_mut::<4>().0.chunks_mut(4096) {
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

/// Follows the moves and resizes Windows leaves to the Mac.
#[derive(Default)]
///
/// Windows runs one move or resize at a time, and sends the window's size limits just
/// before it starts, so one of each is kept.
struct LocalMoves {
    /// The size limits the server last sent, for the move or resize that follows.
    limits: Option<MinMaxInfoPdu>,
    /// The window the Mac is moving or resizing.
    active: Option<u32>,
}

impl LocalMoves {
    fn apply(&mut self, pdu: &LocalMoveSizePdu, router: &mut Router<impl Sink>) {
        let sink = &mut router.sink;
        let id = pdu.window_id;
        if !pdu.is_start {
            if self.active == Some(id) {
                self.active = None;
                sink.move_size_ended(id);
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
        if let Some(previous) = self.active.replace(id).filter(|&previous| previous != id) {
            sink.move_size_ended(previous);
        }
        let limits = self.limits.as_ref().filter(|limits| limits.window_id == id);
        let margins = router.model.resize_margins.get(id);
        sink.move_size_started(id, MoveSize::new(pdu, limits, margins));
    }
}

async fn pump<S: Sink>(
    mut events: OutputEventReceiver,
    mut router: Router<S>,
    trust: Option<TrustGuard>,
) {
    // A refused certificate ends the session with its fingerprint, so the app can ask
    // whether to trust it.
    let failed = |router: &mut Router<S>, message: &str| match trust
        .as_ref()
        .and_then(TrustGuard::refused)
    {
        Some(fingerprint) => router
            .sink
            .state(SessionState::CertificateRefused, &fingerprint),
        None => router.sink.state(SessionState::Failed, message),
    };
    let mut local_moves = LocalMoves::default();
    let mut resize_fallback_seen = false;
    while let Some(event) = events.recv().await {
        match event {
            RdpOutputEvent::Connected | RdpOutputEvent::AutoReconnected => {
                info!("Session connected");
                if let Some(trust) = &trust {
                    router.sink.server_trusted(&trust.connected());
                }
                router.sink.state(SessionState::Connected, "");
            }
            RdpOutputEvent::DisplayResizeFallback(reason) => {
                // IronRDP reconnects at the requested size. Allow a later resize
                // after one slow reactivation, but don't keep forcing sign-ins
                // if the channel is unavailable or a second layout times out.
                let retry = !resize_fallback_seen
                    && reason == DisplayResizeFallbackReason::ReactivationTimedOut;
                resize_fallback_seen = true;
                router.can_resize.store(retry, Ordering::Relaxed);
                warn!(?reason, retry, "Desktop resize requires a new connection");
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
                info!(
                    attempt,
                    maximum_attempts, "Session interrupted; reconnecting"
                );
                // Retrying cannot get past a refused certificate.
                if trust.as_ref().and_then(TrustGuard::refused).is_some() {
                    let _ = response.send(AutoReconnectDecision::Stop);
                    continue;
                }
                if attempt == 1 {
                    local_moves = LocalMoves::default();
                    let changes = router.model.clear();
                    router.apply_changes(changes);
                    router.frame.clear();
                    router.sink.active_window(None);
                    router.sink.z_order(&[]);
                    router.sink.cursor(Cursor::Default);
                    router.sink.text_input_area(None);
                }
                router.sink.state(
                    SessionState::Reconnecting,
                    &format!("attempt {attempt} of {maximum_attempts}"),
                );
                let _ = response.send(AutoReconnectDecision::Continue);
            }
            RdpOutputEvent::ConnectionFailure(error) => {
                let message = format!("{}", error.report());
                warn!(%message, "Connection failed");
                let changes = router.model.clear();
                router.apply_changes(changes);
                failed(&mut router, &message);
            }
            RdpOutputEvent::Terminated(result) => {
                let signed_out = result
                    .as_ref()
                    .is_ok_and(|reason| is_sign_out(reason, &router));
                let changes = router.model.clear();
                router.apply_changes(changes);
                match result {
                    Ok(reason) if signed_out => {
                        router
                            .sink
                            .state(SessionState::SignedOut, &reason.to_string());
                    }
                    Ok(reason) => router.sink.state(SessionState::Ended, &reason.to_string()),
                    Err(error) => failed(&mut router, &format!("{}", error.report())),
                }
            }
            RdpOutputEvent::WindowingOrders(orders) if !router.full_desktop => {
                tracing::trace!(?orders, "Windowing orders");
                let changes = router.model.apply(orders);
                router.apply_changes(changes);
            }
            RdpOutputEvent::WindowSurfaceUpdates(mut updates) if !router.full_desktop => {
                router.surface_updates(&mut updates)
            }
            RdpOutputEvent::DesktopSize(_) if router.full_desktop => router.sink.desktop_reset(),
            RdpOutputEvent::DesktopUpdate(update) => {
                let (buffer, width, height, region) = update.into_parts();
                let region = Rect {
                    x: i32::from(region.left),
                    y: i32::from(region.top),
                    width: u32::from(region.right - region.left) + 1,
                    height: u32::from(region.bottom - region.top) + 1,
                };
                router.desktop_update(&buffer, width, height, region);
            }
            RdpOutputEvent::TextInputArea(area) => {
                router.sink.text_input_area(area.map(|area| Rect {
                    x: area.x,
                    y: area.y,
                    width: area.width,
                    height: area.height,
                }))
            }
            RdpOutputEvent::PointerDefault => router.sink.cursor(Cursor::Default),
            RdpOutputEvent::PointerHidden => router.sink.cursor(Cursor::Hidden),
            RdpOutputEvent::PointerBitmap(pointer) => router.sink.cursor(Cursor::Bitmap {
                width: pointer.width,
                height: pointer.height,
                hotspot_x: pointer.hotspot_x,
                hotspot_y: pointer.hotspot_y,
                rgba: &pointer.bitmap_data,
            }),
            RdpOutputEvent::RailExecuteResult(result) => {
                let ok = result.result == ExecuteResult::Ok;
                let detail = if ok {
                    String::new()
                } else {
                    format!("{:?}", result.result)
                };
                router.sink.launch_result(&result.executable, ok, &detail);
            }
            RdpOutputEvent::RailExecuteFailed {
                executable, reason, ..
            } => {
                router
                    .sink
                    .launch_result(&executable, false, &format!("{reason:?}"));
            }
            RdpOutputEvent::RailApplicationId {
                window_id,
                application_id,
                ..
            } => router.sink.application_id(window_id, &application_id),
            RdpOutputEvent::RailControl(RailControlEvent::ZOrderSync(sync)) => {
                debug!(?sync, "Server z-order marker");
            }
            RdpOutputEvent::RailControl(RailControlEvent::Cloak(cloak)) => {
                debug!(?cloak, "Window cloak");
                if let Some(change) = router.model.set_cloaked(cloak.window_id, cloak.cloaked) {
                    router.apply_changes(vec![change]);
                }
            }
            RdpOutputEvent::RailControl(RailControlEvent::MinMaxInfo(info)) => {
                local_moves.limits = Some(info);
            }
            RdpOutputEvent::RailControl(RailControlEvent::LocalMoveSize(pdu)) => {
                debug!(?pdu, "Local move or resize");
                local_moves.apply(&pdu, &mut router);
            }
            RdpOutputEvent::LogonError(errors) => debug!(?errors, "Server logon notification"),
            other => debug!(event = ?core::mem::discriminant(&other), "Unhandled session event"),
        }
    }
}

#[cfg(test)]
mod tests {
    mod scrolls;

    use ironrdp::pdu::geometry::ExclusiveRectangle;
    use ironrdp::pdu::window::{
        WindowOrder, WindowOrderBody, WindowPoint, WindowSize, WindowState, WindowingOrder,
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
            full_desktop: false,
            desktop_width: 1600,
            desktop_height: 1000,
            scale_percent: 200,
            work_area: rect(0, 0, 1600, 1000),
            command_key: CommandKey::Control,
            clipboard: ClipboardMode::Text,
            audio: true,
            video: false,
            sharing: Sharing::default(),
            keyboard_layout: 0x0407,
            insecure: false,
            server_trust: ServerTrust::FirstUse,
        };
        let trust = TrustGuard::new(ServerTrust::FirstUse);
        let config = build_config(&settings, &trust).unwrap();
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
        settings.full_desktop = true;
        let desktop = build_config(&settings, &trust).unwrap();
        assert!(!desktop.connector().remote_application_mode);
        assert!(desktop.channels().sound);
        assert!(desktop.connector().alternate_shell.is_empty());
        settings.full_desktop = false;
        settings.audio = false;
        let config = build_config(&settings, &trust).unwrap();
        assert!(!config.channels().rdpdr.enabled);
        assert!(matches!(config.channels().clipboard, ClipboardType::Enable));
        settings.sharing.microphone = true;
        let capture = build_config(&settings, &trust).unwrap();
        assert!(capture.channels().audio_capture && capture.channels().rdpdr.enabled);
        assert!(!capture.channels().sound);
        assert!(settings.sharing().backend().unwrap().is_none());

        settings.sharing.camera = true;
        settings.sharing.printer = true;
        settings.insecure = true;
        let mock = build_config(&settings, &trust).unwrap();
        assert!(!mock.channels().audio_capture && !mock.channels().rdpdr.enabled);
        assert!(!mock.channels().rdpdr.printers && !settings.sharing().camera);
        assert!(settings.sharing().backend().unwrap().is_none());
        settings.insecure = false;
        settings.sharing = Sharing::default();
        settings.clipboard = ClipboardMode::Off;
        let config = build_config(&settings, &trust).unwrap();
        assert!(!config.channels().sound);
        assert!(!config.channels().audio_capture);
        assert!(matches!(
            config.channels().clipboard,
            ClipboardType::Disable
        ));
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
                assert_eq!(drive.name(), "Mac");
            }
        }
    }

    #[derive(Debug, PartialEq, Eq)]
    enum Seen {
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
        fn launch_result(&mut self, _: &str, _: bool, _: &str) {}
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
            pump(rx, router, None).await;
            assert_eq!(can_resize.load(Ordering::Relaxed), should_retry);
        }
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
        assert!(router.frame.is_empty());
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
        let mut rgba = [10, 20, 30, 255].repeat(4096 * 3 + 1);
        let mut expected = [30, 20, 10, 255].repeat(4096 * 3 + 1);
        for index in [4096 * 2 - 1, 4096 * 2] {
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

        for (width, height) in [(1600, 1000), (2880, 1800), (3840, 2160)] {
            let mut rgba = [12_u8, 24, 36, 255].repeat(width * height);
            let mut samples = Vec::new();
            for _ in 0..31 {
                let start = Instant::now();
                premultiply_bgra(black_box(&mut rgba));
                samples.push(start.elapsed());
            }
            samples.sort();
            eprintln!(
                "{width}x{height} RGBA to premultiplied BGRA, median {:?}",
                samples[15]
            );
            assert_eq!(rgba[..4], [36, 24, 12, 255]);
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
        let mut moves = LocalMoves::default();
        let (mut router, sink) = router();

        // Without size limits, any size goes.
        moves.apply(&pdu(MoveSizeType::Move, true), &mut router);
        moves.apply(&pdu(MoveSizeType::Move, false), &mut router);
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
        moves.limits = Some(MinMaxInfoPdu {
            window_id: 7,
            values: [2586, 1562, 0, 0, 664, 404, 2590, 1630],
        });
        moves.apply(&pdu(MoveSizeType::BottomRight, true), &mut router);
        moves.apply(&pdu(MoveSizeType::BottomRight, false), &mut router);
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
        moves.apply(&pdu(MoveSizeType::Move, true), &mut router);
        moves.apply(&other, &mut router);
        moves.apply(&pdu(MoveSizeType::Move, false), &mut router);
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
        moves.apply(&other_end, &mut router);
        assert_eq!(sink.take(), [Seen::MoveSizeEnded(8)]);

        // Windows itself moves a window with the keyboard, and the Mac hears of neither end.
        moves.apply(&pdu(MoveSizeType::KeyMove, true), &mut router);
        moves.apply(&pdu(MoveSizeType::KeyMove, false), &mut router);
        moves.apply(&pdu(MoveSizeType::KeySize, true), &mut router);
        moves.apply(&pdu(MoveSizeType::KeySize, false), &mut router);
        assert_eq!(sink.take(), []);
    }
}
