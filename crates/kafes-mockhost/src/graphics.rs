//! Per-window graphics for the mock host. The display task owns all surface state.
//! RAIL, input, and EGFX callbacks only wake it, including when an acknowledgement
//! makes room to finish a paint that did not fit in the previous batch.

use std::collections::BTreeMap;
use std::sync::Arc;

use ironrdp_egfx::pdu::{CapabilitiesAdvertisePdu, CapabilitySet, PixelFormat};
use ironrdp_egfx::server::{GraphicsPipelineHandler, GraphicsPipelineServer};
use ironrdp_pdu::geometry::ExclusiveRectangle;
use ironrdp_server::{
    DisplayUpdate, EgfxServerMessage, GfxContext, GfxServerFactory, GfxServerHandle,
    RdpServerDisplayUpdates, ServerError, ServerErrorExt, ServerEvent, ServerEventSender,
    ServerResult,
};
use tokio::sync::{Notify, mpsc};

use super::{MockWindow, SharedDesk, TITLE_BAR_HEIGHT};

#[derive(Clone)]
pub(super) struct Factory(pub Arc<Notify>);

impl ServerEventSender for Factory {
    fn set_sender(&mut self, _: mpsc::UnboundedSender<ServerEvent>) {}
}

impl GfxServerFactory for Factory {
    fn build_gfx_handler(&self, _: GfxContext) -> Box<dyn GraphicsPipelineHandler> {
        Box::new(self.clone())
    }
}

impl GraphicsPipelineHandler for Factory {
    fn capabilities_advertise(&mut self, _: &CapabilitiesAdvertisePdu) {}

    fn on_ready(&mut self, _: &CapabilitySet) {
        self.0.notify_one();
    }

    fn on_frame_ack(&mut self, _: u32, _: u32, _: u32) {
        self.0.notify_one();
    }
}

pub(super) struct Updates {
    desk: SharedDesk,
    wake: Arc<Notify>,
    handle: GfxServerHandle,
    surfaces: BTreeMap<u32, Surface>,
}

impl Updates {
    pub(super) fn new(desk: SharedDesk, wake: Arc<Notify>, handle: GfxServerHandle) -> Self {
        Self {
            desk,
            wake,
            handle,
            surfaces: BTreeMap::new(),
        }
    }

    fn flush(&mut self) -> ServerResult<()> {
        let desk = self.desk.lock().expect("desk lock");
        let mut gfx = self.handle.lock().expect("graphics lock");
        // Either channel may finish its handshake first. Send the window orders
        // before any surface referencing them, including when reconnecting.
        if !desk.announced || !gfx.is_ready() {
            return Ok(());
        }
        let channel = gfx.channel_id().expect("ready channel");
        gfx.set_output_dimensions(desk.size.0, desk.size.1);

        // Exercise a full graphics reset on resize. The desktop size is unchanged,
        // but every mapping, including those of other windows, must be restored.
        if desk.windows.iter().any(|w| {
            self.surfaces
                .get(&w.id)
                .is_some_and(|s| s.size != (w.width, w.height))
        }) {
            gfx.resize(desk.size.0, desk.size.1);
            self.surfaces.clear();
        }
        self.surfaces.retain(|id, surface| {
            if !desk.windows.iter().any(|w| w.id == *id) {
                gfx.delete_surface(surface.id);
                return false;
            }
            gfx.get_surface(surface.id).is_some()
        });
        for window in &desk.windows {
            if gfx.should_backpressure() {
                break;
            }
            let surface = self.surfaces.entry(window.id).or_insert_with(|| {
                let id = gfx
                    .create_surface_with_format(
                        window.width as u16,
                        window.height as u16,
                        PixelFormat::ARgb,
                    )
                    .expect("ready graphics pipeline");
                assert!(gfx.map_surface_to_window(
                    id,
                    window.id.into(),
                    window.width,
                    window.height
                ));
                Surface {
                    id,
                    size: (window.width, window.height),
                    painted: None,
                    next_row: 0,
                    alpha_row: 0,
                }
            });
            surface.paint(&mut gfx, window, desk.active == Some(window.id))?;
        }
        let output = gfx.drain_output();
        if !output.is_empty() {
            let messages = ironrdp_dvc::encode_dvc_messages(
                channel,
                output,
                ironrdp_svc::ChannelFlags::empty(),
            )
            .map_err(ServerError::encode)?;
            let _ = desk
                .events
                .send(ServerEvent::Egfx(EgfxServerMessage::SendMessages {
                    messages,
                }));
        }
        Ok(())
    }
}

