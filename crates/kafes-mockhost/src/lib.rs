//! A fake Windows host: an RDP server that speaks RemoteApp and serves toy windows.
//!
//! It exists so Kafes can be developed and tested without a Windows machine. Each program
//! the client starts opens a window that can be dragged by its title bar, closed with its
//! red box, recolored with a click, and counts key presses. A right click opens a small
//! owned popup, like a context menu. `tray.exe` puts an icon in the notification area
//! instead, whose tooltip names the last event it got. `snapbar.exe` draws the bar that
//! Windows 11 shows while a window is dragged. Only the window of `explorer.exe` says that it
//! can be resized. A client that listens to the helper on the PC gets a notification, and
//! another one goes away. Nothing here is secure: it accepts any login.

mod graphics;

use core::num::{NonZeroU16, NonZeroUsize};
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::Context as _;
use ironrdp_acceptor::RemoteAppCapabilities;
use ironrdp_core::{Encode, EncodeResult, WriteCursor, decode, ensure_size, impl_as_any};
use ironrdp_displaycontrol::pdu::DisplayControlMonitorLayout;
use ironrdp_dvc::{DrdynvcServer, DvcEncode, DvcMessage, DvcProcessor, DvcServerProcessor};
use ironrdp_pdu::gcc::ChannelName;
use ironrdp_pdu::geometry::{ExclusiveRectangle, Rectangle as _};
use ironrdp_pdu::rdp::capability_sets::{Rail, RailSupportLevel, WindowList, WindowSupportLevel};
use ironrdp_pdu::window::{
    DesktopOrder, IconInfo, IconSource, MonitoredDesktop, NotifyIconInfoTip, NotifyIconOrder,
    NotifyIconState, ShowState, WindowOrder, WindowOrderBody, WindowPoint, WindowSize, WindowState,
    WindowStyle, WindowingOrder,
};
use ironrdp_pdu::{PduResult, decode_err};
use ironrdp_rail::pdu::{
    ClientSystemParameter, ExecuteResult, ExecuteResultPdu, GetApplicationIdResponsePdu,
    HandshakePdu, RailPdu, SystemCommand, SystemParameterRectangle,
};
use ironrdp_server::{
    BitmapUpdate, ConnectionHandler, ConnectionInfo, DesktopSize, DisplayContext, DisplayUpdate,
    DynamicChannelFactory, KeyboardEvent, MouseButton, MouseEvent, PixelFormat, RdpServer,
    RdpServerDisplay, RdpServerDisplayUpdates, RdpServerInputHandler, ServerEvent, ServerResult,
    StaticChannelFactory, WindowingOrders,
};
use ironrdp_svc::{SvcMessage, SvcProcessor, SvcServerProcessor};
use kafes_helper::protocol::{CHANNEL, Message, Notification};
use tokio::sync::{Notify, mpsc, watch};
use tracing::{debug, info};

const TITLE_BAR_HEIGHT: i32 = 28;
const MAX_DIMENSION: u16 = 8192;
const CLOSE_BOX_SIZE: i32 = 28;
const POPUP_SIZE: (u32, u32) = (180, 120);
const MIN_SIZE: (u32, u32) = (200, 120);
const BACKGROUND: u32 = 0x0020_2428;
// A distinct desktop color makes an unexpected bitmap fallback visible to tests.
const GRAPHICS_BACKGROUND: u32 = 0x0020_384C;
const ACTIVE_TITLE_BAR: u32 = 0x0026_62D9;
const CLOSE_BOX: u32 = 0x00D9_3025;
const KEY_SQUARE: u32 = 0x0033_3A45;
const BODY_COLORS: [u32; 4] = [0x00F4_F1EA, 0x00DC_EBF7, 0x00E3_F4DC, 0x00F7_E3DC];

/// The hidden window that owns the notification area icon.
const TRAY_WINDOW: u32 = 0xFFFF;
const TRAY_ICON: u32 = 1;

