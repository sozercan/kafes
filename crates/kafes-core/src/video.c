// VideoToolbox adapter. The Rust side owns the parameter sets, stream and output planes.
#include <VideoToolbox/VideoToolbox.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    CMVideoFormatDescriptionRef format;
    VTDecompressionSessionRef session;
    uint16_t width, height;
} Decoder;

typedef struct {
    uint8_t *y, *u, *v;
    OSStatus status;
} DecodedPlanes;

bool kafes_video_available(void) {
    return VTIsHardwareDecodeSupported(kCMVideoCodecType_H264);
}

static void closeSession(Decoder *decoder) {
    if (!decoder->session) return;
    VTDecompressionSessionInvalidate(decoder->session);
    CFRelease(decoder->session);
    decoder->session = NULL;
}

void kafes_video_destroy(Decoder *decoder) {
    closeSession(decoder);
    if (decoder->format) CFRelease(decoder->format);
    free(decoder);
}

// Preserve the decoder's original sample values. IronRDP combines AVC444 views and
// does the full-range BT.709 conversion after getting the raw planes.
static void output(void *context, void *frame, OSStatus status, VTDecodeInfoFlags flags,
                   CVImageBufferRef image, CMTime pts, CMTime duration) {
    (void)pts;
    (void)duration;
    const Decoder *decoder = context;
    DecodedPlanes *picture = frame;
    if (status != noErr) {
        picture->status = status;
        return;
    }
    if (!image || (flags & kVTDecodeInfo_FrameDropped)) return;
    const OSType type = CVPixelBufferGetPixelFormatType(image);
    if (type != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
        type != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) return;

    const size_t w = decoder->width, h = decoder->height;
    const size_t cw = (w + 1) / 2, ch = (h + 1) / 2;
    if (CVPixelBufferGetPlaneCount(image) != 2 ||
        CVPixelBufferGetWidthOfPlane(image, 0) < w || CVPixelBufferGetHeightOfPlane(image, 0) < h ||
        CVPixelBufferGetWidthOfPlane(image, 1) < cw || CVPixelBufferGetHeightOfPlane(image, 1) < ch ||
        CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return;

    const uint8_t *y = CVPixelBufferGetBaseAddressOfPlane(image, 0);
    const uint8_t *uv = CVPixelBufferGetBaseAddressOfPlane(image, 1);
    const size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(image, 0);
    const size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(image, 1);
    if (y && uv && yStride >= w && uvStride >= 2 * cw) {
        for (size_t row = 0; row < h; row++)
            memcpy(picture->y + row * w, y + row * yStride, w);
        for (size_t row = 0; row < ch; row++) {
            const uint8_t *src = uv + row * uvStride;
            for (size_t col = 0; col < cw; col++) {
                picture->u[row * cw + col] = src[2 * col];
                picture->v[row * cw + col] = src[2 * col + 1];
            }
        }
        picture->status = noErr;
    }
    CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
}

static OSStatus openSession(Decoder *decoder) {
    // By default VideoToolbox prefers hardware and can fall back to software.
    const VTDecompressionOutputCallbackRecord callback = {output, decoder};
    return VTDecompressionSessionCreate(NULL, decoder->format, NULL, NULL, &callback, &decoder->session);
}

Decoder *kafes_video_create(const uint8_t *sps, size_t spsLen, const uint8_t *pps, size_t ppsLen,
                            uint16_t *width, uint16_t *height) {
    Decoder *decoder = calloc(1, sizeof(*decoder));
    if (!decoder) return NULL;
    const uint8_t *sets[] = {sps, pps};
    const size_t lengths[] = {spsLen, ppsLen};
    if (CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, 2, sets, lengths, 4,
                                                            &decoder->format)) goto fail;
    const CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(decoder->format);
    // Bound the allocation to the largest RDP desktop Kafes requests.
    if (size.width <= 0 || size.height <= 0 || size.width > 8192 || size.height > 8192) goto fail;
    if (openSession(decoder)) goto fail;
    *width = decoder->width = size.width;
    *height = decoder->height = size.height;
    return decoder;

fail:
    kafes_video_destroy(decoder);
    return NULL;
}

OSStatus kafes_video_decode(Decoder *decoder, const uint8_t *data, size_t length,
                            uint8_t *y, uint8_t *u, uint8_t *v) {
    CMBlockBufferRef block = NULL;
    CMSampleBufferRef sample = NULL;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(NULL, NULL, length, NULL, NULL, 0,
                                                        length, 0, &block);
    if (status) return status;
    status = CMBlockBufferReplaceDataBytes(data, block, 0, length);
    if (!status) {
        status = CMSampleBufferCreateReady(NULL, block, decoder->format, 1, 0, NULL, 1, &length, &sample);
    }
    CFRelease(block);
    if (status) return status;

    DecodedPlanes picture = {y, u, v, kVTVideoDecoderBadDataErr};
    // No asynchronous or temporal processing. The callback finishes before return,
    // so its output belongs to this sample, even for paired AVC444 frames.
    status = decoder->session ? VTDecompressionSessionDecodeFrame(decoder->session, sample, 0, &picture, NULL)
                              : kVTInvalidSessionErr;
    if (status == kVTInvalidSessionErr) {
        // iOS takes the decoder away while the app is off the screen. A new one starts with
        // the next picture that needs no other, which Windows sends once it may send again.
        closeSession(decoder);
        status = openSession(decoder);
        if (!status) status = VTDecompressionSessionDecodeFrame(decoder->session, sample, 0, &picture, NULL);
    }
    CFRelease(sample);
    return status ? status : picture.status;
}

// For tests: what iOS does to the session while the app is off the screen.
void kafes_video_test_invalidate(Decoder *decoder) {
    VTDecompressionSessionInvalidate(decoder->session);
}
