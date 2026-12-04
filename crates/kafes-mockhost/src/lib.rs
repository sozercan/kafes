//! A fake Windows host: an RDP server that speaks RemoteApp and serves toy windows.
//!
//! It exists so Kafes can be developed and tested without a Windows machine. Each program
//! the client starts opens a window that can be dragged by its title bar, closed with its
//! red box, recolored with a click, and counts key presses. A right click opens a small
//! owned popup, like a context menu. Nothing here is secure: it accepts any login.

use core::num::{NonZeroU16, NonZeroUsize};
use std::sync::{Arc, Mutex};

use anyhow::Context as _;
use ironrdp_acceptor::RemoteAppCapabilities;
use ironrdp_core::{decode, impl_as_any};
use ironrdp_pdu::gcc::ChannelName;
use ironrdp_pdu::geometry::ExclusiveRectangle;
use ironrdp_pdu::rdp::capability_sets::{Rail, RailSupportLevel, WindowList, WindowSupportLevel};
use ironrdp_pdu::window::{
    DesktopOrder, MonitoredDesktop, ShowState, WindowOrder, WindowOrderBody, WindowPoint,
    WindowSize, WindowState, WindowStyle, WindowingOrder,
};
use ironrdp_pdu::{PduResult, decode_err};
use ironrdp_rail::pdu::{
    ExecuteResult, ExecuteResultPdu, GetApplicationIdResponsePdu, HandshakePdu, RailPdu,
    SystemCommand,
};
use ironrdp_server::{
    BitmapUpdate, DesktopSize, DisplayContext, DisplayUpdate, KeyboardEvent, MouseButton,
    MouseEvent, PixelFormat, RdpServer, RdpServerDisplay, RdpServerDisplayUpdates,
    RdpServerInputHandler, ServerEvent, ServerResult, StaticChannelFactory, WindowingOrders,
};
use ironrdp_svc::{SvcMessage, SvcProcessor, SvcServerProcessor};
use tokio::sync::mpsc;
use tracing::{debug, info};

const TITLE_BAR_HEIGHT: i32 = 28;
const CLOSE_BOX_SIZE: i32 = 28;
const POPUP_SIZE: (u32, u32) = (180, 120);
const MIN_SIZE: (u32, u32) = (200, 120);
const BACKGROUND: u32 = 0x0020_2428;
const ACTIVE_TITLE_BAR: u32 = 0x0026_62D9;
const CLOSE_BOX: u32 = 0x00D9_3025;
const KEY_SQUARE: u32 = 0x0033_3A45;
const BODY_COLORS: [u32; 4] = [0x00F4_F1EA, 0x00DC_EBF7, 0x00E3_F4DC, 0x00F7_E3DC];

const WS_POPUP: u32 = 0x8000_0000;
const WS_VISIBLE: u32 = 0x1000_0000;
const WS_CAPTION: u32 = 0x00C0_0000;
const WS_SYSMENU: u32 = 0x0008_0000;
const WS_EX_TOOLWINDOW: u32 = 0x0000_0080;
const WS_EX_TOPMOST: u32 = 0x0000_0008;
const WS_EX_NOACTIVATE: u32 = 0x0800_0000;

#[derive(Debug, Clone, PartialEq, Eq)]
struct MockWindow {
    id: u32,
    owner: Option<u32>,
    x: i32,
    y: i32,
    width: u32,
    height: u32,
    title: String,
    color: usize,
    key_presses: u32,
    minimized: bool,
}

impl MockWindow {
    fn is_popup(&self) -> bool {
        self.owner.is_some()
    }

    fn contains(&self, x: i32, y: i32) -> bool {
        !self.minimized
            && (self.x..self.x + self.width as i32).contains(&x)
            && (self.y..self.y + self.height as i32).contains(&y)
    }

    fn rect(&self) -> (i32, i32, u32, u32) {
        (self.x, self.y, self.width, self.height)
    }
}

/// What a click on a window hit.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Hit {
    CloseBox,
    TitleBar,
    Body,
    Popup,
}

fn hit_test(window: &MockWindow, x: i32, y: i32) -> Hit {
    if window.is_popup() {
        Hit::Popup
    } else if y - window.y < TITLE_BAR_HEIGHT {
        if window.x + window.width as i32 - CLOSE_BOX_SIZE <= x {
            Hit::CloseBox
        } else {
            Hit::TitleBar
        }
    } else {
        Hit::Body
    }
}