const WS_POPUP: u32 = 0x8000_0000;
const WS_VISIBLE: u32 = 0x1000_0000;
const WS_CAPTION: u32 = 0x00C0_0000;
const WS_SYSMENU: u32 = 0x0008_0000;
const WS_THICKFRAME: u32 = 0x0004_0000;
/// Around a window that keeps its size, in pixels.
const BORDER: u32 = 8;
const WS_EX_TOOLWINDOW: u32 = 0x0000_0080;
const WS_EX_TOPMOST: u32 = 0x0000_0008;
const WS_EX_NOACTIVATE: u32 = 0x0800_0000;
const WS_EX_LAYERED: u32 = 0x0008_0000;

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
    fn redraw_alpha(&self) -> Option<String> {
        if self.title != "redraw.exe (Kafes mock host)" {
            return None;
        }
        std::env::var("KAFES_BENCH_ALPHA")
            .ok()
            .filter(|mode| matches!(mode.as_str(), "opaque" | "border" | "dense"))
    }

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
    /// Where the client lets windows be maximized.
    work_area: Option<SystemParameterRectangle>,
    windows: Vec<MockWindow>,
    next_id: u32,
    active: Option<u32>,
    /// The tooltip of the notification area icon, if there is one.
    tray: Option<String>,
    pointer: (i32, i32),
    /// The window being dragged and where the pointer grabbed it.
    drag: Option<(u32, i32, i32)>,
    display: Option<mpsc::UnboundedSender<(DisplayUpdate, u64)>>,
    /// How many batches of window orders were sent, and how many of them are on the wire.
    ordered: u64,
    written: watch::Sender<u64>,
    graphics: Arc<Notify>,
    desktop_damage: Option<ExclusiveRectangle>,
    graphics_resize: bool,
    announced: bool,
    full_desktop: bool,
    /// Whether programs stay open for the next connection, as in a Windows session.
    keeps_windows: bool,
    events: mpsc::UnboundedSender<ServerEvent>,
}

impl Desk {
    fn new(graphics: Arc<Notify>, events: mpsc::UnboundedSender<ServerEvent>) -> Self {
        Self {
            size: (1280, 720),
            work_area: None,
            windows: Vec::new(),
            next_id: 0x1_0000,
            active: None,
            tray: None,
            pointer: (0, 0),
            drag: None,
            display: None,
            ordered: 0,
            written: watch::Sender::new(0),
            graphics,
            desktop_damage: None,
            graphics_resize: false,
            announced: false,
            full_desktop: false,
            keeps_windows: false,
            events,
        }
    }

    fn start_desktop(&mut self) {
        // Provide an interactive desktop even without a RemoteApp launch.
        if self.windows.is_empty() {
            self.open("Desktop sample".into(), None, None);
        }
        self.repaint((0, 0, self.size.0.into(), self.size.1.into()));
    }

    fn window(&mut self, id: u32) -> Option<&mut MockWindow> {
        self.windows.iter_mut().find(|window| window.id == id)
    }

    fn send_orders(&mut self, orders: Vec<WindowingOrder>) {
        if self.full_desktop {
            return;
        }
        self.ordered += 1;
        let written = self.written.clone();
        let (request, completion) = WindowingOrders::new(orders);
        let _ = self.events.send(ServerEvent::WindowingOrders(request));
        // The server cancels a batch whose completion receiver is gone, so keep it until
        // the batch is written. Encoding failures leave the session open.
        tokio::spawn(async move {
            if let Ok(Err(error)) = completion.await {
                tracing::warn!(?error, "Failed to send window orders");
            }
            written.send_modify(|count| *count += 1);
        });
    }

