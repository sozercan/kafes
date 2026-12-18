//! One VideoToolbox decoder per IronRDP graphics stream. Keep reference pictures
//! between updates, including the two views of an AVC444 update.

use std::borrow::Cow;
use std::ffi::c_void;
use std::ptr::NonNull;

use ironrdp::client::h264::H264DecoderFactory;
use ironrdp_egfx::decode::{DecodedFrame, DecoderError, DecoderResult, H264Decoder, Yuv420Frame};
use ironrdp_egfx::pdu::{annex_b_to_avc, is_avc_format};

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
        y: *mut u8,
        u: *mut u8,
        v: *mut u8,
    ) -> i32;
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

    fn decode(&mut self, sample: &[u8]) -> DecoderResult<Yuv420Frame> {
        let (width, height) = (usize::from(self.width), usize::from(self.height));
        let (cw, ch) = (width.div_ceil(2), height.div_ceil(2));
        let mut y = vec![0; width * height];
        let mut u = vec![0; cw * ch];
        let mut v = vec![0; cw * ch];
        // SAFETY: The handle is live, and the output planes have the exact lengths
        // the decoder writes for its immutable dimensions. No pointer is retained.
        let status = unsafe {
            kafes_video_decode(
                self.handle.as_ptr(),
                sample.as_ptr(),
                sample.len(),
                y.as_mut_ptr(),
                u.as_mut_ptr(),
                v.as_mut_ptr(),
            )
        };
        if status != 0 {
            return Err(DecoderError::msg(format!(
                "VideoToolbox decode failed ({status})"
            )));
        }
        Yuv420Frame::new(self.width, self.height, y, width, u, v, cw)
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
}

impl H264Decoder for Decoder {
    fn decode(&mut self, data: &[u8]) -> DecoderResult<DecodedFrame> {
        self.decode_yuv420(data).map(|picture| picture.to_rgba())
    }

    fn supports_yuv420(&self) -> bool {
        true
    }

    fn decode_yuv420(&mut self, data: &[u8]) -> DecoderResult<Yuv420Frame> {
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
    const INTER: &[u8] = &[0, 0, 0, 1, 0x41, 0x9a, 0x20, 0x3e, 0x86, 0xc0];

    #[test]
    fn video_missing_or_truncated_parameter_sets() {
        let mut decoder = Decoder::default();
        assert!(decoder.decode_yuv420(&[]).is_err());
        assert!(decoder.decode_yuv420(INTER).is_err());
        assert!(decoder.configure(&[0, 0, 0, 22, 7]).is_err());
    }

    #[test]
    fn video_decodes_annex_b_and_avc_with_reference_pictures() {
        // Some virtualized CI Macs have no VideoToolbox H.264 accelerator.
        let Some(factory) = decoder_factory() else {
            return;
        };
        let mut decoder = factory.create().unwrap();
        assert!(decoder.supports_yuv420());
        let avc = annex_b_to_avc(INTER);
        for frame in [KEY, &avc] {
            let picture = decoder.decode_yuv420(frame).unwrap();
            assert_eq!((picture.width(), picture.height()), (64, 48));
            assert_eq!(picture.luma_row(47).unwrap()[63], 81);
            assert_eq!(picture.u_row(23).unwrap()[31], 90);
            assert_eq!(picture.v_row(23).unwrap()[31], 240);
        }
        decoder.reset();
        assert!(decoder.decode_yuv420(INTER).is_err());
        let frame = decoder.decode(&annex_b_to_avc(KEY)).unwrap();
        assert_eq!(frame.data()[0], 255);
        assert!(frame.data()[1] < 50 && frame.data()[2] < 50);
    }
}
