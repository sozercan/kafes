//! The Mac's camera, and its screen as another camera, each of them opt-in.
//! Windows requests individual compressed pictures on whichever device
//! channel it opened for the stream.

use std::ffi::c_void;
use std::ptr::NonNull;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use ironrdp::client::rdp::RdpInputSender;
use ironrdp_dvc::DrdynvcClient;
use ironrdp_pdu::pdu_other_err;
use ironrdp_rdpecam::{
    CameraBackend, CameraRedirectionSession, DeviceDescriptor, ENUMERATION_CHANNEL_NAME, ErrorCode,
    MediaFormat, MediaType, RedirectedDevice, SampleDelivery, SampleSink, StartStreamInfo,
    StreamDescription,
};
use tokio::sync::{Notify, Semaphore};

type Deliver = unsafe extern "C" fn(*mut c_void, *const u8, usize) -> bool;
#[cfg(test)]
use tests::{
    kafes_camera_authorized, kafes_camera_full_hd, kafes_camera_look, kafes_camera_request,
    kafes_camera_start, kafes_camera_stop, kafes_screen_available, kafes_screen_forget,
};
#[cfg(not(test))]
unsafe extern "C" {
    fn kafes_camera_authorized() -> bool;
    fn kafes_camera_full_hd() -> bool;
    fn kafes_camera_look();
    fn kafes_screen_available() -> bool;
    fn kafes_screen_forget();
    fn kafes_camera_start(
        context: *mut c_void,
        pending: unsafe extern "C" fn(*mut c_void) -> bool,
        deliver: Deliver,
        release: unsafe extern "C" fn(*mut c_void),
        width: i32,
        height: i32,
        screen: bool,
    ) -> *mut c_void;
    fn kafes_camera_request(camera: *mut c_void);
    fn kafes_camera_stop(camera: *mut c_void);
}

const fn format(width: u32, height: u32) -> MediaType {
    MediaType {
        format: MediaFormat::H264,
        width,
        height,
        frame_rate_numerator: 30,
        frame_rate_denominator: 1,
        pixel_aspect_ratio_numerator: 1,
        pixel_aspect_ratio_denominator: 1,
        flags: MediaType::DECODING_REQUIRED,
    }
}

const HD: MediaType = format(1280, 720);
const FULL_HD: MediaType = format(1920, 1080);

#[derive(Clone, Copy, PartialEq, Eq)]
enum Source {
    Camera,
    Screen,
}

impl Source {
    fn descriptor(self) -> DeviceDescriptor {
        let (name, channel) = match self {
            Self::Camera if cfg!(target_os = "ios") => ("Kafes Camera", "RDCamera_Device_0"),
            Self::Camera => ("Mac Camera", "RDCamera_Device_0"),
            Self::Screen if cfg!(target_os = "ios") => ("Kafes Screen", "RDCamera_Device_1"),
            Self::Screen => ("Mac Screen", "RDCamera_Device_1"),
        };
        DeviceDescriptor::new(name.into(), channel.into()).expect("valid camera descriptor")
    }

    fn is_available(self) -> bool {
        // SAFETY: Both only look something up. Device discovery runs on the camera queue.
        match self {
            Self::Camera => unsafe { kafes_camera_authorized() },
            Self::Screen => unsafe { kafes_screen_available() },
        }
    }
}

pub(crate) fn attach(
    channels: &mut DrdynvcClient,
    sender: &RdpInputSender,
    camera: bool,
    screen: bool,
) {
    let session = CameraRedirectionSession::new();
    let mut devices = Vec::new();
    for (source, wanted) in [(Source::Camera, camera), (Source::Screen, screen)] {
        if !wanted {
            continue;
        }
        if !source.is_available() {
            tracing::warn!(
                screen = source == Source::Screen,
                "Camera access was not granted"
            );
            continue;
        }
        if source == Source::Camera {
            // SAFETY: This only starts a look at the camera, so that Windows gets the right
            // sizes later.
            unsafe { kafes_camera_look() };
        } else {
            // SAFETY: This only queues the change. What the user picked was for the last
            // connection, which can have been to another PC.
            unsafe { kafes_screen_forget() };
        }
        let device = session
            .select_device(source.descriptor())
            .expect("unique camera");
        channels.attach_listener(listener(&device, sender.clone(), source));
        devices.push(device);
    }
    if devices.is_empty() {
        return;
    }
    channels.attach_dynamic_channel_factory(ENUMERATION_CHANNEL_NAME, move || {
        session
            .enumeration_client(devices.clone())
            .expect("a few selected cameras")
    });
}

