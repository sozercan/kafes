//! The local model of the server's RemoteApp windows.
//!
//! The server describes its windows with incremental window orders ([MS-RDPERP] 2.2.1.3).
//! This module merges them into one state per window and reports what changed. It has no
//! I/O and no platform code, so it is tested on its own.
//!
//! [MS-RDPERP]: https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdperp

use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, Mutex};

use ironrdp::pdu::geometry::{ExclusiveRectangle, Rectangle as _};
use ironrdp::pdu::window::{
    DesktopOrder, IconInfo, IconSource, MonitoredDesktop, NotifyIconOrder, ShowState, WindowOrder,
    WindowOrderBody, WindowState, WindowingOrder,
};

/// Upper bound on windows kept for one session, so a server cannot grow the model without limit.
pub const MAX_WINDOWS: usize = 512;

/// Upper bound on notification area icons kept for one session.
const MAX_NOTIFY_ICONS: usize = 256;

/// Upper bound on the decoded bytes of icons kept for Cached Icon orders.
const MAX_CACHED_ICON_BYTES: usize = 32 * 1024 * 1024;

/// A rectangle in pixels: `x`/`y` may be negative, `width`/`height` are never negative.
#[repr(C)] // KafesRect in kafes.h
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Rect {
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
}

impl From<&ExclusiveRectangle> for Rect {
    fn from(rect: &ExclusiveRectangle) -> Self {
        Self {
            x: i32::from(rect.left),
            y: i32::from(rect.top),
            width: u32::from(rect.right.saturating_sub(rect.left)),
            height: u32::from(rect.bottom.saturating_sub(rect.top)),
        }
    }
}

impl Rect {
    pub fn right(&self) -> i64 {
        i64::from(self.x) + i64::from(self.width)
    }

    pub fn bottom(&self) -> i64 {
        i64::from(self.y) + i64::from(self.height)
    }

    pub fn is_empty(&self) -> bool {
        self.width == 0 || self.height == 0
    }

    /// The overlap of two rectangles, or `None` when they do not overlap.
    pub fn intersect(&self, other: &Rect) -> Option<Rect> {
        let left = self.x.max(other.x);
        let top = self.y.max(other.y);
        let right = self.right().min(other.right());
        let bottom = self.bottom().min(other.bottom());
        if right <= i64::from(left) || bottom <= i64::from(top) {
            return None;
        }
        Some(Rect {
            x: left,
            y: top,
            width: u32::try_from(right - i64::from(left)).ok()?,
            height: u32::try_from(bottom - i64::from(top)).ok()?,
        })
    }
}

/// One server window, merged from every order received for it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Window {
    pub id: u32,
    pub owner_id: Option<u32>,
    pub style: u32,
    pub extended_style: u32,
    pub show_state: ShowState,
    pub title: String,
    /// The window order's frame in desktop pixels, excluding separately reported resize margins.
    pub frame: Rect,
    /// The offset can change independently of the relative bounds. No bounds means
    /// show the whole window; an explicitly empty region hides it.
    visible_offset: (i32, i32),
    visible_bounds: Option<Rect>,
    /// Whether the desktop window manager hides the window although it is shown, as
    /// Windows 11 does with shell windows such as the Snap bar between uses.
    cloaked: bool,
    /// Whether the window is the Snap bar, by the work area when its last order came.
    snap_bar: bool,
}

impl Window {
    fn new(id: u32) -> Self {
        Self {
            id,
            owner_id: None,
            style: 0,
            extended_style: 0,
            show_state: ShowState::Show,
            title: String::new(),
            frame: Rect {
                x: 0,
                y: 0,
                width: 1,
                height: 1,
            },
            visible_offset: (0, 0),
            visible_bounds: None,
            cloaked: false,
            snap_bar: false,
        }
    }

    fn apply(&mut self, state: WindowState) {
        if let Some(owner) = state.owner_window_id {
            self.owner_id = (owner != 0).then_some(owner);
        }
        if let Some(style) = state.style {
            self.style = style.style;
            self.extended_style = style.extended_style;
        }
        self.show_state = state.show_state.unwrap_or(self.show_state);
        if let Some(title) = state.title {
            self.title = title;
        }
        if let Some(offset) = state.window_offset {
            self.frame.x = offset.x;
            self.frame.y = offset.y;
        }
        if let Some(size) = state.window_size {
            self.frame.width = size.width.max(1);
            self.frame.height = size.height.max(1);
        }
        if let Some(offset) = state.visible_offset {
            self.visible_offset = (offset.x, offset.y);
        }
        if let Some(rects) = &state.visibility_rects {
            let bounds = rects
                .iter()
                .filter(|r| r.left < r.right && r.top < r.bottom)
                .cloned()
                .reduce(|a, b| a.union(&b));
            self.visible_bounds = Some(bounds.as_ref().map(Rect::from).unwrap_or_default());
        }
    }

    /// Whether the window is a click-through overlay drawn only through DirectComposition,
    /// such as the Snap layouts zone Windows 11 shows at the top of the screen while a
    /// window is dragged. The server sends no pixels of its own for it, so it would show
    /// as whatever the desktop has behind it, and it cannot be clicked anyway.
    fn is_overlay(&self) -> bool {
        const WS_EX_TRANSPARENT: u32 = 0x0000_0020;
        const WS_EX_NOREDIRECTIONBITMAP: u32 = 0x0020_0000;
        let overlay = WS_EX_TRANSPARENT | WS_EX_NOREDIRECTIONBITMAP;
        self.extended_style & overlay == overlay
    }

