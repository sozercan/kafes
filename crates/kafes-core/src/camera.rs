//! One opt-in Mac camera. Windows requests individual compressed pictures on
//! whichever device channel it opened for the stream.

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
use tests::{kafes_camera_authorized, kafes_camera_request, kafes_camera_start, kafes_camera_stop};
#[cfg(not(test))]
unsafe extern "C" {
    fn kafes_camera_authorized() -> bool;
    fn kafes_camera_start(
        context: *mut c_void,
        pending: unsafe extern "C" fn(*mut c_void) -> bool,
        deliver: Deliver,
        release: unsafe extern "C" fn(*mut c_void),
    ) -> *mut c_void;
    fn kafes_camera_request(camera: *mut c_void);
    fn kafes_camera_stop(camera: *mut c_void);
}

const FORMAT: MediaType = MediaType {
    format: MediaFormat::H264,
    width: 1280,
    height: 720,
    frame_rate_numerator: 30,
    frame_rate_denominator: 1,
    pixel_aspect_ratio_numerator: 1,
    pixel_aspect_ratio_denominator: 1,
    flags: MediaType::DECODING_REQUIRED,
};

fn descriptor() -> DeviceDescriptor {
    DeviceDescriptor::new("Mac Camera".into(), "RDCamera_Device_0".into())
        .expect("valid camera descriptor")
}

pub(crate) fn attach(channels: &mut DrdynvcClient, sender: &RdpInputSender) {
    // SAFETY: This only checks authorization. Device discovery runs on the camera queue.
    if !unsafe { kafes_camera_authorized() } {
        tracing::warn!("Camera access was not granted");
        return;
    }
    let session = CameraRedirectionSession::new();
    let device = session.select_device(descriptor()).expect("unique camera");
    channels.attach_listener(listener(&device, sender.clone()));
    channels.attach_dynamic_channel_factory(ENUMERATION_CHANNEL_NAME, move || {
        session
            .enumeration_client(vec![device.clone()])
            .expect("one selected camera")
    });
}

fn listener(
    device: &RedirectedDevice,
    sender: RdpInputSender,
) -> ironrdp_rdpecam::DeviceChannelListener<Camera> {
    let slot = Arc::new(Semaphore::new(1));
    let capture_slot = slot.clone();
    device.listener_with_requests(
        move || {
            Some(Camera {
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
    slot: Arc<Semaphore>,
    stream: Option<Stream>,
}

struct Stream {
    handle: NonNull<c_void>,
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
        // SAFETY: The permission may have changed since enumeration.
        if unsafe { kafes_camera_authorized() } {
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
        Ok(vec![self.current_media_type(index)?])
    }

    fn current_media_type(&mut self, index: u8) -> Result<MediaType, ErrorCode> {
        if index == 0 {
            Ok(FORMAT)
        } else {
            Err(ErrorCode::InvalidStreamNumber)
        }
    }

    fn start_streams(
        &mut self,
        streams: &[StartStreamInfo],
        sink: SampleSink,
    ) -> Result<(), ErrorCode> {
        if streams
            != [StartStreamInfo {
                stream_index: 0,
                media_type: FORMAT,
            }]
        {
            return Err(ErrorCode::InvalidMediaType);
        }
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
        let handle = unsafe { kafes_camera_start(raw, pending, deliver, release) };
        let handle = NonNull::new(handle).ok_or(ErrorCode::NotInitialized)?;
        tracing::info!("Camera stream requested");
        let failures = tokio::spawn(context.clone().report_failure());
        self.stream = Some(Stream {
            handle,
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

    pub(super) unsafe fn kafes_camera_start(
        context: *mut c_void,
        _: unsafe extern "C" fn(*mut c_void) -> bool,
        _: Deliver,
        _: unsafe extern "C" fn(*mut c_void),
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
        let device = session.select_device(descriptor()).unwrap();
        let mut enumeration = session.enumeration_client(vec![device.clone()]).unwrap();
        enumeration.start(1).unwrap();
        let reply = encode_vec(&EnumerationPdu::SelectVersionResponse(version)).unwrap();
        enumeration.process(1, &reply).unwrap();

        let (sender, mut queue) = RdpInputSender::channel(1);
        let mut channel = listener(&device, sender.clone()).create(2).unwrap();
        channel.start(2).unwrap();
        let mut send = |pdu| {
            let bytes = encode_vec(&DeviceMessage::new(version, pdu)).unwrap();
            channel.process(2, &bytes).unwrap()
        };
        send(DevicePdu::ActivateDeviceRequest);
        send(DevicePdu::StartStreamsRequest(vec![StartStreamInfo {
            stream_index: 0,
            media_type: FORMAT,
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
        fn kafes_camera_test_encode(
            context: *mut c_void,
            deliver: Deliver,
            width: usize,
            height: usize,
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
        assert_decodable_720p(1280, 720);
    }

    // The built-in camera of a MacBook Pro delivered 1920x1080 under the 720p preset.
    #[test]
    fn camera_fits_other_picture_sizes_to_the_advertised_720p() {
        assert_decodable_720p(1920, 1080);
        assert_decodable_720p(640, 480);
    }

    fn assert_decodable_720p(width: usize, height: usize) {
        let mut frames: Vec<Vec<u8>> = Vec::new();
        // SAFETY: The probe uses synthetic NV12 frames and does not retain the pointer.
        let status =
            unsafe { kafes_camera_test_encode((&raw mut frames).cast(), collect, width, height) };
        if status == 1 {
            return; // No hardware encoder on this Mac.
        }
        assert_eq!(status, 0);
        assert_eq!(frames.len(), 3);

        // Negotiate the Mac backend's advertised stream with the RDP server
        // processor and decode the two frames it actually receives.
        let mut camera = Camera {
            slot: Arc::new(Semaphore::new(1)),
            stream: None,
        };
        let received = Arc::new(Mutex::new(Vec::new()));
        let output = received.clone();
        let mut server = DeviceServer::new(
            &descriptor(),
            ProtocolVersion::V2,
            DesiredCameraFormat {
                width: 1280,
                height: 720,
                frame_rate: 30.0,
                max_width: 1280,
                max_height: 720,
            },
            Box::new(move |format, sample| {
                assert_eq!(format, FORMAT);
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
            assert!(FORMAT.validate_sample(frame));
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
                assert_eq!((picture.width(), picture.height()), (1280, 720));
            }
        }
    }
}
