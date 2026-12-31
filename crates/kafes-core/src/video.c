// VideoToolbox adapter. The Rust side owns the parameter sets, stream and output planes.
#include <VideoToolbox/VideoToolbox.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    CMVideoFormatDescriptionRef format;
    VTDecompressionSessionRef session;
    uint16_t width, height;
} Decoder;

// The rows of a decoded picture, readable while it is locked.
typedef struct {
    const uint8_t *y, *uv;
    size_t yStride, uvStride;
} Planes;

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

static bool isUsable(const Decoder *decoder, CVPixelBufferRef image) {
    const OSType type = CVPixelBufferGetPixelFormatType(image);
    if (type != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
        type != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) return false;
    const size_t w = decoder->width, h = decoder->height;
    const size_t cw = (w + 1) / 2, ch = (h + 1) / 2;
    return CVPixelBufferGetPlaneCount(image) == 2 &&
        CVPixelBufferGetWidthOfPlane(image, 0) >= w && CVPixelBufferGetHeightOfPlane(image, 0) >= h &&
        CVPixelBufferGetWidthOfPlane(image, 1) >= cw && CVPixelBufferGetHeightOfPlane(image, 1) >= ch &&
        CVPixelBufferGetBytesPerRowOfPlane(image, 0) >= w && CVPixelBufferGetBytesPerRowOfPlane(image, 1) >= 2 * cw;
}

// The decoder's original sample values. IronRDP combines AVC444 views, and it or the GPU does the
// full-range BT.709 conversion.
bool kafes_video_lock(CVPixelBufferRef image, Planes *planes) {
    if (CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return false;
    *planes = (Planes){
        .y = CVPixelBufferGetBaseAddressOfPlane(image, 0),
        .uv = CVPixelBufferGetBaseAddressOfPlane(image, 1),
        .yStride = CVPixelBufferGetBytesPerRowOfPlane(image, 0),
        .uvStride = CVPixelBufferGetBytesPerRowOfPlane(image, 1),
    };
    if (planes->y && planes->uv) return true;
    CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    return false;
}

void kafes_video_unlock(CVPixelBufferRef image) {
    CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
}

size_t kafes_video_size(CVPixelBufferRef image) {
    const IOSurfaceRef surface = CVPixelBufferGetIOSurface(image);
    return surface ? IOSurfaceGetAllocSize(surface) : CVPixelBufferGetDataSize(image);
}

void kafes_video_release(CVPixelBufferRef image) { CVPixelBufferRelease(image); }

static OSStatus openSession(Decoder *decoder) {
    // By default VideoToolbox prefers hardware and can fall back to software.
    const VTDecompressionOutputCallbackRecord callback = {output, decoder};
    // An IOSurface lets the GPU read a picture where it is.
    const void *key = kCVPixelBufferIOSurfacePropertiesKey;
    CFDictionaryRef surface = CFDictionaryCreate(NULL, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                                                 &kCFTypeDictionaryValueCallBacks);
    CFDictionaryRef attributes = CFDictionaryCreate(NULL, &key, (const void **)&surface, 1,
                                                    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    const OSStatus status = VTDecompressionSessionCreate(NULL, decoder->format, NULL, attributes, &callback,
                                                         &decoder->session);
    CFRelease(attributes);
    CFRelease(surface);
    return status;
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

// On success, the caller owns `image` until kafes_video_release.
OSStatus kafes_video_decode(Decoder *decoder, const uint8_t *data, size_t length, CVPixelBufferRef *image) {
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
    if (!status && result.image && isUsable(decoder, result.image)) {
        *image = result.image;
        return noErr;
    }
    CVBufferRelease(result.image);
    return status ? status : kVTVideoDecoderBadDataErr;
}

// For tests: what iOS does to the session while the app is off the screen.
void kafes_video_test_invalidate(Decoder *decoder) {
    VTDecompressionSessionInvalidate(decoder->session);
}