    /// Whether the window is the strip in which newer builds of Windows 11 draw the Snap
    /// bar: a new window for each drag, across the top of the work area. The Mac moves the
    /// window itself, so nothing can be dropped on the bar.
    ///
    /// Menus, tooltips and notifications can share its style, but not its exact place. A
    /// drag in progress is no help: the bar can come before Windows reports the drag.
    fn is_snap_bar(&self, work_area: &Rect) -> bool {
        const WS_POPUP: u32 = 0x8000_0000;
        // Windows takes this one away shortly before the drag ends.
        const WS_EX_TOPMOST: u32 = 0x0000_0008;
        const WS_EX_TOOLWINDOW: u32 = 0x0000_0080;
        const WS_EX_LAYERED: u32 = 0x0008_0000;
        self.style == WS_POPUP
            && self.extended_style & !WS_EX_TOPMOST == WS_EX_LAYERED | WS_EX_TOOLWINDOW
            && self.owner_id.is_none()
            && self.title.is_empty()
            && (self.frame.x, self.frame.y, self.frame.width)
                == (work_area.x, work_area.y, work_area.width)
            // It takes a third of a laptop display. An app's own toolbar is far thinner.
            && (work_area.height / 10..work_area.height).contains(&self.frame.height)
    }

    /// The part of the window to show, in desktop pixels and clipped to `desktop`.
    ///
    /// It is the bounding box of the server's visibility rectangles, which leaves out the
    /// invisible resize borders Windows 10 and 11 keep around a window. A window the
    /// server sent no visibility for is shown whole. `None` means nothing is visible.
    pub fn visible_frame(&self, desktop: &Rect) -> Option<Rect> {
        if self.cloaked
            || self.snap_bar
            || self.is_overlay()
            || self.show_state == ShowState::Hide
            || self.show_state == ShowState::Minimized
        {
            return None;
        }
        let frame = self.frame.intersect(desktop)?;
        let Some(mut bounds) = self.visible_bounds else {
            return Some(frame);
        };
        bounds.x = bounds.x.checked_add(self.visible_offset.0)?;
        bounds.y = bounds.y.checked_add(self.visible_offset.1)?;
        bounds.intersect(&frame)
    }

    /// Whether the user has the window open. A minimized one shows nothing, but its program
    /// runs, unlike with the hidden windows that Windows keeps.
    pub fn is_open(&self, desktop: &Rect) -> bool {
        (self.show_state == ShowState::Minimized && !self.cloaked)
            || self.visible_frame(desktop).is_some()
    }
}

/// A decoded window icon: RGBA8888 rows, top-down, not premultiplied.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Icon {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
}

/// An icon in the notification area, which apps call their tray icon.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct NotifyIcon {
    /// The window that gets its events. It is usually hidden and has no window orders.
    pub window_id: u32,
    pub id: u32,
    /// The `NOTIFYICON_VERSION` the app asked for, which decides the events it expects.
    pub version: u32,
    pub tooltip: String,
    /// `None` until the server sends an icon this can decode.
    pub icon: Option<Arc<Icon>>,
    /// Its app can still show balloons, and hear about them.
    pub hidden: bool,
}

/// A notification from the owner of a notification area icon.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Balloon {
    pub window_id: u32,
    pub icon_id: u32,
    /// An empty text takes the last one away.
    pub text: String,
    pub title: String,
    /// `NIIF_*` bits.
    pub flags: u32,
    /// How long to show it, in milliseconds.
    pub timeout: u32,
}

/// What an applied batch of orders changed, in order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Change {
    /// The window is new or one of its fields changed.
    Upserted(u32),
    Deleted(u32),
    /// The server's active window changed. `None` means no RemoteApp window is active.
    Active(Option<u32>),
    /// The server's window order, topmost first.
    ZOrder(Vec<u32>),
    /// The server described every window it has, after a connection or a reconnection.
    Synchronized,
    Icon {
        window_id: u32,
        big: bool,
        icon: Arc<Icon>,
    },
    /// A notification area icon is new or changed.
    NotifyIcon(NotifyIcon),
    NotifyIconDeleted {
        window_id: u32,
        id: u32,
    },
    Balloon(Balloon),
}

/// Borders Windows leaves out of window orders but counts in move requests and tracking sizes.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct Margins {
    pub left: u32,
    pub top: u32,
    pub right: u32,
    pub bottom: u32,
}

/// Only move requests need this part of the model on the input thread.
#[derive(Debug, Clone, Default)]
pub(crate) struct ResizeMargins(Arc<Mutex<BTreeMap<u32, Margins>>>);

impl ResizeMargins {
    fn entries(&self) -> std::sync::MutexGuard<'_, BTreeMap<u32, Margins>> {
        self.0.lock().expect("resize margins")
    }

    pub fn get(&self, id: u32) -> Margins {
        self.entries().get(&id).copied().unwrap_or_default()
    }

    fn apply(&self, id: u32, is_new: bool, state: &WindowState) {
        if !is_new && state.resize_margin_x.is_none() && state.resize_margin_y.is_none() {
            return;
        }
        let mut entries = self.entries();
        let margins = entries.entry(id).or_default();
        if is_new {
            *margins = Margins::default();
        }
        if let Some(x) = state.resize_margin_x {
            (margins.left, margins.right) = (x.start, x.end);
        }
        if let Some(y) = state.resize_margin_y {
            (margins.top, margins.bottom) = (y.start, y.end);
        }
    }
}