/// The toy window system. Windows are kept bottom to top.
struct Desk {
    size: (u16, u16),
    windows: Vec<MockWindow>,
    next_id: u32,
    active: Option<u32>,
    /// The window being dragged and where the pointer grabbed it.
    drag: Option<(u32, i32, i32)>,
    display: Option<mpsc::UnboundedSender<DisplayUpdate>>,
    events: mpsc::UnboundedSender<ServerEvent>,
}

impl Desk {
    fn window(&mut self, id: u32) -> Option<&mut MockWindow> {
        self.windows.iter_mut().find(|window| window.id == id)
    }

    fn send_orders(&self, orders: Vec<WindowingOrder>) {
        let (request, completion) = WindowingOrders::new(orders);
        let _ = self.events.send(ServerEvent::WindowingOrders(request));
        // The server cancels a batch whose completion receiver is gone, so keep it until
        // the batch is written. A failed write ends the connection anyway.
        tokio::spawn(async move {
            let _ = completion.await;
        });
    }

    fn state_order(&self, window: &MockWindow, is_new: bool) -> WindowingOrder {
        let (style, extended_style) = if window.is_popup() {
            (
                WS_POPUP | WS_VISIBLE,
                WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE,
            )
        } else {
            (WS_CAPTION | WS_SYSMENU | WS_VISIBLE, 0)
        };
        let size = WindowSize {
            width: window.width,
            height: window.height,
        };
        let whole = ExclusiveRectangle {
            left: 0,
            top: 0,
            right: window.width as u16,
            bottom: window.height as u16,
        };
        WindowingOrder::Window(WindowOrder {
            window_id: window.id,
            is_new,
            body: WindowOrderBody::State(Box::new(WindowState {
                owner_window_id: Some(window.owner.unwrap_or(0)),
                style: Some(WindowStyle {
                    style,
                    extended_style,
                }),
                show_state: Some(if window.minimized {
                    ShowState::Minimized
                } else {
                    ShowState::Show
                }),
                title: Some(window.title.clone()),
                client_offset: Some(WindowPoint {
                    x: window.x,
                    y: window.y,
                }),
                client_area_size: Some(size),
                window_offset: Some(WindowPoint {
                    x: window.x,
                    y: window.y,
                }),
                client_delta: Some(WindowPoint { x: 0, y: 0 }),
                window_size: Some(size),
                window_rects: Some(vec![whole.clone()]),
                visible_offset: Some(WindowPoint {
                    x: window.x,
                    y: window.y,
                }),
                visibility_rects: Some(vec![whole]),
                ..WindowState::default()
            })),
        })
    }

    fn stacking_order(&self) -> WindowingOrder {
        WindowingOrder::Desktop(DesktopOrder::ActivelyMonitored(MonitoredDesktop {
            hooked: false,
            arc_began: false,
            arc_completed: false,
            active_window_id: Some(self.active.unwrap_or(MonitoredDesktop::NO_ACTIVE_WINDOW)),
            z_order: Some(self.windows.iter().rev().map(|window| window.id).collect()),
        }))
    }

    fn open(&mut self, title: String, owner: Option<u32>, at: Option<(i32, i32)>) -> u32 {
        let id = self.next_id;
        self.next_id += 1;
        let cascade = 40
            * (self
                .windows
                .iter()
                .filter(|window| !window.is_popup())
                .count() as i32
                % 8);
        let (x, y) = at.unwrap_or((120 + cascade, 120 + cascade));
        let (width, height) = if owner.is_some() {
            POPUP_SIZE
        } else {
            (640, 420)
        };
        let window = MockWindow {
            id,
            owner,
            x,
            y,
            width,
            height,
            title,
            color: self.windows.len() % BODY_COLORS.len(),
            key_presses: 0,
            minimized: false,
        };
        if owner.is_none() {
            self.active = Some(id);
        }
        self.windows.push(window.clone());
        self.send_orders(vec![self.state_order(&window, true), self.stacking_order()]);
        self.repaint(window.rect());
        info!(id, title = %window.title, "Opened a window");
        id
    }

