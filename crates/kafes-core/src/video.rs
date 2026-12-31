//! One VideoToolbox decoder per IronRDP graphics stream. Keep reference pictures
//! between updates, including the two views of an AVC444 update.

use std::any::Any;
use std::borrow::Cow;
use std::ffi::c_void;
use std::mem::MaybeUninit;
use std::ptr::NonNull;
use std::sync::Arc;

use ironrdp::client::h264::H264DecoderFactory;
use ironrdp_egfx::decode::{
    DecodedFrame, DecoderError, DecoderResult, H264Decoder, SharedPicture, Yuv420Frame, Yuv420View,
};
use ironrdp_egfx::pdu::{annex_b_to_avc, is_avc_format};
use tracing::warn;

unsafe extern "C" {
    fn kafes_video_available() -> bool;
    fn kafes_video_create(
        sps: *const u8,
        sps_len: usize,
        pps: *const u8,
        pps_len: usize,
        width: *mut u16,
        height: *mut u16,
    ) -> *mut c_void;
    fn kafes_video_destroy(decoder: *mut c_void);
    fn kafes_video_decode(
        decoder: *mut c_void,
        sample: *const u8,
        length: usize,
        image: *mut *mut c_void,
    ) -> i32;
    fn kafes_video_lock(image: *mut c_void, planes: *mut Planes) -> bool;
    fn kafes_video_unlock(image: *mut c_void);
    fn kafes_video_size(image: *mut c_void) -> usize;
    fn kafes_video_release(image: *mut c_void);
}

/// Matches `Planes` in video.c.
#[repr(C)]
struct Planes {
    y: *const u8,
    uv: *const u8,
    y_stride: usize,
    uv_stride: usize,
}

/// A decoded picture. VideoToolbox does not reuse its memory before this is dropped.
#[derive(Debug)]
pub(crate) struct Picture {
    image: NonNull<c_void>,
    width: u16,
    height: u16,
}

// SAFETY: a CVPixelBuffer can be retained, locked and released on any thread, and nothing
// writes to it after its decode.
unsafe impl Send for Picture {}
unsafe impl Sync for Picture {}

impl Drop for Picture {
    fn drop(&mut self) {
        // SAFETY: kafes_video_decode passed the reference to this picture alone.
        unsafe { kafes_video_release(self.image.as_ptr()) }
    }
}

impl Picture {
    /// The CVPixelBuffer, for a caller that retains it before the picture is dropped.
    pub(crate) fn image(&self) -> *mut c_void {
        self.image.as_ptr()
    }

    fn lock(&self) -> DecoderResult<LockedPicture<'_>> {
        let mut planes = MaybeUninit::uninit();
        // SAFETY: the picture is alive, and the lock fills in the planes when it succeeds.
        unsafe {
            if !kafes_video_lock(self.image.as_ptr(), planes.as_mut_ptr()) {
                return Err(DecoderError::msg("unable to read the H.264 picture"));
            }
            Ok(LockedPicture {
                picture: self,
                planes: planes.assume_init(),
            })
        }
    }
}

impl SharedPicture for Picture {
    fn width(&self) -> u16 {
        self.width
    }

    fn height(&self) -> u16 {
        self.height
    }

    fn allocated_bytes(&self) -> usize {
        // SAFETY: the picture is alive.
        unsafe { kafes_video_size(self.image.as_ptr()) }
    }

    fn read(&self, read: &mut dyn FnMut(Yuv420View<'_>)) {
        match self.lock() {
            Ok(picture) => match picture.view() {
                Ok(view) => read(view),
                Err(error) => warn!(%error, "Unable to convert a picture"),
            },
            Err(error) => warn!(%error, "Unable to convert a picture"),
        }
    }

    fn as_any(&self) -> &dyn Any {
        self
    }
}

struct LockedPicture<'a> {
    picture: &'a Picture,
    planes: Planes,
}

impl Drop for LockedPicture<'_> {
    fn drop(&mut self) {
        // SAFETY: `Picture::lock` locked it once for this value.
        unsafe { kafes_video_unlock(self.picture.image.as_ptr()) }
    }
}

