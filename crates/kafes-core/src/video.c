// VideoToolbox adapter. The Rust side owns the parameter sets, stream and output planes.
#include <VideoToolbox/VideoToolbox.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    CMVideoFormatDescriptionRef format;
    VTDecompressionSessionRef session;
    uint16_t width, height;
} Decoder;

// The rows of a decoded picture, readable until kafes_video_release.
typedef struct {
    CVPixelBufferRef image;
    const uint8_t *y, *uv;
    size_t yStride, uvStride;
} LentPicture;

typedef struct {
    CVImageBufferRef image;
    OSStatus status;
} Output;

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

static void output(void *context, void *frame, OSStatus status, VTDecodeInfoFlags flags,
                   CVImageBufferRef image, CMTime pts, CMTime duration) {
    (void)context;
    (void)pts;
    (void)duration;
    Output *result = frame;
    if (status != noErr) {
        result->status = status;
    } else if (image && !(flags & kVTDecodeInfo_FrameDropped) && !result->image) {
        result->image = CVBufferRetain(image);
    }
}

// Lend the decoder's original sample values. IronRDP combines AVC444 views and does the
// full-range BT.709 conversion itself.
static bool lend(const Decoder *decoder, CVPixelBufferRef image, LentPicture *picture) {
    const OSType type = CVPixelBufferGetPixelFormatType(image);
    if (type != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
        type != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) return false;
    const size_t w = decoder->width, h = decoder->height;
    const size_t cw = (w + 1) / 2, ch = (h + 1) / 2;
    if (CVPixelBufferGetPlaneCount(image) != 2 ||
        CVPixelBufferGetWidthOfPlane(image, 0) < w || CVPixelBufferGetHeightOfPlane(image, 0) < h ||
        CVPixelBufferGetWidthOfPlane(image, 1) < cw || CVPixelBufferGetHeightOfPlane(image, 1) < ch ||
        CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return false;
    *picture = (LentPicture){
        .image = image,
        .y = CVPixelBufferGetBaseAddressOfPlane(image, 0),
        .uv = CVPixelBufferGetBaseAddressOfPlane(image, 1),
        .yStride = CVPixelBufferGetBytesPerRowOfPlane(image, 0),
        .uvStride = CVPixelBufferGetBytesPerRowOfPlane(image, 1),
    };
    if (picture->y && picture->uv && picture->yStride >= w && picture->uvStride >= 2 * cw) return true;
    CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    return false;
}

void kafes_video_release(const LentPicture *picture) {
    CVPixelBufferUnlockBaseAddress(picture->image, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(picture->image);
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

// On success, the caller owns `picture` until kafes_video_release.
OSStatus kafes_video_decode(Decoder *decoder, const uint8_t *data, size_t length, LentPicture *picture) {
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

    Output result = {NULL, noErr};
    // No asynchronous or temporal processing. The callback finishes before return,
    // so its output belongs to this sample, even for paired AVC444 frames.
    status = decoder->session ? VTDecompressionSessionDecodeFrame(decoder->session, sample, 0, &result, NULL)
                              : kVTInvalidSessionErr;
    if (status == kVTInvalidSessionErr) {
        // iOS takes the decoder away while the app is off the screen. A new one starts with
        // the next picture that needs no other, which Windows sends once it may send again.
        closeSession(decoder);
        status = openSession(decoder);
        if (!status) status = VTDecompressionSessionDecodeFrame(decoder->session, sample, 0, &result, NULL);
    }
    CFRelease(sample);
    if (!status) status = result.status;
    if (!status && result.image && lend(decoder, result.image, picture)) return noErr;
    CVBufferRelease(result.image);
    return status ? status : kVTVideoDecoderBadDataErr;
}

// For tests: what iOS does to the session while the app is off the screen.
void kafes_video_test_invalidate(Decoder *decoder) {
    VTDecompressionSessionInvalidate(decoder->session);
}