#[derive(Debug, Default)]
pub struct WindowModel {
    windows: BTreeMap<u32, Window>,
    pub(crate) resize_margins: ResizeMargins,
    /// The work area Windows was last told, which the input thread can change.
    pub(crate) work_area: Arc<Mutex<Rect>>,
    /// Windows the server cloaked, kept apart from `windows` because a cloak can come
    /// before the window's first order.
    cloaked: BTreeSet<u32>,
    /// By window and icon ID.
    notify_icons: BTreeMap<(u32, u32), NotifyIcon>,
    icon_cache: BTreeMap<(u8, u16), Arc<Icon>>,
    icon_cache_bytes: usize,
}

impl WindowModel {
    pub fn get(&self, id: u32) -> Option<&Window> {
        self.windows.get(&id)
    }

    pub fn iter(&self) -> impl Iterator<Item = &Window> {
        self.windows.values()
    }

    /// Records a window's cloak state from a RemoteApp Cloak PDU.
    pub fn set_cloaked(&mut self, id: u32, cloaked: bool) -> Option<Change> {
        if cloaked {
            if self.cloaked.len() >= MAX_WINDOWS {
                return None;
            }
            self.cloaked.insert(id);
        } else {
            self.cloaked.remove(&id);
        }
        let window = self.windows.get_mut(&id)?;
        (window.cloaked != cloaked).then(|| {
            window.cloaked = cloaked;
            Change::Upserted(id)
        })
    }

    /// Discard the negotiated icon cache when the connection is reset.
    pub fn clear(&mut self) -> Vec<Change> {
        self.icon_cache.clear();
        self.icon_cache_bytes = 0;
        self.clear_windows()
    }

    /// A desktop order resets the window list within the same connection.
    fn clear_windows(&mut self) -> Vec<Change> {
        let icons = std::mem::take(&mut self.notify_icons)
            .into_keys()
            .map(|(window_id, id)| Change::NotifyIconDeleted { window_id, id });
        let changes = self.windows.keys().copied().map(Change::Deleted);
        let changes = changes.chain(icons).collect();
        self.windows.clear();
        self.resize_margins.entries().clear();
        self.cloaked.clear();
        changes
    }

    pub fn apply(&mut self, orders: Vec<WindowingOrder>) -> Vec<Change> {
        let mut changes = Vec::new();
        for order in orders {
            match order {
                WindowingOrder::Window(order) => changes.extend(self.apply_window_order(order)),
                WindowingOrder::Desktop(desktop) => {
                    if desktop.resets_windows() {
                        changes.extend(self.clear_windows());
                    }
                    if let DesktopOrder::ActivelyMonitored(desktop) = desktop {
                        if let Some(active) = desktop.active_window_id {
                            changes.push(Change::Active(
                                (active != MonitoredDesktop::NO_ACTIVE_WINDOW).then_some(active),
                            ));
                        }
                        changes.extend(desktop.z_order.map(Change::ZOrder));
                        if desktop.arc_completed {
                            changes.push(Change::Synchronized);
                        }
                    }
                }
                WindowingOrder::NotifyIcon(order) => self.apply_notify_icon(order, &mut changes),
            }
        }
        changes
    }

    fn apply_window_order(&mut self, order: WindowOrder) -> Option<Change> {
        let id = order.window_id;
        match order.body {
            WindowOrderBody::Deleted => {
                self.cloaked.remove(&id);
                self.resize_margins.entries().remove(&id);
                self.windows.remove(&id).map(|_| Change::Deleted(id))
            }
            WindowOrderBody::Icon(icon) => {
                if icon.overlay {
                    return None;
                }
                Some(Change::Icon {
                    window_id: id,
                    big: icon.big,
                    icon: self.icon(&icon.icon)?,
                })
            }
            WindowOrderBody::State(state) => {
                if !self.windows.contains_key(&id)
                    && (!order.is_new || MAX_WINDOWS <= self.windows.len())
                {
                    return None;
                }
                let cloaked = self.cloaked.contains(&id);
                self.resize_margins.apply(id, order.is_new, &state);
                let window = self.windows.entry(id).or_insert_with(|| Window {
                    cloaked,
                    ..Window::new(id)
                });
                let before = window.clone();
                window.apply(*state);
                window.snap_bar = window.is_snap_bar(&self.work_area.lock().expect("work area"));
                (order.is_new || *window != before).then_some(Change::Upserted(id))
            }
        }
    }

    fn apply_notify_icon(&mut self, order: NotifyIconOrder, changes: &mut Vec<Change>) {
        let (window_id, id) = (order.window_id, order.notify_icon_id);
        let known = self.notify_icons.remove(&(window_id, id));
        let Some(state) = order.state else {
            changes.extend(known.map(|_| Change::NotifyIconDeleted { window_id, id }));
            return;
        };
        let before = known.clone();
        let icon = match known {
            Some(icon) => icon,
            None if order.is_new && self.notify_icons.len() < MAX_NOTIFY_ICONS => NotifyIcon {
                window_id,
                id,
                ..Default::default()
            },
            None => return,
        };
        let icon = NotifyIcon {
            version: state.version.unwrap_or(icon.version),
            tooltip: state.tooltip.unwrap_or(icon.tooltip),
            hidden: state.state.map_or(icon.hidden, |flags| flags & 1 != 0),
            icon: state
                .icon
                .as_ref()
                .and_then(|source| self.icon(source))
                .or(icon.icon),
            ..icon
        };
        if before.as_ref() != Some(&icon) {
            changes.push(Change::NotifyIcon(icon.clone()));
        }
        self.notify_icons.insert((window_id, id), icon);
        if let Some(tip) = state.info_tip {
            changes.push(Change::Balloon(Balloon {
                window_id,
                icon_id: id,
                text: tip.text,
                title: tip.title,
                flags: tip.info_flags,
                timeout: tip.timeout,
            }));
        }
    }