impl LockedPicture<'_> {
    fn planes(&self) -> (&[u8], &[u8]) {
        let height = usize::from(self.picture.height);
        // SAFETY: both planes have at least these rows, and stay locked for reading until drop.
        unsafe {
            (
                std::slice::from_raw_parts(self.planes.y, self.planes.y_stride * height),
                std::slice::from_raw_parts(
                    self.planes.uv,
                    self.planes.uv_stride * height.div_ceil(2),
                ),
            )
        }
    }

    fn view(&self) -> DecoderResult<Yuv420View<'_>> {
        let (y, uv) = self.planes();
        let (width, height) = (self.picture.width, self.picture.height);
        Yuv420View::interleaved(
            width,
            height,
            y,
            self.planes.y_stride,
            uv,
            self.planes.uv_stride,
        )
    }

    /// AVC444 needs both of its pictures at the same time, so it keeps copies.
    fn copy_to(&self, out: &mut Yuv420Frame) {
        let size = (self.picture.width, self.picture.height);
        let (width, chroma_width) = (usize::from(size.0), usize::from(size.0.div_ceil(2)));
        let (y, uv) = self.planes();
        let (out_y, out_u, out_v) = out.packed_planes_mut(size.0, size.1);
        for (out, row) in out_y
            .chunks_exact_mut(width)
            .zip(y.chunks_exact(self.planes.y_stride))
        {
            out.copy_from_slice(&row[..width]);
        }
        for ((u, v), row) in out_u
            .chunks_exact_mut(chroma_width)
            .zip(out_v.chunks_exact_mut(chroma_width))
            .zip(uv.chunks_exact(self.planes.uv_stride))
        {
            for ((u, v), &[cb, cr]) in u.iter_mut().zip(v).zip(row.as_chunks::<2>().0) {
                (*u, *v) = (cb, cr);
            }
        }
    }
}

pub(crate) fn decoder_factory() -> Option<H264DecoderFactory> {
    // SAFETY: This capability query takes no arguments and is independent of the session.
    // Without hardware support, let IronRDP negotiate its other graphics codecs.
    unsafe { kafes_video_available() }
        .then(|| H264DecoderFactory::new(|| Some(Box::new(Decoder::default()))))
}

struct Session {
    handle: NonNull<c_void>,
    width: u16,
    height: u16,
}

// SAFETY: VideoToolbox sessions have no thread affinity. The handle is exclusively
// owned, each decode is synchronous, and the output callback ends before it returns.
unsafe impl Send for Session {}

impl Drop for Session {
    fn drop(&mut self) {
        // SAFETY: This is the only owner of the handle returned by kafes_video_create.
        unsafe { kafes_video_destroy(self.handle.as_ptr()) }
    }
}

impl Session {
    fn new(sps: &[u8], pps: &[u8]) -> DecoderResult<Self> {
        if sps.is_empty() || pps.is_empty() {
            return Err(DecoderError::msg("missing H.264 parameter sets"));
        }
        let (mut width, mut height) = (0, 0);
        // SAFETY: The two slices and dimension outputs are valid through the call.
        // The format description copies the parameter sets.
        let handle = unsafe {
            kafes_video_create(
                sps.as_ptr(),
                sps.len(),
                pps.as_ptr(),
                pps.len(),
                &mut width,
                &mut height,
            )
        };
        Ok(Self {
            handle: NonNull::new(handle)
                .ok_or_else(|| DecoderError::msg("unsupported H.264 format"))?,
            width,
            height,
        })
    }

    fn decode(&mut self, sample: &[u8]) -> DecoderResult<Picture> {
        let mut image = std::ptr::null_mut();
        // SAFETY: The handle is live, and the sample is valid through the call.
        let status = unsafe {
            kafes_video_decode(
                self.handle.as_ptr(),
                sample.as_ptr(),
                sample.len(),
                &raw mut image,
            )
        };
        match NonNull::new(image) {
            Some(image) if status == 0 => Ok(Picture {
                image,
                width: self.width,
                height: self.height,
            }),
            _ => Err(DecoderError::msg(format!(
                "VideoToolbox decode failed ({status})"
            ))),
        }
    }
}

#[derive(Default)]
struct Decoder {
    // H.264 sequence and picture parameter sets persist across inter frames.
    sps: Vec<u8>,
    pps: Vec<u8>,
    session: Option<Session>,
}

impl Decoder {
    fn configure(&mut self, mut sample: &[u8]) -> DecoderResult<()> {
        while !sample.is_empty() {
            let invalid = || DecoderError::msg("invalid H.264 unit");
            let (length, rest) = sample.split_first_chunk::<4>().ok_or_else(invalid)?;
            let (unit, rest) = rest
                .split_at_checked(u32::from_be_bytes(*length) as usize)
                .ok_or_else(invalid)?;
            sample = rest;
            let set = match unit.first().ok_or_else(invalid)? & 0x1f {
                7 => &mut self.sps,
                8 => &mut self.pps,
                _ => continue,
            };
            if unit.len() > usize::from(u16::MAX) {
                return Err(DecoderError::msg("H.264 parameter set too large"));
            }
            if set != unit {
                self.session = None;
                *set = unit.to_vec();
            }
        }
        Ok(())
    }

