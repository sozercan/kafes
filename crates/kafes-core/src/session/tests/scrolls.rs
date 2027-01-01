use ironrdp::core::encode_vec;
use ironrdp::dvc::DvcProcessor as _;
use ironrdp::graphics::zgfx::wrap_uncompressed;
use ironrdp_egfx::client::{GraphicsPipelineClient, GraphicsPipelineHandler};
use ironrdp_egfx::pdu::{
    CapabilitiesConfirmPdu, CapabilitiesV8Flags, CapabilitySet, Codec1Type, Color,
    CreateSurfacePdu, EndFramePdu, GfxPdu, MapSurfaceToWindowPdu, PixelFormat, Point,
    ResetGraphicsPdu, SolidFillPdu, SurfaceToSurfacePdu, WireToSurface1Pdu,
};

use super::*;

struct Handler;
impl GraphicsPipelineHandler for Handler {}

// A synthetic WindowUpdate cannot offer a subscription. Feed real frames to the
// compositor so that retaining or dropping the router's handle changes the output.
fn frames() -> impl FnMut(Vec<GfxPdu>) -> Vec<WindowUpdate> {
    let mut client = GraphicsPipelineClient::new(Box::new(Handler), None);
    let mut frame_id = 0;
    move |mut commands| {
        frame_id += 1;
        commands.push(GfxPdu::EndFrame(EndFramePdu { frame_id }));
        for command in commands {
            let encoded = wrap_uncompressed(&encode_vec(&command).unwrap());
            client.process(0, &encoded).unwrap();
        }
        client.drain_window_updates()
    }
}

fn scroll(from: u16, to: u16) -> GfxPdu {
    GfxPdu::SurfaceToSurface(SurfaceToSurfacePdu {
        source_surface_id: 1,
        destination_surface_id: 1,
        source_rectangle: ExclusiveRectangle {
            left: 4,
            top: from,
            right: 252,
            bottom: from + 240,
        },
        destination_points: vec![Point { x: 4, y: to }],
    })
}

fn full_paint(events: Vec<Seen>) -> Vec<u8> {
    assert_eq!(events.len(), 1);
    let Seen::Pixels {
        id: 7,
        content: (256, 256),
        region,
        bgra,
    } = events.into_iter().next().unwrap()
    else {
        panic!("expected a full paint");
    };
    assert_eq!(region, rect(0, 0, 256, 256));
    bgra
}

fn apply_scroll(bitmap: &mut [u8], event: &Seen, from: u16, to: u16) {
    let Seen::Scroll {
        id: 7,
        content: (256, 256),
        region,
        rows,
    } = event
    else {
        panic!("expected a scroll");
    };
    assert_eq!(*region, rect(4, i32::from(to), 248, 240));
    assert!(rows.iter().copied().eq(from..from + 240));
    // All source rows belong to the same pre-scroll bitmap, even on overlap.
    let previous = bitmap.to_vec();
    let offset = |y: usize| (y * 256 + region.x as usize) * 4;
    let width = region.width as usize * 4;
    for (index, &row) in rows.iter().enumerate() {
        let src = offset(usize::from(row));
        let dst = offset(region.y as usize + index);
        bitmap[dst..dst + width].copy_from_slice(&previous[src..src + width]);
    }
}