    /// Pending changes keep their pixels even if a later order replaces the cache entry.
    fn icon(&mut self, source: &IconSource) -> Option<Arc<Icon>> {
        match source {
            IconSource::Icon(info) => {
                let decoded = Arc::new(decode_icon(info)?);
                if info.cache_entry != IconInfo::NO_CACHE_ENTRY
                    && info.cache_id != IconInfo::NO_CACHE_ID
                {
                    self.cache_icon((info.cache_id, info.cache_entry), decoded.clone());
                }
                Some(decoded)
            }
            IconSource::Cached(cached) => self
                .icon_cache
                .get(&(cached.cache_id, cached.cache_entry))
                .cloned(),
        }
    }

    fn cache_icon(&mut self, key: (u8, u16), icon: Arc<Icon>) {
        let replaced = self.icon_cache.get(&key).map_or(0, |icon| icon.rgba.len());
        let total = self.icon_cache_bytes - replaced + icon.rgba.len();
        if MAX_CACHED_ICON_BYTES < total {
            return;
        }
        self.icon_cache.insert(key, icon);
        self.icon_cache_bytes = total;
    }
}

/// Converts a TS_ICON_INFO ([MS-RDPERP] 2.2.1.2.3) to RGBA8888 rows, top-down.
///
/// Color bitmaps are bottom-up rows of 1, 4 or 8 bits per pixel (palette indexes), 16
/// (RGB555), 24 or 32 (BGRA) bits per pixel. When the color bitmap carries no alpha, the
/// AND mask decides transparency.
///
/// [MS-RDPERP]: https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdperp
fn decode_icon(icon: &IconInfo) -> Option<Icon> {
    let width = usize::from(icon.width);
    let height = usize::from(icon.height);
    if width == 0 || height == 0 {
        return None;
    }
    let bits_per_pixel = match icon.bpp {
        1 | 4 | 8 | 16 | 24 | 32 => usize::from(icon.bpp),
        _ => return None,
    };
    let color_stride = icon.bits_color.len() / height;
    if color_stride < (width * bits_per_pixel).div_ceil(8) {
        return None;
    }
    let palette = |index: u8| -> [u8; 3] {
        let offset = usize::from(index) * 4;
        icon.color_table
            .get(offset..offset + 3)
            .map_or([0, 0, 0], |bgr| [bgr[2], bgr[1], bgr[0]])
    };

    let mut rgba = vec![0; width * height * 4];
    for y in 0..height {
        let source = &icon.bits_color[(height - 1 - y) * color_stride..];
        for x in 0..width {
            let pixel = if bits_per_pixel < 8 {
                // Packed palette indexes, most significant bits first.
                let bit = x * bits_per_pixel;
                let shift = 8 - bits_per_pixel - bit % 8;
                let index = (source[bit / 8] >> shift) & ((1 << bits_per_pixel) - 1);
                let [r, g, b] = palette(index);
                [r, g, b, 0xFF]
            } else {
                let bytes = &source[x * bits_per_pixel / 8..(x + 1) * bits_per_pixel / 8];
                match *bytes {
                    [index] => {
                        let [r, g, b] = palette(index);
                        [r, g, b, 0xFF]
                    }
                    [low, high] => {
                        let value = u16::from_le_bytes([low, high]);
                        let expand = |bits: u16| {
                            let bits = u8::try_from(bits & 0x1F).unwrap_or(0);
                            (bits << 3) | (bits >> 2)
                        };
                        [expand(value >> 10), expand(value >> 5), expand(value), 0xFF]
                    }
                    [b, g, r] => [r, g, b, 0xFF],
                    [b, g, r, a] => [r, g, b, a],
                    _ => [0, 0, 0, 0],
                }
            };
            rgba[(y * width + x) * 4..(y * width + x + 1) * 4].copy_from_slice(&pixel);
        }
    }

    let has_alpha = icon.bpp == 32 && rgba.chunks_exact(4).any(|pixel| pixel[3] != 0);
    let mask_stride = icon.bits_mask.len() / height;
    if !has_alpha && width.div_ceil(8) <= mask_stride {
        for y in 0..height {
            let mask = &icon.bits_mask[(height - 1 - y) * mask_stride..];
            for x in 0..width {
                let transparent = mask[x / 8] & (0x80 >> (x % 8)) != 0;
                rgba[(y * width + x) * 4 + 3] = if transparent { 0 } else { 0xFF };
            }
        }
    }

    Some(Icon {
        width: u32::from(icon.width),
        height: u32::from(icon.height),
        rgba,
    })
}

#[cfg(test)]
mod tests {
    use ironrdp::pdu::window::{
        CachedIconInfo, NotifyIconInfoTip, NotifyIconState, WindowIcon, WindowPoint, WindowSize,
        WindowStyle,
    };

    use super::*;

    const DESKTOP: Rect = Rect {
        x: 0,
        y: 0,
        width: 1920,
        height: 1080,
    };

    fn state_order(id: u32, is_new: bool, state: WindowState) -> WindowingOrder {
        WindowingOrder::Window(WindowOrder {
            window_id: id,
            is_new,
            body: WindowOrderBody::State(Box::new(state)),
        })
    }

    fn placed(x: i32, y: i32, width: u32, height: u32) -> WindowState {
        WindowState {
            window_offset: Some(WindowPoint { x, y }),
            window_size: Some(WindowSize { width, height }),
            ..WindowState::default()
        }
    }