fn listener(
    device: &RedirectedDevice,
    sender: RdpInputSender,
    source: Source,
) -> ironrdp_rdpecam::DeviceChannelListener<Camera> {
    let slot = Arc::new(Semaphore::new(1));
    let capture_slot = slot.clone();
    device.listener_with_requests(
        move || {
            Some(Camera {
                source,
                slot: capture_slot.clone(),
                stream: None,
            })
        },
        move |request, messages| {
            // Keep at most one encoded frame waiting on the session. Error
            // replies can also be produced while a frame is queued.
            let permit = slot.clone().try_acquire_owned().ok();
            sender
                .try_send_dvc(request.channel_id(), messages, move || {
                    drop(permit);
                    request.is_current()
                })
                .map_err(|_| pdu_other_err!("queue camera response"))
        },
    )
}

struct Camera {
    source: Source,
    slot: Arc<Semaphore>,
    stream: Option<Stream>,
}

struct Stream {
    handle: NonNull<c_void>,
    format: MediaType,
    context: Arc<Context>,
    failures: tokio::task::JoinHandle<()>,
}

// SAFETY: Request and stop only enqueue work on the camera's serial queues.
// The stream owns the handle until drop, which returns it exactly once.
unsafe impl Send for Stream {}

impl Drop for Stream {
    fn drop(&mut self) {
        let pictures = self.context.sent.load(Ordering::Relaxed);
        let dropped = self.context.dropped.load(Ordering::Relaxed);
        let kilobytes = self.context.bytes.load(Ordering::Relaxed) / 1000;
        tracing::info!(pictures, dropped, kilobytes, "Camera stream stopped");
        self.failures.abort();
        // SAFETY: Each retained native handle is returned exactly once.
        unsafe { kafes_camera_stop(self.handle.as_ptr()) };
    }
}

struct Context {
    sink: SampleSink,
    slot: Arc<Semaphore>,
    failed: Notify,
    requested: Notify,
    #[cfg(test)]
    native_requests: AtomicU64,
    sent: AtomicU64,
    /// Pictures encoded for a request that the session queue then had no room for.
    dropped: AtomicU64,
    bytes: AtomicU64,
}

impl Context {
    async fn report_failure(self: Arc<Self>) {
        // Failure may precede the first request. If the queue is full, no
        // further capture callbacks will arrive to retry the error response.
        self.failed.notified().await;
        loop {
            match self.sink.send_error(0, ErrorCode::Unexpected) {
                SampleDelivery::NotRequested => self.requested.notified().await,
                SampleDelivery::Failed => tokio::time::sleep(Duration::from_millis(10)).await,
                SampleDelivery::Sent => continue,
                SampleDelivery::Stopped | SampleDelivery::Rejected => return,
            }
        }
    }
}

unsafe extern "C" fn pending(context: *mut c_void) -> bool {
    // SAFETY: Native capture owns a strong reference until release.
    let ctx = unsafe { &*context.cast::<Context>() };
    ctx.sink.is_active() && ctx.slot.available_permits() != 0 && ctx.sink.pending_requests(0) != 0
}

unsafe extern "C" fn deliver(context: *mut c_void, bytes: *const u8, len: usize) -> bool {
    // SAFETY: Same ownership as pending. NULL signals native capture failure.
    let ctx = unsafe { &*context.cast::<Context>() };
    if bytes.is_null() {
        ctx.failed.notify_one();
        tracing::warn!("Camera capture stopped unexpectedly");
        return false;
    }
    // SAFETY: The encoder retains its buffer for the duration of this call.
    let sample = unsafe { std::slice::from_raw_parts(bytes, len) };
    // If the session queue was full, IronRDP retains the request and the
    // encoder sends a keyframe next to avoid a broken reference chain.
    let sent = ctx.sink.send_sample(0, sample.to_vec()) == SampleDelivery::Sent;
    if !sent {
        ctx.dropped.fetch_add(1, Ordering::Relaxed);
        return false;
    }
    ctx.bytes.fetch_add(len as u64, Ordering::Relaxed);
    if ctx.sent.fetch_add(1, Ordering::Relaxed) == 0 {
        tracing::info!(bytes = len, "Camera sent its first picture");
    }
    true
}