#[tokio::test]
async fn retained_scrolls_preserve_pixels_and_order_across_remap_and_reconnect() {
    let mut frame = frames();
    let map = GfxPdu::MapSurfaceToWindow(MapSurfaceToWindowPdu {
        surface_id: 1,
        window_id: 7,
        mapped_width: 256,
        mapped_height: 256,
    });
    let original: Vec<u8> = (0..=255u8)
        .flat_map(|y| [y, 1, 2, 255].repeat(256))
        .collect();
    let mut initial = frame(vec![
        GfxPdu::CapabilitiesConfirm(CapabilitiesConfirmPdu::from_typed(&CapabilitySet::V8 {
            flags: CapabilitiesV8Flags::empty(),
        })),
        GfxPdu::CreateSurface(CreateSurfacePdu {
            surface_id: 1,
            width: 256,
            height: 256,
            pixel_format: PixelFormat::XRgb,
        }),
        map.clone(),
        GfxPdu::WireToSurface1(WireToSurface1Pdu {
            surface_id: 1,
            codec_id: Codec1Type::Uncompressed,
            pixel_format: PixelFormat::XRgb,
            destination_rectangle: ExclusiveRectangle {
                left: 0,
                top: 0,
                right: 256,
                bottom: 256,
            },
            bitmap_data: original.clone(),
        }),
    ]);
    let bounds = rect(0, 0, 256, 256);
    let recorder = Recorder::default();
    let mut router = Router::new(bounds, false, recorder.clone());
    let changes = router.model.apply(vec![window_order(7, true, bounds)]);
    router.apply_changes(changes);
    recorder.take();
    router.surface_updates(&mut initial);
    let mut retained = full_paint(recorder.take());
    assert!(retained == original);

    // The second overlapping copy must carry the pixel corrected after the first.
    let correction = GfxPdu::SolidFill(SolidFillPdu {
        surface_id: 1,
        fill_pixel: Color {
            r: 10,
            g: 20,
            b: 30,
            xa: 255,
        },
        rectangles: vec![ExclusiveRectangle {
            left: 6,
            top: 20,
            right: 7,
            bottom: 21,
        }],
    });
    let mut updates = frame(vec![scroll(0, 8), correction]);
    updates.extend(frame(vec![scroll(8, 0)]));
    router.surface_updates(&mut updates);
    let events = recorder.take();
    assert_eq!(events.len(), 3);
    apply_scroll(&mut retained, &events[0], 0, 8);
    let Seen::Pixels {
        id: 7,
        content: (256, 256),
        region,
        bgra,
    } = &events[1]
    else {
        panic!("expected a correction between copies");
    };
    assert_eq!(*region, rect(6, 20, 1, 1));
    assert_eq!(bgra, &[30, 20, 10, 255]);
    let pixel = (20 * 256 + 6) * 4;
    retained[pixel..pixel + 4].copy_from_slice(bgra);
    apply_scroll(&mut retained, &events[2], 8, 0);

    // ResetGraphics keeps surfaces. Remapping invalidates the old subscription.
    // Compare the reconstructed bitmap with the compositor's fresh full paint.
    let mut repaint = frame(vec![
        GfxPdu::ResetGraphics(ResetGraphicsPdu {
            width: 800,
            height: 600,
            monitors: vec![],
        }),
        map,
    ]);
    let mut fallback = frame(vec![scroll(0, 8)]);
    assert_eq!(fallback.len(), 1);
    assert!(!fallback[0].data.is_empty());
    router.surface_updates(&mut repaint);
    assert!(full_paint(recorder.take()) == retained);
    router.surface_updates(&mut fallback);
    assert!(matches!(recorder.take().as_slice(), [Seen::Pixels { .. }]));
    let queued = frame(vec![scroll(8, 0)]);
    assert_eq!(queued.len(), 1);
    assert!(!queued[0].scroll_rows.is_empty());

    // A queued copy for the old window must not reach a reused ID after reconnect.
    let (tx, rx) = output_channel(4);
    let (response, decision) = tokio::sync::oneshot::channel();
    tx.try_send(RdpOutputEvent::AutoReconnecting {
        disconnect_reason: 0,
        attempt: 1,
        maximum_attempts: 2,
        response,
    })
    .unwrap();
    tx.try_send(RdpOutputEvent::AutoReconnected).unwrap();
    tx.try_send(RdpOutputEvent::WindowingOrders(vec![window_order(
        7, true, bounds,
    )]))
    .unwrap();
    tx.try_send(RdpOutputEvent::WindowSurfaceUpdates(queued))
        .unwrap();
    drop(tx);
    pump(
        rx,
        router,
        Some(TrustGuard::new(ServerTrust::FirstUse)),
        online(),
    )
    .await;
    assert_eq!(decision.await.unwrap(), AutoReconnectDecision::Continue);
    assert_eq!(
        recorder.take(),
        [
            Seen::Upserted(7, Some(bounds)),
            Seen::Frame(true),
            Seen::Frame(false)
        ]
    );
}