    #[test]
    fn resize_margins_follow_partial_orders_and_window_lifetime() {
        use ironrdp::pdu::window::ResizeMargins as Axis;

        let mut model = WindowModel::default();
        let input = model.resize_margins.clone();
        let new_window = state_order(
            1,
            true,
            WindowState {
                resize_margin_x: Some(Axis { start: 10, end: 10 }),
                ..placed(100, 50, 800, 600)
            },
        );
        model.apply(vec![
            new_window.clone(),
            state_order(
                1,
                false,
                WindowState {
                    resize_margin_y: Some(Axis { start: 0, end: 10 }),
                    ..WindowState::default()
                },
            ),
            state_order(1, false, placed(120, 60, 800, 600)),
        ]);
        assert_eq!(
            input.get(1),
            Margins {
                left: 10,
                right: 10,
                top: 0,
                bottom: 10
            }
        );
        assert_eq!(model.get(1).unwrap().frame.width, 800);
        assert_eq!(input.get(2), Margins::default());

        model.apply(vec![WindowingOrder::Window(WindowOrder {
            window_id: 1,
            is_new: false,
            body: WindowOrderBody::Deleted,
        })]);
        assert_eq!(input.get(1), Margins::default());
        model.apply(vec![new_window]);
        model.clear();
        assert_eq!(input.get(1), Margins::default());
    }

    #[test]
    fn new_window_is_upserted_and_later_orders_merge() {
        let mut model = WindowModel::default();
        let changes = model.apply(vec![state_order(
            7,
            true,
            WindowState {
                title: Some("Notepad".to_owned()),
                style: Some(WindowStyle {
                    style: 0x00C0_0000,
                    extended_style: 0x100,
                }),
                ..placed(100, 50, 800, 600)
            },
        )]);
        assert_eq!(changes, [Change::Upserted(7)]);

        let changes = model.apply(vec![state_order(7, false, placed(120, 60, 800, 600))]);
        assert_eq!(changes, [Change::Upserted(7)]);
        let window = model.get(7).unwrap();
        assert_eq!(window.title, "Notepad");
        assert_eq!(window.style, 0x00C0_0000);
        assert_eq!(
            window.frame,
            Rect {
                x: 120,
                y: 60,
                width: 800,
                height: 600
            }
        );
    }

    #[test]
    fn desktop_reset_forgets_cloaked_ids() {
        let mut model = WindowModel::default();
        model.apply(vec![state_order(42, true, placed(0, 0, 10, 10))]);
        model.set_cloaked(42, true);
        model.apply(vec![
            WindowingOrder::Desktop(DesktopOrder::NonMonitored),
            state_order(42, true, placed(0, 0, 10, 10)),
        ]);
        assert!(!model.get(42).unwrap().cloaked);
    }

    fn icon_order(window_id: u32, icon: IconSource) -> WindowingOrder {
        WindowingOrder::Window(WindowOrder {
            window_id,
            is_new: false,
            body: WindowOrderBody::Icon(WindowIcon {
                big: true,
                overlay: false,
                icon,
            }),
        })
    }

    fn inline_icon(red: u8) -> IconSource {
        IconSource::Icon(IconInfo {
            cache_id: 1,
            cache_entry: 2,
            bpp: 32,
            width: 1,
            height: 1,
            color_table: Vec::new(),
            bits_mask: vec![0; 4],
            bits_color: vec![1, 2, red, 255],
        })
    }

    fn cached_icon() -> IconSource {
        IconSource::Cached(CachedIconInfo {
            cache_id: 1,
            cache_entry: 2,
        })
    }

    #[test]
    fn cached_icons_share_pixels_until_the_entry_is_replaced() {
        let mut model = WindowModel::default();
        let changes = model.apply(vec![
            icon_order(1, inline_icon(3)),
            icon_order(2, cached_icon()),
            icon_order(3, inline_icon(4)),
            icon_order(4, cached_icon()),
        ]);
        let [
            Change::Icon { icon: first, .. },
            Change::Icon { icon: hit, .. },
            Change::Icon { icon: next, .. },
            Change::Icon { icon: new_hit, .. },
        ] = changes.as_slice()
        else {
            panic!("expected four icon changes");
        };
        assert!(Arc::ptr_eq(first, hit));
        assert!(Arc::ptr_eq(next, new_hit));
        assert_eq!(hit.rgba, [3, 2, 1, 255]);
        assert_eq!(new_hit.rgba, [4, 2, 1, 255]);
        assert_eq!(model.icon_cache_bytes, 4);
    }

    #[test]
    fn cached_icons_survive_desktop_orders_but_not_reconnects() {
        let mut model = WindowModel::default();
        model.apply(vec![
            state_order(1, true, placed(0, 0, 10, 10)),
            icon_order(1, inline_icon(3)),
            WindowingOrder::Desktop(DesktopOrder::NonMonitored),
            state_order(2, true, placed(0, 0, 10, 10)),
        ]);
        assert!(matches!(
            model.apply(vec![icon_order(2, cached_icon())]).as_slice(),
            [Change::Icon { window_id: 2, icon, .. }] if icon.rgba == [3, 2, 1, 255]
        ));
        model.clear();
        model.apply(vec![state_order(3, true, placed(0, 0, 10, 10))]);
        assert!(model.apply(vec![icon_order(3, cached_icon())]).is_empty());
    }