unsafe extern "C" fn release(context: *mut c_void) {
    // SAFETY: Native code calls this exactly once after the final callback,
    // including when it rejects the start synchronously.
    drop(unsafe { Arc::from_raw(context.cast::<Context>()) });
}

impl CameraBackend for Camera {
    fn activate(&mut self) -> Result<(), ErrorCode> {
        // The permission may have changed since enumeration.
        if self.source.is_available() {
            Ok(())
        } else {
            Err(ErrorCode::NotInitialized)
        }
    }

    fn deactivate(&mut self) -> Result<(), ErrorCode> {
        self.stop_streams()
    }

    fn streams(&mut self) -> Result<Vec<StreamDescription>, ErrorCode> {
        Ok(vec![StreamDescription::color(true, false)])
    }

    fn media_types(&mut self, index: u8) -> Result<Vec<MediaType>, ErrorCode> {
        if index != 0 {
            return Err(ErrorCode::InvalidStreamNumber);
        }
        // SAFETY: This only reads what the last look at the camera found, or waits a moment for
        // the first one.
        let full_hd = self.source == Source::Screen || unsafe { kafes_camera_full_hd() };
        Ok(if full_hd { vec![FULL_HD, HD] } else { vec![HD] })
    }

    fn current_media_type(&mut self, index: u8) -> Result<MediaType, ErrorCode> {
        Ok(match &self.stream {
            Some(stream) if index == 0 => stream.format,
            _ => self.media_types(index)?[0],
        })
    }

    fn start_streams(
        &mut self,
        streams: &[StartStreamInfo],
        sink: SampleSink,
    ) -> Result<(), ErrorCode> {
        // The camera may have changed since Windows read the list. Its picture is scaled to fit.
        let format = match streams {
            [stream] if stream.stream_index == 0 && [HD, FULL_HD].contains(&stream.media_type) => {
                stream.media_type
            }
            _ => return Err(ErrorCode::InvalidMediaType),
        };
        let context = Arc::new(Context {
            sink,
            slot: self.slot.clone(),
            failed: Notify::new(),
            requested: Notify::new(),
            #[cfg(test)]
            native_requests: AtomicU64::new(0),
            sent: AtomicU64::new(0),
            dropped: AtomicU64::new(0),
            bytes: AtomicU64::new(0),
        });
        let raw = Arc::into_raw(context.clone()).cast_mut().cast();
        // SAFETY: The context is thread-safe and the native stream takes one
        // strong reference, regardless of whether it accepts this request.
        let handle = unsafe {
            kafes_camera_start(
                raw,
                pending,
                deliver,
                release,
                format.width as i32,
                format.height as i32,
                self.source == Source::Screen,
            )
        };
        let handle = NonNull::new(handle).ok_or(ErrorCode::NotInitialized)?;
        tracing::info!(
            screen = self.source == Source::Screen,
            height = format.height,
            "Camera stream requested"
        );
        let failures = tokio::spawn(context.clone().report_failure());
        self.stream = Some(Stream {
            handle,
            format,
            context,
            failures,
        });
        Ok(())
    }

    fn sample_requested(&mut self, _: u8) {
        if let Some(stream) = &self.stream {
            // SAFETY: The stream owns the handle. Encoding runs off the session thread.
            unsafe { kafes_camera_request(stream.handle.as_ptr()) };
            stream.context.requested.notify_one();
        }
    }

    fn stop_streams(&mut self) -> Result<(), ErrorCode> {
        self.shutdown();
        Ok(())
    }