    fn close(&mut self, id: u32) {
        let closing: Vec<MockWindow> = self
            .windows
            .iter()
            .filter(|window| window.id == id || window.owner == Some(id))
            .cloned()
            .collect();
        if closing.is_empty() {
            return;
        }
        self.windows
            .retain(|window| window.id != id && window.owner != Some(id));
        if self.active == Some(id) {
            self.active = self
                .windows
                .iter()
                .rev()
                .find(|window| !window.is_popup())
                .map(|window| window.id);
        }
        let mut orders: Vec<WindowingOrder> = closing
            .iter()
            .map(|window| {
                WindowingOrder::Window(WindowOrder {
                    window_id: window.id,
                    is_new: false,
                    body: WindowOrderBody::Deleted,
                })
            })
            .collect();
        orders.push(self.stacking_order());
        self.send_orders(orders);
        for window in closing {
            self.repaint(window.rect());
        }
        info!(id, "Closed a window");
    }

    fn close_popups(&mut self) {
        let popups: Vec<u32> = self
            .windows
            .iter()
            .filter(|window| window.is_popup())
            .map(|window| window.id)
            .collect();
        for id in popups {
            self.close(id);
        }
    }

    /// The program that owns a window, like Windows' application ID: the launched name,
    /// shared by a window and the popups it owns.
    fn application_id(&self, id: u32) -> Option<String> {
        let mut window = self.windows.iter().find(|window| window.id == id)?;
        while let Some(owner) = window.owner {
            window = self.windows.iter().find(|window| window.id == owner)?;
        }
        Some(
            window
                .title
                .split(" (")
                .next()
                .unwrap_or(&window.title)
                .to_owned(),
        )
    }

    fn activate(&mut self, id: u32) {
        let Some(index) = self.windows.iter().position(|window| window.id == id) else {
            return;
        };
        if self.active == Some(id) && index + 1 == self.windows.len() {
            return;
        }
        let window = self.windows.remove(index);
        let rect = window.rect();
        self.windows.push(window);
        let previous = self.active.replace(id);
        self.send_orders(vec![self.stacking_order()]);
        self.repaint(rect);
        if let Some(rect) =
            previous.and_then(|previous| self.window(previous).map(|window| window.rect()))
        {
            self.repaint(rect);
        }
    }

    fn move_to(&mut self, id: u32, x: i32, y: i32) {
        let Some(window) = self.window(id) else {
            return;
        };
        if (window.x, window.y) == (x, y) {
            return;
        }
        let before = window.rect();
        window.x = x;
        window.y = y;
        let window = window.clone();
        self.send_orders(vec![self.state_order(&window, false)]);
        self.repaint(before);
        self.repaint(window.rect());
    }

    fn set_frame(&mut self, id: u32, (x, y, width, height): (i32, i32, u32, u32)) {
        let Some(window) = self.window(id) else {
            return;
        };
        let before = window.rect();
        (window.x, window.y) = (x, y);
        // Like Windows, the host has the last word on the size.
        (window.width, window.height) = (width.max(MIN_SIZE.0), height.max(MIN_SIZE.1));
        let window = window.clone();
        self.send_orders(vec![self.state_order(&window, false)]);
        self.repaint(before);
        self.repaint(window.rect());
    }

    fn set_minimized(&mut self, id: u32, minimized: bool) {
        let Some(window) = self.window(id) else {
            return;
        };
        window.minimized = minimized;
        let window = window.clone();
        self.send_orders(vec![self.state_order(&window, false)]);
        self.repaint(window.rect());
    }

    fn maximize(&mut self, id: u32) {
        let size = self.size;
        let Some(window) = self.window(id) else {
            return;
        };
        let before = window.rect();
        (window.x, window.y) = (0, 0);
        (window.width, window.height) = (u32::from(size.0), u32::from(size.1));
        let window = window.clone();
        self.send_orders(vec![self.state_order(&window, false)]);
        self.repaint(before);
        self.repaint(window.rect());
    }