    #[test]
    fn notify_icons_merge_their_orders_and_leave_with_the_desktop() {
        let mut model = WindowModel::default();
        let order = |is_new, state: Option<NotifyIconState>| {
            vec![WindowingOrder::NotifyIcon(NotifyIconOrder {
                window_id: 9,
                notify_icon_id: 1,
                is_new,
                state: state.map(Box::new),
            })]
        };
        let tooltip = |text: &str| NotifyIconState {
            tooltip: Some(text.to_owned()),
            ..Default::default()
        };
        let deleted = Change::NotifyIconDeleted {
            window_id: 9,
            id: 1,
        };
        assert!(model.apply(order(false, Some(tooltip("lost")))).is_empty());
        let new = NotifyIconState {
            version: Some(4),
            icon: Some(inline_icon(3)),
            ..tooltip("Syncing")
        };
        let mut icon = NotifyIcon {
            window_id: 9,
            id: 1,
            version: 4,
            tooltip: "Syncing".to_owned(),
            icon: Some(Arc::new(Icon {
                width: 1,
                height: 1,
                rgba: vec![3, 2, 1, 255],
            })),
            hidden: false,
        };
        assert_eq!(
            model.apply(order(true, Some(new.clone()))),
            [Change::NotifyIcon(icon.clone())]
        );
        // Decoding identical pixels again does not change the tray icon.
        assert!(model.apply(order(false, Some(new.clone()))).is_empty());
        // An update leaves out what stays the same.
        icon.tooltip = "Done".to_owned();
        assert_eq!(
            model.apply(order(false, Some(tooltip("Done")))),
            [Change::NotifyIcon(icon.clone())]
        );
        assert!(model.apply(order(false, Some(tooltip("Done")))).is_empty());
        let tip = NotifyIconState {
            info_tip: Some(NotifyIconInfoTip {
                timeout: 5000,
                info_flags: 1,
                text: "All files are up to date.".to_owned(),
                title: "Sync".to_owned(),
            }),
            ..Default::default()
        };
        assert!(matches!(
            model.apply(order(false, Some(tip))).as_slice(),
            [Change::Balloon(Balloon { window_id: 9, icon_id: 1, flags: 1, title, .. })]
                if title == "Sync"
        ));
        let state = |state| NotifyIconState {
            state: Some(state),
            ..Default::default()
        };
        icon.hidden = true;
        assert_eq!(
            model.apply(order(false, Some(state(1)))),
            [Change::NotifyIcon(icon.clone())]
        );
        icon.hidden = false;
        assert!(model.apply(order(false, Some(state(1)))).is_empty());
        assert_eq!(
            model.apply(order(false, Some(state(0)))),
            [Change::NotifyIcon(icon.clone())]
        );
        assert_eq!(model.apply(order(false, None)), vec![deleted.clone()]);
        model.apply(order(true, Some(new)));
        assert_eq!(model.clear(), [deleted]);
        assert!(model.clear().is_empty());
    }

    #[test]
    fn unchanged_update_reports_nothing() {
        let mut model = WindowModel::default();
        model.apply(vec![state_order(1, true, placed(0, 0, 10, 10))]);
        assert!(
            model
                .apply(vec![state_order(1, false, placed(0, 0, 10, 10))])
                .is_empty()
        );
    }

    #[test]
    fn update_for_unknown_window_is_ignored() {
        let mut model = WindowModel::default();
        assert!(
            model
                .apply(vec![state_order(1, false, placed(0, 0, 10, 10))])
                .is_empty()
        );
        assert!(model.get(1).is_none());
    }

    #[test]
    fn delete_removes_window() {
        let mut model = WindowModel::default();
        model.apply(vec![state_order(1, true, placed(0, 0, 10, 10))]);
        let changes = model.apply(vec![WindowingOrder::Window(WindowOrder {
            window_id: 1,
            is_new: false,
            body: WindowOrderBody::Deleted,
        })]);
        assert_eq!(changes, [Change::Deleted(1)]);
        assert!(model.get(1).is_none());
    }

    #[test]
    fn owner_zero_means_no_owner() {
        let mut model = WindowModel::default();
        model.apply(vec![state_order(
            2,
            true,
            WindowState {
                owner_window_id: Some(1),
                ..placed(0, 0, 10, 10)
            },
        )]);
        assert_eq!(model.get(2).unwrap().owner_id, Some(1));
        model.apply(vec![state_order(
            2,
            false,
            WindowState {
                owner_window_id: Some(0),
                ..WindowState::default()
            },
        )]);
        assert_eq!(model.get(2).unwrap().owner_id, None);
    }

    #[test]
    fn window_without_visibility_is_shown_whole_and_clipped_to_desktop() {
        let mut model = WindowModel::default();
        // A maximized window hangs 8 pixels off every edge of the desktop.
        model.apply(vec![state_order(1, true, placed(-8, -8, 1936, 1096))]);
        assert_eq!(model.get(1).unwrap().visible_frame(&DESKTOP), Some(DESKTOP));
    }

    #[test]
    fn visibility_rects_leave_out_invisible_borders() {
        let mut model = WindowModel::default();
        // The window rectangle includes 7 pixel resize borders on the left, right and bottom.
        model.apply(vec![state_order(
            1,
            true,
            WindowState {
                visible_offset: Some(WindowPoint { x: 107, y: 50 }),
                visibility_rects: Some(vec![ExclusiveRectangle {
                    left: 0,
                    top: 0,
                    right: 786,
                    bottom: 593,
                }]),
                ..placed(100, 50, 800, 600)
            },
        )]);
        assert_eq!(
            model.get(1).unwrap().visible_frame(&DESKTOP),
            Some(Rect {
                x: 107,
                y: 50,
                width: 786,
                height: 593
            })
        );
    }