#[async_trait::async_trait]
impl RdpServerDisplayUpdates for Updates {
    async fn next_update(&mut self) -> ServerResult<Option<DisplayUpdate>> {
        // EGFX updates are server events, not bitmap display updates.
        loop {
            self.wake.notified().await;
            self.flush()?;
        }
    }
}

#[derive(PartialEq, Eq)]
struct Paint {
    active: bool,
    color: usize,
    keys: u32,
}

struct Surface {
    id: u16,
    size: (u32, u32),
    painted: Option<Paint>,
    next_row: u16,
    alpha_row: u16,
}

impl Surface {
    fn paint(
        &mut self,
        gfx: &mut GraphicsPipelineServer,
        window: &MockWindow,
        active: bool,
    ) -> ServerResult<()> {
        let (width, height) = (window.width as u16, window.height as u16);
        let paint = Paint {
            active,
            color: window.color,
            keys: window.key_presses,
        };
        // A single keystroke changes just one square. Later color frames keep
        // the Alpha codec's plane, which is independent of content and focus.
        if let Some(previous) = &self.painted
            && previous.active == active
            && previous.color == paint.color
            && paint.keys == previous.keys + 1
            && self.next_row == height
        {
            let left = (12 + 16 * (previous.keys % window.columns())) as u16;
            let top = TITLE_BAR_HEIGHT as u32 + 12 + 16 * (previous.keys / window.columns());
            if top < u32::from(height) {
                let top = top as u16;
                let region = ExclusiveRectangle {
                    left,
                    top,
                    right: (left + 12).min(width),
                    bottom: (top + 12).min(height),
                };
                self.send_color(gfx, window, active, region)?;
            }
            self.painted = Some(paint);
        } else if self.painted.as_ref() != Some(&paint) {
            self.next_row = 0;
            self.painted = Some(paint);
        }

        // Bound each uncompressed color frame to 2 MiB, even when maximized.
        let strip = |top: u16| ExclusiveRectangle {
            left: 0,
            top,
            right: width,
            bottom: (u32::from(top) + (512 * 1024) / u32::from(width)).min(height.into()) as u16,
        };
        while self.next_row < height && !gfx.should_backpressure() {
            let region = strip(self.next_row);
            self.next_row = region.bottom;
            self.send_color(gfx, window, active, region)?;
        }
        while self.alpha_row < height && !gfx.should_backpressure() {
            let region = strip(self.alpha_row);
            let mut alpha = vec![255; usize::from(width) * usize::from(region.bottom - region.top)];
            for (y, row) in
                (region.top..region.bottom).zip(alpha.chunks_exact_mut(usize::from(width)))
            {
                if y == 0 || y == height - 1 {
                    row.fill(128);
                } else {
                    row[0] = 128;
                    row[usize::from(width - 1)] = 128;
                }
            }
            self.alpha_row = region.bottom;
            gfx.try_send_alpha_region(self.id, &alpha, region, 0)
                .map_err(|e| ServerError::custom("paint mock opacity", e))?;
        }
        Ok(())
    }

    fn send_color(
        &self,
        gfx: &mut GraphicsPipelineServer,
        window: &MockWindow,
        active: bool,
        region: ExclusiveRectangle,
    ) -> ServerResult<()> {
        let mut pixels = Vec::with_capacity(
            usize::from(region.right - region.left) * usize::from(region.bottom - region.top) * 4,
        );
        for y in region.top..region.bottom {
            for x in region.left..region.right {
                pixels.extend_from_slice(&window.pixel(x.into(), y.into(), active).to_le_bytes());
            }
        }
        gfx.try_send_uncompressed_region(self.id, &pixels, region, 0)
            .map_err(|e| ServerError::custom("paint mock window", e))?;
        Ok(())
    }
}