    fn pointer_pressed(&mut self, x: i32, y: i32, button: MouseButton) {
        let Some(window) = self
            .windows
            .iter()
            .rev()
            .find(|window| window.contains(x, y))
            .cloned()
        else {
            self.close_popups();
            return;
        };
        match (hit_test(&window, x, y), button) {
            (Hit::Popup, _) => self.close(window.id),
            (Hit::CloseBox, MouseButton::Left) => self.close(window.id),
            (Hit::TitleBar, MouseButton::Left) => {
                self.close_popups();
                self.activate(window.id);
                self.drag = Some((window.id, x - window.x, y - window.y));
            }
            (Hit::Body, MouseButton::Right) => {
                self.close_popups();
                self.activate(window.id);
                self.open("Popup".to_owned(), Some(window.id), Some((x, y)));
            }
            (Hit::Body, MouseButton::Left) => {
                self.close_popups();
                self.activate(window.id);
                if let Some(window) = self.window(window.id) {
                    window.color = (window.color + 1) % BODY_COLORS.len();
                    let rect = window.rect();
                    self.repaint(rect);
                }
            }
            _ => {}
        }
    }

    fn pointer_moved(&mut self, x: i32, y: i32) {
        if let Some((id, grab_x, grab_y)) = self.drag {
            self.move_to(id, x - grab_x, y - grab_y);
        }
    }

    fn key_pressed(&mut self) {
        let Some(window) = self.active.and_then(|id| self.window(id)) else {
            return;
        };
        window.key_presses += 1;
        let rect = window.rect();
        self.repaint(rect);
    }

    /// Draws the desktop and sends the part inside `dirty`.
    fn repaint(&self, (x, y, width, height): (i32, i32, u32, u32)) {
        let Some(display) = &self.display else {
            return;
        };
        let (desk_width, desk_height) = (i32::from(self.size.0), i32::from(self.size.1));
        let left = x.clamp(0, desk_width);
        let top = y.clamp(0, desk_height);
        let right = (x + width as i32).clamp(0, desk_width);
        let bottom = (y + height as i32).clamp(0, desk_height);
        let (Some(update_width), Some(update_height)) = (
            NonZeroU16::new((right - left) as u16),
            NonZeroU16::new((bottom - top) as u16),
        ) else {
            return;
        };

        let stride = usize::from(update_width.get()) * 4;
        let mut data = Vec::with_capacity(stride * usize::from(update_height.get()));
        for row in top..bottom {
            for column in left..right {
                data.extend_from_slice(&self.pixel(column, row).to_le_bytes());
            }
        }
        let _ = display.send(DisplayUpdate::Bitmap(BitmapUpdate {
            x: left as u16,
            y: top as u16,
            width: update_width,
            height: update_height,
            format: PixelFormat::BgrX32,
            data: data.into(),
            stride: NonZeroUsize::new(stride).expect("the update is not empty"),
        }));
    }

    /// The color of one desktop pixel, `0x00RRGGBB`: the topmost window there, or the background.
    fn pixel(&self, x: i32, y: i32) -> u32 {
        let Some(window) = self
            .windows
            .iter()
            .rev()
            .find(|window| window.contains(x, y))
        else {
            return BACKGROUND;
        };
        let (local_x, local_y) = (x - window.x, y - window.y);
        let on_edge = local_x == 0
            || local_y == 0
            || local_x == window.width as i32 - 1
            || local_y == window.height as i32 - 1;
        if on_edge {
            return 0x0040_4040;
        }
        if window.is_popup() {
            // Three "menu items".
            return if local_y % 40 == 39 {
                0x00C8_C8C8
            } else {
                0x00FA_FAFA
            };
        }
        if local_y < TITLE_BAR_HEIGHT {
            if window.width as i32 - CLOSE_BOX_SIZE <= local_x {
                return CLOSE_BOX;
            }
            return if self.active == Some(window.id) {
                ACTIVE_TITLE_BAR
            } else {
                0x008A_8F98
            };
        }
        // One dark square per key press, wrapping at the window edge.
        let (cell_x, cell_y) = ((local_x - 12) / 16, (local_y - TITLE_BAR_HEIGHT - 12) / 16);
        let columns = ((window.width as i32 - 24) / 16).max(1);
        let in_square = local_x >= 12
            && local_y >= TITLE_BAR_HEIGHT + 12
            && cell_x < columns
            && (local_x - 12) % 16 < 12
            && (local_y - TITLE_BAR_HEIGHT - 12) % 16 < 12;
        if in_square && ((cell_y * columns + cell_x) as u32) < window.key_presses {
            return KEY_SQUARE;
        }
        BODY_COLORS[window.color]
    }
}

type SharedDesk = Arc<Mutex<Desk>>;

struct Input(SharedDesk);