    fn shutdown(&mut self) {
        self.stream = None;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironrdp::client::rdp::RdpInputEvent;
    use ironrdp_core::encode_vec;
    use ironrdp_dvc::{DvcChannelListener, DvcProcessor};
    use ironrdp_rdpecam::DeviceClient;
    use ironrdp_rdpecam::pdu::{DeviceMessage, DevicePdu, EnumerationPdu};
    use ironrdp_rdpecam::{DesiredCameraFormat, DeviceServer, ProtocolVersion};
    use std::sync::Mutex;

    // Stand in for the physical device only. Keep the real request, enqueue,
    // failure reporting and stream teardown paths. The encoder test below
    // uses VideoToolbox directly on synthetic input.
    pub(super) unsafe fn kafes_camera_authorized() -> bool {
        true
    }

    pub(super) unsafe fn kafes_screen_available() -> bool {
        true
    }

    pub(super) unsafe fn kafes_screen_forget() {}

    pub(super) unsafe fn kafes_camera_look() {}

    pub(super) unsafe fn kafes_camera_full_hd() -> bool {
        true
    }

    pub(super) unsafe fn kafes_camera_start(
        context: *mut c_void,
        _: unsafe extern "C" fn(*mut c_void) -> bool,
        _: Deliver,
        _: unsafe extern "C" fn(*mut c_void),
        _: i32,
        _: i32,
        _: bool,
    ) -> *mut c_void {
        context
    }

    pub(super) unsafe fn kafes_camera_request(handle: *mut c_void) {
        // SAFETY: The mock start returns the retained context as its handle until stop.
        let context = unsafe { &*handle.cast::<Context>() };
        context.native_requests.fetch_add(1, Ordering::Relaxed);
    }

    pub(super) unsafe fn kafes_camera_stop(handle: *mut c_void) {
        // SAFETY: The test handle owns the reference passed to start.
        unsafe { release(handle) };
    }

    #[tokio::test]
    async fn camera_obeys_sample_credits_and_retries_failure_after_queue_pressure() {
        let version = ProtocolVersion::V2;
        let session = CameraRedirectionSession::new();
        let device = session.select_device(Source::Camera.descriptor()).unwrap();
        let mut enumeration = session.enumeration_client(vec![device.clone()]).unwrap();
        enumeration.start(1).unwrap();
        let reply = encode_vec(&EnumerationPdu::SelectVersionResponse(version)).unwrap();
        enumeration.process(1, &reply).unwrap();

        let (sender, mut queue) = RdpInputSender::channel(1);
        let mut channel = listener(&device, sender.clone(), Source::Camera)
            .create(2)
            .unwrap();
        channel.start(2).unwrap();
        let mut send = |pdu| {
            let bytes = encode_vec(&DeviceMessage::new(version, pdu)).unwrap();
            channel.process(2, &bytes).unwrap()
        };
        send(DevicePdu::ActivateDeviceRequest);
        send(DevicePdu::StartStreamsRequest(vec![StartStreamInfo {
            stream_index: 0,
            media_type: HD,
        }]));
        let weak = channel
            .as_any()
            .downcast_ref::<DeviceClient<Camera>>()
            .unwrap()
            .with_backend(|camera| Arc::downgrade(&camera.stream.as_ref().unwrap().context))
            .unwrap();
        let context = weak.upgrade().unwrap();
        let raw = Arc::as_ptr(&context).cast_mut().cast();
        let sample = [0, 0, 0, 1, 0x65, 0x22];
        // SAFETY: The mock holds the context through close and the frame
        // buffer remains valid throughout each callback.
        let ready = || unsafe { pending(raw) };
        let offer = || unsafe { deliver(raw, sample.as_ptr(), sample.len()) };
        assert!(!ready());
        let request =
            encode_vec(&DeviceMessage::new(version, DevicePdu::SampleRequest(0))).unwrap();
        assert_eq!(context.native_requests.load(Ordering::Relaxed), 0);
        for count in 1..=2 {
            assert!(channel.process(2, &request).unwrap().is_empty());
            assert_eq!(context.native_requests.load(Ordering::Relaxed), count);
        }
        assert!(ready());
        sender.try_send(RdpInputEvent::Close).unwrap();
        assert!(!offer());
        drop(queue.try_recv().unwrap());
        assert!(offer());
        assert!(!ready(), "only one frame may wait for the session");
        drop(queue.try_recv().unwrap());
        assert!(ready(), "a rejected frame must not consume a credit");

        sender.try_send(RdpInputEvent::Close).unwrap();
        // SAFETY: A null sample reports a device failure before channel close.
        unsafe { deliver(raw, std::ptr::null(), 0) };
        tokio::task::yield_now().await;
        drop(queue.try_recv().unwrap());
        let error = tokio::time::timeout(Duration::from_secs(2), queue.recv())
            .await
            .unwrap();
        assert!(matches!(
            error,
            Some(RdpInputEvent::SendDvcInstanceMessages(_))
        ));
        drop(context);
        channel.close(2);
        tokio::task::yield_now().await;
        assert!(weak.upgrade().is_none());
    }

    unsafe extern "C" {
        fn kafes_camera_test_recent_frame() -> bool;
        #[cfg(target_os = "macos")]
        fn kafes_screen_test_repeat(
            context: *mut c_void,
            pending: unsafe extern "C" fn(*mut c_void) -> bool,
            deliver: Deliver,
            width: i32,
            height: i32,
        ) -> i32;
        fn kafes_camera_test_encode(
            context: *mut c_void,
            deliver: Deliver,
            width: usize,
            height: usize,
            output_width: i32,
            output_height: i32,
            ends: bool,
        ) -> i32;
    }

    #[test]
    fn camera_only_reuses_the_latest_fresh_capture_once_while_streaming() {
        // SAFETY: The native probe owns its synthetic inputs and uses no physical devices.
        assert!(unsafe { kafes_camera_test_recent_frame() });
    }

    unsafe extern "C" fn collect(raw: *mut c_void, bytes: *const u8, len: usize) -> bool {
        // SAFETY: The synchronous probe serially offers each owned test buffer.
        let frames = unsafe { &mut *raw.cast::<Vec<Vec<u8>>>() };
        frames.push(unsafe { std::slice::from_raw_parts(bytes, len) }.to_vec());
        frames.len() != 2
    }

    #[test]
    fn camera_recovers_with_a_decodable_keyframe_after_a_dropped_sample() {
        assert_decodable(1280, 720, HD);
        assert_decodable(1920, 1080, FULL_HD);
    }

    #[test]
    fn screen_that_ended_during_encoding_is_not_sent() {
        let mut frames: Vec<Vec<u8>> = Vec::new();
        // SAFETY: The probe uses synthetic NV12 frames and does not retain the pointer.
        let status = unsafe {
            kafes_camera_test_encode(
                (&raw mut frames).cast(),
                collect,
                1280,
                720,
                HD.width as i32,
                HD.height as i32,
                true,
            )
        };
        if status == 1 {
            return; // No hardware encoder on this Mac.
        }
        assert_eq!(status, 0);
        assert_eq!(frames.len(), 2, "the second of three is missing");
        // The next one needs no other: it has its parameter sets, and is a keyframe.
        for nal in [7, 8, 5] {
            assert!(
                frames[1]
                    .windows(5)
                    .any(|part| part[..4] == [0, 0, 0, 1] && part[4] & 31 == nal),
                "missing NAL {nal}"
            );
        }
    }

    // The built-in camera of a MacBook Pro delivered 1920x1080 under the 720p preset.
    #[test]
    fn camera_fits_other_picture_sizes_to_the_requested_one() {
        assert_decodable(1920, 1080, HD);
        assert_decodable(640, 480, HD);
        assert_decodable(1280, 720, FULL_HD);
    }

    /// The pictures that the session took, and how many more it has no room for.
    #[cfg(target_os = "macos")]
    type Screen = (Vec<Vec<u8>>, usize);

    #[cfg(target_os = "macos")]
    unsafe extern "C" fn wants_two(raw: *mut c_void) -> bool {
        // SAFETY: Only the frame queue of the probe uses the screen while it runs.
        unsafe { &*raw.cast::<Screen>() }.0.len() < 2
    }

    #[cfg(target_os = "macos")]
    unsafe extern "C" fn keep(raw: *mut c_void, bytes: *const u8, len: usize) -> bool {
        // SAFETY: As above, and the encoder keeps its buffer during the call.
        let (frames, full) = unsafe { &mut *raw.cast::<Screen>() };
        if bytes.is_null() || !frames.is_empty() && *full > 0 {
            *full = full.saturating_sub(1);
            return false;
        }
        frames.push(unsafe { std::slice::from_raw_parts(bytes, len) }.to_vec());
        true
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn a_screen_repeats_a_still_picture_until_the_session_has_room_for_it() {
        let mut screen: Screen = (Vec::new(), 3);
        // SAFETY: The probe captures nothing and stops its queue before it returns.
        let status = unsafe {
            kafes_screen_test_repeat((&raw mut screen).cast(), wants_two, keep, 1920, 1080)
        };
        if status == 1 {
            return; // An older macOS, or no hardware encoder on this Mac.
        }
        assert_eq!(status, 0);
        let (frames, full) = screen;
        assert_eq!((frames.len(), full), (2, 0));
        if let Some(factory) = crate::video::decoder_factory() {
            let mut decoder = factory.create().unwrap();
            for frame in &frames {
                let picture = decoder.decode_yuv420(frame).unwrap();
                assert_eq!((picture.width(), picture.height()), (1920, 1080));
            }
        }
    }

    fn assert_decodable(width: usize, height: usize, requested: MediaType) {
        let mut frames: Vec<Vec<u8>> = Vec::new();
        // SAFETY: The probe uses synthetic NV12 frames and does not retain the pointer.
        let status = unsafe {
            kafes_camera_test_encode(
                (&raw mut frames).cast(),
                collect,
                width,
                height,
                requested.width as i32,
                requested.height as i32,
                false,
            )
        };
        if status == 1 {
            return; // No hardware encoder on this Mac.
        }
        assert_eq!(status, 0);
        assert_eq!(frames.len(), 3);

        // Negotiate the Mac backend's advertised stream with the RDP server
        // processor and decode the two frames it actually receives.
        let mut camera = Camera {
            source: Source::Camera,
            slot: Arc::new(Semaphore::new(1)),
            stream: None,
        };
        let received = Arc::new(Mutex::new(Vec::new()));
        let output = received.clone();
        let mut server = DeviceServer::new(
            &Source::Camera.descriptor(),
            ProtocolVersion::V2,
            DesiredCameraFormat {
                width: requested.width,
                height: requested.height,
                frame_rate: 30.0,
                max_width: 1920,
                max_height: 1080,
            },
            Box::new(move |format, sample| {
                assert_eq!(format, requested);
                output.lock().unwrap().push(sample.to_vec());
            }),
        )
        .with_h264(true);
        server.start(1).unwrap();
        for response in [
            DevicePdu::SuccessResponse,
            DevicePdu::StreamListResponse(camera.streams().unwrap()),
            DevicePdu::MediaTypeListResponse(camera.media_types(0).unwrap()),
            DevicePdu::SuccessResponse,
            DevicePdu::SampleResponse {
                stream_index: 0,
                sample: frames[0].clone(),
            },
            DevicePdu::SampleResponse {
                stream_index: 0,
                sample: frames[2].clone(),
            },
        ] {
            let bytes = encode_vec(&DeviceMessage::new(ProtocolVersion::V2, response)).unwrap();
            assert_eq!(server.process(1, &bytes).unwrap().len(), 1);
        }
        let received = received.lock().unwrap();
        assert_eq!(received.len(), 2);
        for frame in received.iter() {
            assert!(requested.validate_sample(frame));
            let types: Vec<_> = frame
                .windows(5)
                .filter(|part| part[..4] == [0, 0, 0, 1])
                .map(|part| part[4] & 31)
                .collect();
            for nal in [7, 8, 5] {
                assert!(types.contains(&nal), "missing NAL {nal} in {types:?}");
            }
            if let Some(factory) = crate::video::decoder_factory() {
                let picture = factory.create().unwrap().decode_yuv420(frame).unwrap();
                assert_eq!(
                    (picture.width(), picture.height()),
                    (requested.width as u16, requested.height as u16)
                );
            }
        }
    }
}