    fn decode_picture(&mut self, data: &[u8]) -> DecoderResult<Picture> {
        // The protocol specifies Annex B. VideoToolbox takes four-byte lengths,
        // which some servers already send.
        let sample = if is_avc_format(data) {
            Cow::Borrowed(data)
        } else {
            Cow::Owned(annex_b_to_avc(data))
        };
        if sample.is_empty() {
            return Err(DecoderError::msg("missing H.264 picture"));
        }
        self.configure(&sample)?;
        let session = match &mut self.session {
            Some(session) => session,
            None => self.session.insert(Session::new(&self.sps, &self.pps)?),
        };
        session.decode(&sample)
    }
}

impl H264Decoder for Decoder {
    fn decode(&mut self, data: &[u8]) -> DecoderResult<DecodedFrame> {
        self.decode_yuv420(data).map(|picture| picture.to_rgba())
    }

    fn supports_yuv420(&self) -> bool {
        true
    }

    fn decode_yuv420(&mut self, data: &[u8]) -> DecoderResult<Yuv420Frame> {
        let mut picture = Yuv420Frame::default();
        self.decode_yuv420_into(data, &mut picture)?;
        Ok(picture)
    }

    fn decode_yuv420_into(&mut self, data: &[u8], out: &mut Yuv420Frame) -> DecoderResult<()> {
        self.decode_picture(data)?.lock()?.copy_to(out);
        Ok(())
    }