impl RdpServerInputHandler for Input {
    fn keyboard(&mut self, event: KeyboardEvent) {
        if matches!(
            event,
            KeyboardEvent::Pressed { .. } | KeyboardEvent::UnicodePressed(_)
        ) {
            debug!(?event, "Key pressed");
            self.0.lock().expect("desk lock").key_pressed();
        }
    }

    fn mouse(&mut self, event: MouseEvent) {
        let mut desk = self.0.lock().expect("desk lock");
        match event {
            MouseEvent::Move { x, y } => desk.pointer_moved(i32::from(x), i32::from(y)),
            MouseEvent::Button {
                x,
                y,
                button,
                pressed: true,
            } => desk.pointer_pressed(i32::from(x), i32::from(y), button),
            MouseEvent::Button {
                button: MouseButton::Left,
                pressed: false,
                ..
            } => desk.drag = None,
            _ => {}
        }
    }
}

struct Display(SharedDesk);

#[async_trait::async_trait]
impl RdpServerDisplay for Display {
    async fn size(&mut self) -> DesktopSize {
        let (width, height) = self.0.lock().expect("desk lock").size;
        DesktopSize { width, height }
    }

    async fn request_initial_size(&mut self, client_size: DesktopSize) -> DesktopSize {
        self.0.lock().expect("desk lock").size = (client_size.width, client_size.height);
        client_size
    }

    async fn updates(
        &mut self,
        _: DisplayContext,
    ) -> ServerResult<Box<dyn RdpServerDisplayUpdates>> {
        // A new connection starts with an empty desktop.
        let (sender, receiver) = mpsc::unbounded_channel();
        let mut desk = self.0.lock().expect("desk lock");
        desk.windows.clear();
        desk.active = None;
        desk.drag = None;
        desk.display = Some(sender);
        Ok(Box::new(Updates(receiver)))
    }
}

struct Updates(mpsc::UnboundedReceiver<DisplayUpdate>);

#[async_trait::async_trait]
impl RdpServerDisplayUpdates for Updates {
    async fn next_update(&mut self) -> ServerResult<Option<DisplayUpdate>> {
        Ok(self.0.recv().await)
    }
}

/// The server side of the RemoteApp static channel.
struct RailChannel(SharedDesk);

impl core::fmt::Debug for RailChannel {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("RailChannel")
    }
}

impl_as_any!(RailChannel);

impl SvcProcessor for RailChannel {
    fn channel_name(&self) -> ChannelName {
        ChannelName::from_static(b"rail\0\0\0\0")
    }

    fn start(&mut self) -> PduResult<Vec<SvcMessage>> {
        Ok(vec![SvcMessage::from(RailPdu::Handshake(HandshakePdu {
            build_number: 22621,
        }))])
    }

    fn process(&mut self, payload: &[u8]) -> PduResult<Vec<SvcMessage>> {
        let pdu = decode::<RailPdu>(payload).map_err(|error| decode_err!(error))?;
        let mut desk = self.0.lock().expect("desk lock");
        match pdu {
            RailPdu::Handshake(_) => {
                // Like Windows: announce the monitored desktop, then that its window list is complete.
                let desktop = |arc_began, arc_completed| {
                    WindowingOrder::Desktop(DesktopOrder::ActivelyMonitored(MonitoredDesktop {
                        hooked: true,
                        arc_began,
                        arc_completed,
                        active_window_id: None,
                        z_order: None,
                    }))
                };
                desk.send_orders(vec![desktop(true, false), desktop(false, true)]);
            }
            RailPdu::Execute(execute) => {
                info!(program = %execute.executable, arguments = %execute.arguments, "Launch requested");
                let name = execute
                    .executable
                    .rsplit(['\\', '/', '|'])
                    .next()
                    .unwrap_or(&execute.executable)
                    .to_owned();
                desk.open(format!("{name} (Kafes mock host)"), None, None);
                return Ok(vec![SvcMessage::from(RailPdu::ExecuteResult(
                    ExecuteResultPdu {
                        flags: execute.flags,
                        result: ExecuteResult::Ok,
                        raw_result: 0,
                        executable: execute.executable,
                    },
                ))]);
            }
            RailPdu::GetApplicationIdRequest(request) => {
                if let Some(application_id) = desk.application_id(request.window_id) {
                    return Ok(vec![SvcMessage::from(RailPdu::GetApplicationIdResponse(
                        GetApplicationIdResponsePdu {
                            window_id: request.window_id,
                            application_id,
                        },
                    ))]);
                }
            }
            RailPdu::Activate(activate) if activate.enabled => desk.activate(activate.window_id),
            RailPdu::WindowMove(moved) => {
                let rectangle = moved.rectangle;
                let width = u32::try_from(i32::from(rectangle.right) - i32::from(rectangle.left))
                    .unwrap_or(0);
                let height = u32::try_from(i32::from(rectangle.bottom) - i32::from(rectangle.top))
                    .unwrap_or(0);
                desk.set_frame(
                    moved.window_id,
                    (
                        i32::from(rectangle.left),
                        i32::from(rectangle.top),
                        width,
                        height,
                    ),
                );
            }
            RailPdu::SystemCommand(command) => match command.command {
                SystemCommand::Close => desk.close(command.window_id),
                SystemCommand::Minimize => desk.set_minimized(command.window_id, true),
                SystemCommand::Restore => desk.set_minimized(command.window_id, false),
                SystemCommand::Maximize => desk.maximize(command.window_id),
                _ => {}
            },
            other => debug!(?other, "Ignored a RemoteApp message"),
        }
        Ok(Vec::new())
    }
}