    #[test]
    fn visibility_bounds_follow_offset_only_orders_and_ignore_empty_rectangles() {
        let mut model = WindowModel::default();
        model.apply(vec![state_order(
            1,
            true,
            WindowState {
                visibility_rects: Some(vec![
                    ExclusiveRectangle {
                        left: 2,
                        top: 4,
                        right: 15,
                        bottom: 17,
                    },
                    ExclusiveRectangle {
                        left: 10,
                        top: 3,
                        right: 25,
                        bottom: 13,
                    },
                    ExclusiveRectangle {
                        left: 0,
                        top: 0,
                        right: 0,
                        bottom: 100,
                    },
                ]),
                ..placed(0, 0, 100, 100)
            },
        )]);
        model.apply(vec![state_order(
            1,
            false,
            WindowState {
                visible_offset: Some(WindowPoint { x: 10, y: 20 }),
                ..WindowState::default()
            },
        )]);
        assert_eq!(
            model.get(1).unwrap().visible_frame(&DESKTOP),
            Some(Rect {
                x: 12,
                y: 23,
                width: 23,
                height: 14
            })
        );
    }

    #[test]
    fn empty_visibility_hidden_and_minimized_windows_show_nothing() {
        let mut model = WindowModel::default();
        model.apply(vec![state_order(
            1,
            true,
            WindowState {
                visibility_rects: Some(Vec::new()),
                ..placed(100, 50, 800, 600)
            },
        )]);
        assert_eq!(model.get(1).unwrap().visible_frame(&DESKTOP), None);

        for show_state in [ShowState::Hide, ShowState::Minimized] {
            model.apply(vec![state_order(
                2,
                true,
                WindowState {
                    show_state: Some(show_state),
                    ..placed(100, 50, 800, 600)
                },
            )]);
            assert_eq!(model.get(2).unwrap().visible_frame(&DESKTOP), None);
        }
    }

    #[test]
    fn cloaked_windows_show_nothing_until_uncloaked() {
        let mut model = WindowModel::default();
        model.apply(vec![state_order(1, true, placed(100, 50, 800, 600))]);
        assert_eq!(model.set_cloaked(1, true), Some(Change::Upserted(1)));
        assert_eq!(model.get(1).unwrap().visible_frame(&DESKTOP), None);
        assert_eq!(model.set_cloaked(1, true), None);
        assert_eq!(model.set_cloaked(1, false), Some(Change::Upserted(1)));
        assert!(model.get(1).unwrap().visible_frame(&DESKTOP).is_some());

        // A cloak that comes before the window's first order still applies.
        assert_eq!(model.set_cloaked(2, true), None);
        model.apply(vec![state_order(2, true, placed(0, 0, 10, 10))]);
        assert_eq!(model.get(2).unwrap().visible_frame(&DESKTOP), None);
    }

    #[test]
    fn click_through_composition_overlays_show_nothing() {
        let mut model = WindowModel::default();
        // The Snap layouts zone, as Windows 11 sent it during a title bar drag.
        let style = |extended_style| WindowState {
            style: Some(WindowStyle {
                style: 0x9400_0000,
                extended_style,
            }),
            ..placed(0, 64, 1920, 720)
        };
        model.apply(vec![state_order(1, true, style(0x0020_00A8))]);
        assert_eq!(model.get(1).unwrap().visible_frame(&DESKTOP), None);

        // Click-through alone, or composition alone, is still shown.
        for extended_style in [0x0000_00A8, 0x0020_0088] {
            model.apply(vec![state_order(2, true, style(extended_style))]);
            assert!(model.get(2).unwrap().visible_frame(&DESKTOP).is_some());
        }
    }

    #[test]
    fn the_snap_bar_shows_nothing() {
        let mut model = WindowModel::default();
        // As Windows 11 sent it for a drag on a Mac with its Dock on the right.
        *model.work_area.lock().unwrap() = Rect {
            x: 0,
            y: 68,
            width: 3350,
            height: 2166,
        };
        let desktop = Rect {
            x: 0,
            y: 0,
            width: 3456,
            height: 2234,
        };
        let bar = WindowState {
            owner_window_id: Some(0),
            title: Some(String::new()),
            style: Some(WindowStyle {
                style: 0x8000_0000,
                extended_style: 0x0008_0088,
            }),
            ..placed(0, 68, 3350, 720)
        };
        model.apply(vec![state_order(1, true, bar.clone())]);
        assert_eq!(model.get(1).unwrap().visible_frame(&desktop), None);
        let lowered = WindowState {
            style: Some(WindowStyle {
                style: 0x8000_0000,
                extended_style: 0x0008_0080,
            }),
            ..WindowState::default()
        };
        model.apply(vec![state_order(1, false, lowered)]);
        assert_eq!(model.get(1).unwrap().visible_frame(&desktop), None);

        // Anything else with this style is an app's own.
        let owned = WindowState {
            owner_window_id: Some(7),
            ..bar.clone()
        };
        let titled = WindowState {
            title: Some("Presenting".to_owned()),
            ..bar.clone()
        };
        let placed = |x, y, width, height| WindowState {
            window_offset: Some(WindowPoint { x, y }),
            window_size: Some(WindowSize { width, height }),
            ..bar.clone()
        };
        for other in [
            owned,
            titled,
            placed(0, 68, 800, 200),
            placed(0, 68, 3350, 120),
            placed(0, 1400, 3350, 720),
            placed(0, 68, 3350, 2166),
        ] {
            model.apply(vec![state_order(2, true, other)]);
            assert!(model.get(2).unwrap().visible_frame(&desktop).is_some());
        }
    }

    #[test]
    fn rect_intersection() {
        let a = Rect {
            x: 0,
            y: 0,
            width: 10,
            height: 10,
        };
        let b = Rect {
            x: 5,
            y: -5,
            width: 10,
            height: 10,
        };
        assert_eq!(
            a.intersect(&b),
            Some(Rect {
                x: 5,
                y: 0,
                width: 5,
                height: 5
            })
        );
        let apart = Rect {
            x: 10,
            y: 0,
            width: 5,
            height: 5,
        };
        assert_eq!(a.intersect(&apart), None);
    }