    fn decode_yuv420_with(
        &mut self,
        data: &[u8],
        _scratch: &mut Yuv420Frame,
        paint: &mut dyn FnMut(Yuv420View<'_>),
    ) -> DecoderResult<()> {
        paint(self.decode_picture(data)?.lock()?.view()?);
        Ok(())
    }

    fn shares_pictures(&self) -> bool {
        true
    }

    fn decode_shared(&mut self, data: &[u8]) -> DecoderResult<Arc<dyn SharedPicture>> {
        Ok(Arc::new(self.decode_picture(data)?))
    }

    fn reset(&mut self) {
        *self = Self::default();
    }

    fn discard_pending(&mut self) {
        self.session = None;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Two red 64x48 frames generated with libx264, ultrafast, zerolatency, SEI removed.
    const KEY: &[u8] = &[
        0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0xc0, 0x0a, 0xda, 0x11, 0xec, 0x04, 0x40, 0x00, 0x00,
        0x03, 0x00, 0x40, 0x00, 0x00, 0x0f, 0x23, 0xc4, 0x89, 0xa8, 0x00, 0x00, 0x00, 0x01, 0x68,
        0xce, 0x0f, 0xc8, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x3a, 0x11, 0x8a, 0x00, 0x02, 0x18,
        0xf1, 0xc0, 0x00, 0x40, 0xf6, 0x38, 0x00, 0x08, 0x79, 0x49, 0xc9, 0xc9, 0xd7, 0x5d, 0x75,
        0xd7, 0x5d, 0x75, 0xe0,
    ];
    unsafe extern "C" {
        fn kafes_video_test_invalidate(decoder: *mut c_void);
    }

    const INTER: &[u8] = &[0, 0, 0, 1, 0x41, 0x9a, 0x20, 0x3e, 0x86, 0xc0];

    #[test]
    fn video_missing_or_truncated_parameter_sets() {
        let mut decoder = Decoder::default();
        assert!(decoder.decode_yuv420(&[]).is_err());
        assert!(decoder.decode_yuv420(INTER).is_err());
        assert!(decoder.configure(&[0, 0, 0, 22, 7]).is_err());
    }

    #[test]
    #[ignore = "run with --release --ignored --nocapture to measure conversion after decoding"]
    fn measure_video_conversion() {
        use ironrdp_egfx::avc444::{Avc444Layout, Yuv444Frame};
        use ironrdp_pdu::geometry::ExclusiveRectangle;
        use std::{hint::black_box, time::Instant};

        for (width, height) in [(1920, 1080), (3840, 2160)] {
            let planes = |mut seed: u32| {
                let mut frame = Yuv420Frame::default();
                let (y, u, v) = frame.packed_planes_mut(width, height);
                for byte in y.iter_mut().chain(u).chain(v) {
                    seed ^= seed << 13;
                    seed ^= seed >> 17;
                    seed ^= seed << 5;
                    *byte = seed as u8;
                }
                frame
            };
            let main = planes(1971);
            let aux = planes(3953);
            let mut combined = Yuv444Frame::new(width, height);
            let rect = ExclusiveRectangle {
                left: 0,
                top: 0,
                right: width,
                bottom: height,
            };
            let regions = std::slice::from_ref(&rect);
            for codec in ["AVC420", "AVC444v2"] {
                let mut samples = Vec::new();
                for _ in 0..31 {
                    let start = Instant::now();
                    if codec == "AVC420" {
                        black_box(main.region_to_rgba(&rect));
                    } else {
                        combined.apply_main_view(&main, regions);
                        combined.apply_auxiliary_view(Avc444Layout::V2, &aux, regions);
                        black_box(combined.to_rgba(&rect));
                    }
                    samples.push(start.elapsed());
                }
                samples.sort();
                eprintln!("{width}x{height} {codec} to RGBA, median {:?}", samples[15]);
            }
        }
    }

    #[test]
    fn video_decodes_annex_b_and_avc_with_reference_pictures() {
        // Some virtualized CI Macs have no VideoToolbox H.264 accelerator.
        let Some(factory) = decoder_factory() else {
            return;
        };
        let mut decoder = factory.create().unwrap();
        assert!(decoder.supports_yuv420());
        let region = ironrdp_pdu::geometry::ExclusiveRectangle {
            left: 3,
            top: 5,
            right: 64,
            bottom: 48,
        };
        let avc = annex_b_to_avc(INTER);
        let mut picture = Yuv420Frame::default();
        decoder.decode_yuv420_into(KEY, &mut picture).unwrap();
        let luma = picture.luma_row(0).unwrap().as_ptr();
        for frame in [KEY, &avc] {
            decoder.decode_yuv420_into(frame, &mut picture).unwrap();
            assert_eq!(picture.luma_row(0).unwrap().as_ptr(), luma);
            assert_eq!((picture.width(), picture.height()), (64, 48));
            assert_eq!(picture.luma_row(47).unwrap()[63], 81);
            assert_eq!(picture.u_row(23).unwrap()[31], 90);
            assert_eq!(picture.v_row(23).unwrap()[31], 240);
        }
        let (mut lent, mut scratch) = (Vec::new(), Yuv420Frame::default());
        decoder
            .decode_yuv420_with(KEY, &mut scratch, &mut |view| {
                view.region_to_rgba_into(&region, &mut lent)
            })
            .unwrap();
        assert_eq!(lent, picture.region_to_rgba(&region));
        assert_eq!(scratch.width(), 0, "the picture was copied");
        // A shared picture keeps its pixels while the decoder goes on.
        let shared = decoder.decode_shared(KEY).unwrap();
        for frame in [INTER, KEY, INTER] {
            decoder.decode_shared(frame).unwrap();
        }
        let mut kept = Vec::new();
        shared.read(&mut |view| view.region_to_rgba_into(&region, &mut kept));
        assert_eq!(kept, lent);
        decoder.reset();
        assert!(decoder.decode_yuv420(INTER).is_err());
        let frame = decoder.decode(&annex_b_to_avc(KEY)).unwrap();
        assert_eq!(frame.data()[0], 255);
        assert!(frame.data()[1] < 50 && frame.data()[2] < 50);
    }

    #[test]
    fn video_goes_on_after_the_system_ended_its_session() {
        if decoder_factory().is_none() {
            return;
        }
        let mut decoder = Decoder::default();
        let mut picture = Yuv420Frame::default();
        decoder.decode_yuv420_into(KEY, &mut picture).unwrap();
        let handle = decoder.session.as_ref().unwrap().handle;
        // SAFETY: The decoder keeps the handle until it is reset.
        unsafe { kafes_video_test_invalidate(handle.as_ptr()) };
        for frame in [KEY, INTER] {
            picture.packed_planes_mut(64, 48).0.fill(0);
            decoder.decode_yuv420_into(frame, &mut picture).unwrap();
            assert_eq!(picture.luma_row(47).unwrap()[63], 81);
        }
        assert_eq!(decoder.session.as_ref().unwrap().handle, handle);
    }
}