impl SvcServerProcessor for RailChannel {}

struct RailFactory(SharedDesk);

impl StaticChannelFactory for RailFactory {
    fn attach(&self, acceptor: &mut ironrdp_acceptor::Acceptor) {
        acceptor.attach_static_channel(RailChannel(Arc::clone(&self.0)));
    }
}

fn tls_acceptor() -> anyhow::Result<tokio_rustls::TlsAcceptor> {
    use tokio_rustls::rustls::pki_types::{PrivateKeyDer, PrivatePkcs8KeyDer};

    let certified = rcgen::generate_simple_self_signed(vec!["localhost".to_owned()])
        .context("generate certificate")?;
    let key = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(
        certified.signing_key.serialize_der(),
    ));
    let config = tokio_rustls::rustls::ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(vec![certified.cert.der().clone()], key)
        .context("TLS configuration")?;
    Ok(tokio_rustls::TlsAcceptor::from(Arc::new(config)))
}

/// Builds the mock host listening on `127.0.0.1:port`; port 0 picks a free one.
pub fn build(port: u16) -> anyhow::Result<RdpServer> {
    // The desk needs the server's event sender, which exists only once the server is built.
    let (placeholder, _) = mpsc::unbounded_channel();
    let desk: SharedDesk = Arc::new(Mutex::new(Desk {
        size: (1280, 720),
        windows: Vec::new(),
        next_id: 0x1_0000,
        active: None,
        drag: None,
        display: None,
        events: placeholder,
    }));

    let server = RdpServer::builder()
        .with_addr(([127, 0, 0, 1], port))
        .with_tls(tls_acceptor()?)
        .with_input_handler(Input(Arc::clone(&desk)))
        .with_display_handler(Display(Arc::clone(&desk)))
        .with_remote_app(Some(RemoteAppCapabilities {
            rail: Rail {
                support_level: RailSupportLevel::SUPPORTED,
            },
            window_list: WindowList {
                support_level: WindowSupportLevel::SupportedEx,
                num_icon_caches: 0,
                num_icon_cache_entries: 0,
            },
        }))
        .with_static_channel_factory(Box::new(RailFactory(Arc::clone(&desk))))
        .with_honor_client_desktop_size(Some(DesktopSize {
            width: 8192,
            height: 8192,
        }))
        .build();
    desk.lock().expect("desk lock").events = server.event_sender().clone();
    Ok(server)
}

/// Layout constants tests use to aim at parts of a mock window.
pub mod layout {
    pub const MIN_SIZE: (u32, u32) = super::MIN_SIZE;
    pub const TITLE_BAR_HEIGHT: i32 = super::TITLE_BAR_HEIGHT;
    pub const CLOSE_BOX_SIZE: i32 = super::CLOSE_BOX_SIZE;
    /// `0x00RRGGBB` colors of the title bar of the active window and of the close box.
    pub const ACTIVE_TITLE_BAR: u32 = super::ACTIVE_TITLE_BAR;
    pub const CLOSE_BOX: u32 = super::CLOSE_BOX;
    pub const KEY_SQUARE: u32 = super::KEY_SQUARE;
}