    #[test]
    fn decodes_32bpp_icon_bottom_up() {
        // 1x2 icon: bottom row red, top row blue, both opaque.
        let icon = IconInfo {
            cache_entry: IconInfo::NO_CACHE_ENTRY,
            cache_id: IconInfo::NO_CACHE_ID,
            bpp: 32,
            width: 1,
            height: 2,
            color_table: Vec::new(),
            bits_mask: vec![0, 0, 0, 0, 0, 0, 0, 0],
            bits_color: vec![0, 0, 255, 255, 255, 0, 0, 255],
        };
        let decoded = decode_icon(&icon).unwrap();
        assert_eq!((decoded.width, decoded.height), (1, 2));
        assert_eq!(decoded.rgba, [0, 0, 255, 255, 255, 0, 0, 255]);
    }

    fn icon_info(bpp: u8, (width, height): (u16, u16), color: &[u8], mask: &[u8]) -> IconInfo {
        IconInfo {
            cache_entry: IconInfo::NO_CACHE_ENTRY,
            cache_id: IconInfo::NO_CACHE_ID,
            bpp,
            width,
            height,
            // Black, and one color that differs in each channel, as BGR0.
            color_table: vec![0, 0, 0, 0, 30, 20, 10, 0],
            bits_mask: mask.to_vec(),
            bits_color: color.to_vec(),
        }
    }

    #[test]
    fn decodes_every_color_depth_and_uses_the_mask_without_alpha() {
        let check = |bpp, width, color: &[u8], mask: &[u8], expected: &[u8]| {
            let decoded = decode_icon(&icon_info(bpp, (width, 1), color, mask)).unwrap();
            assert_eq!(decoded.rgba, expected, "{bpp} bits per pixel");
        };
        // The second pixel is transparent.
        let expected = [10, 20, 30, 255, 0, 0, 0, 0, 10, 20, 30, 255];
        check(4, 3, &[0x10, 0x10], &[0x40, 0], &expected);
        // An index past the palette is black.
        let expected = [10, 20, 30, 255, 0, 0, 0, 255];
        check(8, 2, &[1, 9], &[0, 0], &expected);
        let expected = [255, 0, 0, 255, 0, 0, 132, 255];
        check(16, 2, &[0x00, 0x7C, 0x10, 0x00], &[0, 0], &expected);
        check(24, 1, &[30, 20, 10, 0], &[0, 0], &[10, 20, 30, 255]);
        // Without any alpha, the mask decides.
        let expected = [10, 20, 30, 255, 1, 2, 3, 0];
        check(32, 2, &[30, 20, 10, 0, 3, 2, 1, 0], &[0x40, 0], &expected);
        // With alpha, it does not.
        check(32, 1, &[30, 20, 10, 128], &[0x80, 0], &[10, 20, 30, 128]);
    }

    #[test]
    fn decodes_monochrome_icon_rows_with_padding() {
        // Rows of nine pixels take two bytes. The bottom one comes first.
        let color = [0x00, 0x80, 0x80, 0x00];
        let mask = [0x00, 0x80, 0x00, 0x00];
        let decoded = decode_icon(&icon_info(1, (9, 2), &color, &mask)).unwrap();
        let mut expected = [0_u8, 0, 0, 255].repeat(18);
        expected[..4].copy_from_slice(&[10, 20, 30, 255]);
        expected[17 * 4..].copy_from_slice(&[10, 20, 30, 0]);
        assert_eq!(decoded.rgba, expected);
    }

    #[test]
    fn refuses_icons_without_enough_pixels() {
        for (bpp, size, color) in [
            (32, (2, 1), 4),
            (1, (9, 1), 1),
            (24, (1, 2), 5),
            (2, (1, 1), 4),
            (32, (0, 1), 4),
            (32, (1, 0), 4),
        ] {
            let icon = icon_info(bpp, size, &vec![0; color], &[]);
            assert_eq!(decode_icon(&icon), None, "{bpp} bits per pixel, {size:?}");
        }
    }

    #[test]
    fn a_full_model_takes_no_new_windows_but_still_follows_the_ones_it_has() {
        let mut model = WindowModel::default();
        let extra = MAX_WINDOWS as u32;
        let new = |id| state_order(id, true, placed(0, 0, 10, 10));
        let changes = model.apply((0..=extra).map(new).collect());
        assert_eq!(changes.len(), MAX_WINDOWS);
        assert!(model.get(extra).is_none());
        assert_eq!(model.resize_margins.entries().len(), MAX_WINDOWS);

        let changes = model.apply(vec![state_order(0, false, placed(5, 5, 10, 10))]);
        assert_eq!(changes, [Change::Upserted(0)]);

        // One that closes makes room.
        model.apply(vec![WindowingOrder::Window(WindowOrder {
            window_id: 0,
            is_new: false,
            body: WindowOrderBody::Deleted,
        })]);
        assert_eq!(model.apply(vec![new(extra)]), [Change::Upserted(extra)]);
    }

    #[test]
    fn a_full_model_takes_no_new_notify_icons() {
        let mut model = WindowModel::default();
        let orders = (0..=MAX_NOTIFY_ICONS as u32).map(|id| {
            WindowingOrder::NotifyIcon(NotifyIconOrder {
                window_id: 9,
                notify_icon_id: id,
                is_new: true,
                state: Some(Box::default()),
            })
        });
        assert_eq!(model.apply(orders.collect()).len(), MAX_NOTIFY_ICONS);
        assert_eq!(model.clear().len(), MAX_NOTIFY_ICONS);
    }
}