    fn state_order(&self, window: &MockWindow, is_new: bool) -> WindowingOrder {
        let (style, extended_style) = if window.is_popup() {
            (
                WS_POPUP | WS_VISIBLE,
                WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE,
            )
        } else if ["explorer.exe", "wide.exe"]
            .iter()
            .any(|name| window.title.starts_with(name))
        {
            (WS_CAPTION | WS_SYSMENU | WS_THICKFRAME | WS_VISIBLE, 0)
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

    /// The notification area icon, without what an update need not repeat.
    fn tray_order(&self, is_new: bool, balloon: bool) -> WindowingOrder {
        let icon = is_new.then(|| {
            IconSource::Icon(IconInfo {
                cache_entry: IconInfo::NO_CACHE_ENTRY,
                cache_id: IconInfo::NO_CACHE_ID,
                bpp: 32,
                width: 16,
                height: 16,
                color_table: Vec::new(),
                bits_mask: vec![0; 64],
                bits_color: [0xD9, 0x62, 0x26, 0xFF].repeat(256),
            })
        });
        WindowingOrder::NotifyIcon(NotifyIconOrder {
            window_id: TRAY_WINDOW,
            notify_icon_id: TRAY_ICON,
            is_new,
            state: Some(Box::new(NotifyIconState {
                version: is_new.then_some(4),
                tooltip: self.tray.clone(),
                info_tip: balloon.then(|| NotifyIconInfoTip {
                    timeout: 5000,
                    info_flags: NotifyIconInfoTip::NIIF_INFO,
                    text: "The mock host is in the notification area.".to_owned(),
                    title: "Mock host".to_owned(),
                }),
                state: None,
                icon,
            })),
        })
    }

    /// Announces every window, also those that the client has already.
    fn list_windows(&mut self) {
        // Like Windows: announce the monitored desktop, then that its window list is complete.
        let desktop = |begin: bool| {
            WindowingOrder::Desktop(DesktopOrder::ActivelyMonitored(MonitoredDesktop {
                // The completion order must carry only ARC_COMPLETED.
                hooked: begin,
                arc_began: begin,
                arc_completed: !begin,
                active_window_id: None,
                z_order: None,
            }))
        };
        debug!(windows = self.windows.len(), "Announcing mock desktop");
        // A verified reconnect gets the same windows, without re-executing the app.
        let mut orders = vec![desktop(true)];
        orders.extend(
            self.windows
                .iter()
                .map(|window| self.state_order(window, true)),
        );
        if !self.windows.is_empty() {
            orders.push(self.stacking_order());
        }
        if self.tray.is_some() {
            orders.push(self.tray_order(true, false));
        }
        orders.push(desktop(false));
        self.send_orders(orders);
        self.announced = true;
        for i in 0..self.windows.len() {
            let rect = self.windows[i].rect();
            self.repaint(rect);
        }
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

    /// Draws the Snap bar as newer builds of Windows 11 do: a window across the top of the
    /// work area that stops being topmost shortly before the drag ends.
    fn show_snap_bar(&mut self) {
        let Some(area) = &self.work_area else { return };
        let height = u32::from(area.bottom - area.top) / 3;
        let bar = MockWindow {
            id: self.next_id,
            owner: None,
            x: area.left.into(),
            y: area.top.into(),
            width: (area.right - area.left).into(),
            height,
            title: String::new(),
            color: 0,
            key_presses: 0,
            minimized: false,
        };
        self.next_id += 1;
        let style = |topmost| {
            Some(WindowStyle {
                style: WS_POPUP,
                extended_style: WS_EX_LAYERED | WS_EX_TOOLWINDOW | topmost,
            })
        };
        let mut shown = self.state_order(&bar, true);
        if let WindowingOrder::Window(WindowOrder {
            body: WindowOrderBody::State(state),
            ..
        }) = &mut shown
        {
            state.style = style(WS_EX_TOPMOST);
        }
        let lowered = WindowingOrder::Window(WindowOrder {
            window_id: bar.id,
            is_new: false,
            body: WindowOrderBody::State(Box::new(WindowState {
                style: style(0),
                ..WindowState::default()
            })),
        });
        self.send_orders(vec![shown]);
        self.send_orders(vec![lowered]);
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
        // Some programs, such as Outlook, get no narrower than this.
        let narrowest = if window.title.starts_with("wide.exe") {
            1300
        } else {
            MIN_SIZE.0
        };
        // Like Windows, the host has the last word on the size.
        (window.width, window.height) = (
            width.clamp(narrowest, MAX_DIMENSION.into()),
            height.clamp(MIN_SIZE.1, MAX_DIMENSION.into()),
        );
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
        let square = window.key_square(window.key_presses);
        window.key_presses += 1;
        if let Some(square) = square {
            let x = window.x + i32::from(square.left);
            let y = window.y + i32::from(square.top);
            self.repaint((x, y, square.width().into(), square.height().into()));
        }
    }

    /// Draws the desktop and sends the part inside `dirty`.
    fn repaint(&mut self, (x, y, width, height): (i32, i32, u32, u32)) {
        if self.display.is_none() && !self.full_desktop {
            self.graphics.notify_one();
            return;
        }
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

        let region = ExclusiveRectangle {
            left: left as u16,
            top: top as u16,
            right: right as u16,
            bottom: bottom as u16,
        };
        let Some(display) = &self.display else {
            self.desktop_damage = Some(match &self.desktop_damage {
                Some(previous) => previous.union(&region),
                None => region,
            });
            self.graphics.notify_one();
            return;
        };
        let stride = usize::from(update_width.get()) * 4;
        let update = DisplayUpdate::Bitmap(BitmapUpdate {
            x: left as u16,
            y: top as u16,
            width: update_width,
            height: update_height,
            format: PixelFormat::BgrX32,
            data: self.pixels(&region).into(),
            stride: NonZeroUsize::new(stride).expect("the update is not empty"),
        });
        let _ = display.send((update, self.ordered));
    }

    fn pixels(&self, region: &ExclusiveRectangle) -> Vec<u8> {
        let mut data =
            Vec::with_capacity(usize::from(region.width()) * usize::from(region.height()) * 4);
        for row in region.top..region.bottom {
            for column in region.left..region.right {
                data.extend_from_slice(&self.pixel(column.into(), row.into()).to_le_bytes());
            }
        }
        data
    }

    /// The color of one desktop pixel, `0x00RRGGBB`: the topmost window there, or the background.
    fn pixel(&self, x: i32, y: i32) -> u32 {
        let Some(window) = self
            .windows
            .iter()
            .rev()
            .find(|window| window.contains(x, y))
        else {
            return if self.display.is_none() {
                GRAPHICS_BACKGROUND
            } else {
                BACKGROUND
            };
        };
        window.pixel(x - window.x, y - window.y, self.active == Some(window.id))
    }
}

impl MockWindow {
    fn columns(&self) -> u32 {
        (self.width.saturating_sub(24) / 16).max(1)
    }

    /// The part of a newly typed square inside the window, in window coordinates.
    fn key_square(&self, index: u32) -> Option<ExclusiveRectangle> {
        let columns = self.columns();
        let left = 12 + 16 * (index % columns);
        let top = TITLE_BAR_HEIGHT as u64 + 12 + 16 * u64::from(index / columns);
        if left >= self.width || top >= u64::from(self.height) {
            return None;
        }
        Some(ExclusiveRectangle {
            left: left as u16,
            top: top as u16,
            right: (left + 12).min(self.width) as u16,
            bottom: (top as u32 + 12).min(self.height) as u16,
        })
    }

    fn pixel(&self, local_x: i32, local_y: i32, active: bool) -> u32 {
        let on_edge = local_x == 0
            || local_y == 0
            || local_x == self.width as i32 - 1
            || local_y == self.height as i32 - 1;
        if on_edge {
            return 0x0040_4040;
        }
        if self.is_popup() {
            // Three "menu items".
            return if local_y % 40 == 39 {
                0x00C8_C8C8
            } else {
                0x00FA_FAFA
            };
        }
        if local_y < TITLE_BAR_HEIGHT {
            if self.width as i32 - CLOSE_BOX_SIZE <= local_x {
                return CLOSE_BOX;
            }
            return if active {
                ACTIVE_TITLE_BAR
            } else {
                0x008A_8F98
            };
        }
        // One dark square per key press, wrapping at the window edge.
        let (cell_x, cell_y) = ((local_x - 12) / 16, (local_y - TITLE_BAR_HEIGHT - 12) / 16);
        let columns = self.columns() as i32;
        let in_square = local_x >= 12
            && local_y >= TITLE_BAR_HEIGHT + 12
            && cell_x < columns
            && (local_x - 12) % 16 < 12
            && (local_y - TITLE_BAR_HEIGHT - 12) % 16 < 12;
        if in_square && ((cell_y * columns + cell_x) as u32) < self.key_presses {
            return KEY_SQUARE;
        }
        BODY_COLORS[self.color]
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
            MouseEvent::VerticalScroll { .. } if desk.display.is_none() && !desk.full_desktop => {
                let active = desk.active;
                if let Some(window) = active.and_then(|id| desk.window(id))
                    && window.redraw_alpha().is_some()
                {
                    window.color = (window.color + 1) % BODY_COLORS.len();
                    let rect = window.rect();
                    desk.repaint(rect);
                }
            }
            MouseEvent::Move { x, y } => {
                desk.pointer = (i32::from(x), i32::from(y));
                desk.pointer_moved(i32::from(x), i32::from(y));
            }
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

impl ConnectionHandler for Display {
    fn on_remote_app_capabilities(
        &mut self,
        capabilities: Option<&RemoteAppCapabilities>,
    ) -> ServerResult<()> {
        self.0.lock().expect("desk lock").full_desktop = capabilities.is_none();
        Ok(())
    }

    fn on_connection_info(&mut self, info: &ConnectionInfo) {
        let mut desk = self.0.lock().expect("desk lock");
        debug!(
            reconnect = info.auto_reconnect,
            windows = desk.windows.len(),
            "Mock connection"
        );
        if !info.auto_reconnect && !desk.keeps_windows {
            desk.windows.clear();
            desk.active = None;
            desk.tray = None;
        }
        desk.drag = None;
        desk.announced = false;
    }
}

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

    fn request_layout(&mut self, layout: DisplayControlMonitorLayout) {
        let (width, height) = layout.desktop_size();
        let (Ok(width), Ok(height)) = (u16::try_from(width), u16::try_from(height)) else {
            return;
        };
        let mut desk = self.0.lock().expect("desk lock");
        desk.size = (width, height);
        if let Some(display) = &desk.display {
            let update = DisplayUpdate::Resize(DesktopSize { width, height });
            let _ = display.send((update, desk.ordered));
        } else {
            desk.graphics_resize = true;
            desk.graphics.notify_one();
        }
    }

    async fn updates(
        &mut self,
        context: DisplayContext,
    ) -> ServerResult<Box<dyn RdpServerDisplayUpdates>> {
        let mut desk = self.0.lock().expect("desk lock");
        desk.desktop_damage = None;
        desk.graphics_resize = false;
        if let Some(handle) = context.gfx_handle {
            desk.display = None;
            if desk.full_desktop {
                desk.start_desktop();
            }
            return Ok(Box::new(graphics::Updates::new(
                self.0.clone(),
                desk.graphics.clone(),
                handle,
            )));
        }
        let (sender, receiver) = mpsc::unbounded_channel();
        desk.display = Some(sender);
        if desk.full_desktop {
            desk.start_desktop();
        } else if desk.announced {
            // The client starts over with an empty desktop after a resize.
            let (width, height) = desk.size;
            desk.repaint((0, 0, width.into(), height.into()));
        }
        Ok(Box::new(Updates {
            receiver,
            next: None,
            written: desk.written.subscribe(),
            suppressed: context.display_suppressed,
        }))
    }
}

/// Sends each picture after the window orders from before it, as Windows does. The server takes
/// the two from different queues in any order. A client would lose the picture of a window that
/// it does not know the place of yet.
struct Updates {
    receiver: mpsc::UnboundedReceiver<(DisplayUpdate, u64)>,
    /// Kept here while it waits, as the server can drop the future of `next_update`.
    next: Option<(DisplayUpdate, u64)>,
    written: watch::Receiver<u64>,
    /// Whether the client wants no pictures. They wait here until it does.
    suppressed: Arc<AtomicBool>,
}

#[async_trait::async_trait]
impl RdpServerDisplayUpdates for Updates {
    async fn next_update(&mut self) -> ServerResult<Option<DisplayUpdate>> {
        if self.next.is_none() {
            self.next = self.receiver.recv().await;
        }
        if let Some((_, ordered)) = &self.next {
            // An error means that the mock host is gone.
            let _ = self.written.wait_for(|written| written >= ordered).await;
        }
        while matches!(self.next, Some((DisplayUpdate::Bitmap(_), _)))
            && self.suppressed.load(Ordering::Relaxed)
        {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        Ok(self.next.take().map(|(update, _)| update))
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
                desk.list_windows();
            }
            RailPdu::Execute(execute) => {
                info!(program = %execute.executable, arguments = %execute.arguments, "Launch requested");
                let name = execute
                    .executable
                    .rsplit(['\\', '/', '|'])
                    .next()
                    .unwrap_or(&execute.executable)
                    .to_owned();
                if name == "silent-relist.exe" {
                    // Windows does this some seconds after a connection starts.
                    desk.list_windows();
                } else if name == "tray.exe" {
                    desk.tray = Some(name);
                    let order = desk.tray_order(true, true);
                    desk.send_orders(vec![order]);
                } else if name == "snapbar.exe" {
                    desk.show_snap_bar();
                } else if !name.starts_with("silent") {
                    // Tests make the windows of silent programs themselves.
                    desk.open(format!("{name} (Kafes mock host)"), None, None);
                }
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
            RailPdu::ClientSystemParameters(parameters) => {
                if let ClientSystemParameter::WorkArea(area) = parameters.parameter {
                    desk.work_area = Some(area);
                }
            }
            RailPdu::NotifyEvent(event) if desk.tray.is_some() => {
                let (x, y) = desk.pointer;
                desk.tray = Some(format!("{:?} at {x},{y}", event.message));
                let order = desk.tray_order(false, false);
                desk.send_orders(vec![order]);
            }
            RailPdu::Activate(activate) if activate.enabled => desk.activate(activate.window_id),
            RailPdu::WindowMove(moved) => {
                let rectangle = moved.rectangle;
                let width = u32::try_from(i32::from(rectangle.right) - i32::from(rectangle.left))
                    .unwrap_or(0);
                let height = u32::try_from(i32::from(rectangle.bottom) - i32::from(rectangle.top))
                    .unwrap_or(0);
                // Windows counts the border of a window that keeps its size in moves, but not in
                // the frame that it reports. Here only this one has any.
                let border = match desk.window(moved.window_id) {
                    Some(window) if window.title.starts_with("charmap.exe") => BORDER,
                    _ => 0,
                };
                desk.set_frame(
                    moved.window_id,
                    (
                        i32::from(rectangle.left) + border as i32,
                        i32::from(rectangle.top),
                        width.saturating_sub(2 * border),
                        height.saturating_sub(border),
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

/// Stands in for the helper on the PC.
struct Helper;

struct HelperMessage(Vec<u8>);

impl Encode for HelperMessage {
    fn encode(&self, target: &mut WriteCursor<'_>) -> EncodeResult<()> {
        ensure_size!(in: target, size: self.size());
        target.write_slice(&self.0);
        Ok(())
    }

    fn name(&self) -> &'static str {
        "helper message"
    }

    fn size(&self) -> usize {
        self.0.len()
    }
}

impl DvcEncode for HelperMessage {}

impl_as_any!(Helper);

impl DvcProcessor for Helper {
    fn channel_name(&self) -> &str {
        CHANNEL
    }

    fn start(&mut self, _: u32) -> PduResult<Vec<DvcMessage>> {
        let messages = [
            Message::Removed(1),
            Message::Posted(Notification {
                id: 2,
                app_name: "Mock app".to_owned(),
                app_id: "Mock.App".to_owned(),
                title: "Hello".to_owned(),
                // More than fits in one part of the channel.
                body: "x".repeat(2000),
            }),
        ];
        Ok(messages
            .iter()
            .map(|message| Box::new(HelperMessage(message.encode())) as DvcMessage)
            .collect())
    }

    fn process(&mut self, _: u32, _: &[u8]) -> PduResult<Vec<DvcMessage>> {
        Ok(Vec::new())
    }
}

impl DvcServerProcessor for Helper {}

impl DynamicChannelFactory for Helper {
    fn attach(&self, channels: DrdynvcServer) -> DrdynvcServer {
        channels.with_dynamic_channel(Self)
    }
}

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
    let config = tokio_rustls::rustls::ServerConfig::builder_with_provider(
        tokio_rustls::rustls::crypto::aws_lc_rs::default_provider().into(),
    )
    .with_safe_default_protocol_versions()?
    .with_no_client_auth()
    .with_single_cert(vec![certified.cert.der().clone()], key)
    .context("TLS configuration")?;
    Ok(tokio_rustls::TlsAcceptor::from(Arc::new(config)))
}

/// Builds the mock host listening on `127.0.0.1:port`; port 0 picks a free one.
pub fn build(port: u16) -> anyhow::Result<RdpServer> {
    build_at(([127, 0, 0, 1], port).into(), false)
}

/// Offers the graphics pipeline for the desktop or individual RemoteApp windows.
pub fn build_with_graphics(port: u16) -> anyhow::Result<RdpServer> {
    build_at(([127, 0, 0, 1], port).into(), true)
}

/// Listens on any address. The mock host takes every user and password.
pub fn build_at(address: SocketAddr, graphics: bool) -> anyhow::Result<RdpServer> {
    let wake = Arc::new(Notify::new());
    // The desk needs the server's event sender, which exists only once the server is built.
    let (placeholder, _) = mpsc::unbounded_channel();
    let mut desk = Desk::new(wake.clone(), placeholder);
    desk.keeps_windows = std::env::var("KAFES_MOCK_KEEP").as_deref() == Ok("1");
    let desk: SharedDesk = Arc::new(Mutex::new(desk));

    let mut server = RdpServer::builder()
        .with_addr(address)
        .with_tls(tls_acceptor()?)
        .with_input_handler(Input(Arc::clone(&desk)))
        .with_display_handler(Display(Arc::clone(&desk)))
        .with_connection_handler(Some(Box::new(Display(Arc::clone(&desk)))))
        .with_gfx_factory(if graphics {
            Some(Box::new(graphics::Factory(wake)))
        } else {
            None
        })
        .with_dynamic_channel_factory(Box::new(Helper))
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
            width: MAX_DIMENSION,
            height: MAX_DIMENSION,
        }))
        .build();
    // Tell the client the round trip, as Windows does.
    server.enable_autodetect();
    server.enable_rtt_probes(Duration::from_millis(250));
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

#[cfg(test)]
mod tests {
    use super::*;

    async fn within<T>(what: &str, future: impl Future<Output = T>) -> T {
        let result = tokio::time::timeout(Duration::from_secs(10), future).await;
        result.unwrap_or_else(|_| panic!("{what} did not come"))
    }

    #[tokio::test]
    async fn typing_only_queues_the_new_square() {
        let (events, _) = mpsc::unbounded_channel();
        let mut desk = Desk::new(Arc::new(Notify::new()), events);
        let id = desk.open("notepad.exe".into(), None, None);
        let (sender, mut pictures) = mpsc::unbounded_channel();
        desk.display = Some(sender);
        // Type through the first line and wrap to the next.
        for _ in 0..39 {
            desk.key_pressed();
        }
        for n in 0..39 {
            let (DisplayUpdate::Bitmap(picture), _) = pictures.try_recv().unwrap() else {
                panic!("expected a bitmap");
            };
            assert_eq!(
                (picture.x, picture.y),
                (132 + 16 * (n % 38), 160 + 16 * (n / 38))
            );
            assert_eq!(picture.data.len(), 12 * 12 * 4);
            assert_eq!(picture.data[..4], KEY_SQUARE.to_le_bytes());
        }

        // Even a square cut off by the bottom of the window must not spill onto the desktop.
        let window = desk.window(id).unwrap();
        window.height = 125;
        window.key_presses = 5 * window.columns();
        desk.display = None;
        desk.full_desktop = true;
        desk.key_pressed();
        let region = desk.desktop_damage.take().unwrap();
        assert_eq!((region.top, region.bottom), (240, 245));
        desk.window(id).unwrap().key_presses = 6 * 38;
        desk.key_pressed();
        assert!(desk.desktop_damage.is_none());
    }

    #[tokio::test]
    async fn a_picture_comes_after_the_order_that_moves_its_window() {
        let (events, mut orders) = mpsc::unbounded_channel();
        let mut desk = Desk::new(Arc::new(Notify::new()), events);
        let (sender, receiver) = mpsc::unbounded_channel();
        desk.display = Some(sender);
        let mut updates = Updates {
            receiver,
            next: None,
            written: desk.written.subscribe(),
            suppressed: Arc::default(),
        };

        let id = desk.open("notepad.exe".to_owned(), None, None);
        desk.move_to(id, 500, 200);
        let mut places = Vec::new();
        for pictures in [1, 2] {
            // The server drops the future whenever something else is ready first.
            let early = tokio::time::timeout(Duration::from_millis(20), updates.next_update());
            assert!(early.await.is_err(), "the order is not on the wire yet");
            // Dropping a batch ends the wait for it too.
            drop(within("an order", orders.recv()).await);
            for _ in 0..pictures {
                match within("a picture", updates.next_update()).await.unwrap() {
                    Some(DisplayUpdate::Bitmap(picture)) => places.push((picture.x, picture.y)),
                    other => panic!("unexpected update: {other:?}"),
                }
            }
        }
        assert_eq!(places, [(120, 120), (120, 120), (500, 200)]);

        updates.suppressed.store(true, Ordering::Relaxed);
        desk.repaint((0, 0, 100, 100));
        let early = tokio::time::timeout(Duration::from_millis(100), updates.next_update());
        assert!(early.await.is_err(), "nobody looks");
        updates.suppressed.store(false, Ordering::Relaxed);
        let picture = within("the picture", updates.next_update()).await;
        assert!(matches!(picture, Ok(Some(DisplayUpdate::Bitmap(_)))));
    }
}
