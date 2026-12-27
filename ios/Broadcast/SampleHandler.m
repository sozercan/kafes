// Runs while the user shares the screen of the device from Kafes. iOS gives it every picture,
// and little memory. It fits them to what Windows was promised and hands them to the app.
#import <ReplayKit/ReplayKit.h>
#import <VideoToolbox/VideoToolbox.h>
#include "broadcast.h"

@interface SampleHandler : RPBroadcastSampleHandler
@end

@implementation SampleHandler {
    Broadcast *_broadcast;
    int _lock;
    VTPixelTransferSessionRef _scaler;
    VTPixelRotationSessionRef _turner;
    // The size of the last pictures, before and after they were turned upright.
    CVPixelBufferRef _scaled;
    CVPixelBufferRef _upright;
    bool _finished;
    // Pictures in a row that could not be used.
    int _failures;
    // Whether this has the lock, and with it the file.
    bool _begun;
    dispatch_source_t _timer;
    // The last picture of iOS, until it is its turn, and how to turn it.
    CVPixelBufferRef _waiting;
    CGImagePropertyOrientation _orientation;
    // When the last turn was, and whether the next one is set.
    uint64_t _published;
    bool _scheduled;
}

- (void)broadcastStartedWithSetupInfo:(NSDictionary<NSString *, NSObject *> *)setupInfo {
    NSString *path = broadcast_path();
    if (path) _broadcast = broadcast_open(path.fileSystemRepresentation, &_lock);
    if (!_broadcast) return [self finish:@"Kafes could not start to share the screen."];
    _begun = broadcast_lock(_lock) && broadcast_begin(_broadcast, _lock, broadcast_time());
    if (!_begun) return [self finish:@"Choose Share Screen in Kafes while it is connected, and start from there."];
    if (VTPixelTransferSessionCreate(NULL, &_scaler) || VTPixelRotationSessionCreate(NULL, &_turner))
        return [self finish:@"Kafes could not start to share the screen."];
    // The colors that the app says they have. The screen can have others.
    VTSessionSetProperty(_scaler, kVTPixelTransferPropertyKey_DestinationColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2);
    VTSessionSetProperty(_scaler, kVTPixelTransferPropertyKey_DestinationTransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2);
    VTSessionSetProperty(_scaler, kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2);
    // There can be no pictures for a while, such as when nothing on the screen changes.
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, NSEC_PER_SEC, NSEC_PER_SEC / 10);
    __weak SampleHandler *weak = self;
    dispatch_source_set_event_handler(_timer, ^{ [weak check]; });
    dispatch_resume(_timer);
}

- (void)check {
    @synchronized(self) {
        if (_broadcast && !broadcast_is_permitted(_broadcast, broadcast_clock())) [self finish:@"Kafes is no longer connected to that PC."];
    }
}

- (void)broadcastFinished {
    [self end];
}

- (void)finish:(NSString *)reason {
    @synchronized(self) {
        if (_finished) return;
        // iOS may not call `broadcastFinished` after this.
        [self end];
    }
    [self finishBroadcastWithError:[NSError errorWithDomain:@"dev.kafes" code:1
                                                   userInfo:@{NSLocalizedDescriptionKey: reason}]];
}

// iOS ends the process soon after. The app must not find the last picture until then.
- (void)end {
    @synchronized(self) {
        _finished = true;
        CVPixelBufferRelease(_waiting);
        _waiting = NULL;
        if (_timer) dispatch_source_cancel(_timer);
        _timer = nil;
        if (!_broadcast) return;
        if (_begun) broadcast_end(_broadcast);
        broadcast_close(_broadcast, _lock);
        _broadcast = NULL;
    }
}

- (void)processSampleBuffer:(CMSampleBufferRef)sample withType:(RPSampleBufferType)type {
    if (type != RPSampleBufferTypeVideo) return;
    @synchronized(self) {
        CVPixelBufferRef image = CMSampleBufferGetImageBuffer(sample);
        if (!_broadcast || _finished || !image) return;
        if (!broadcast_is_permitted(_broadcast, broadcast_clock())) return [self finish:@"Kafes is no longer connected to that PC."];
        NSNumber *orientation = (__bridge NSNumber *)CMGetAttachment(
            sample, (__bridge CFStringRef)RPVideoSampleOrientationKey, NULL);
        CVPixelBufferRetain(image);
        CVPixelBufferRelease(_waiting);
        _waiting = image;
        _orientation = orientation.unsignedIntValue;
        [self next];
    }
}

// iOS can bring 60 pictures a second, of which the app takes 30, and only while Windows has the
// camera open. The last one always gets its turn, as a still screen makes no other.
- (void)next {
    if (!_waiting || _finished) return;
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    // A little less than the time for one, or an early picture would wait for the one after it.
    uint64_t due = _published + (broadcast_is_read(_broadcast, broadcast_clock()) ? NSEC_PER_SEC / 33 : NSEC_PER_SEC);
    if (now < due) {
        if (_scheduled) return;
        _scheduled = true;
        __weak SampleHandler *weak = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, due - now),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ [weak turn]; });
        return;
    }
    _published = now;
    CVPixelBufferRef image = _waiting;
    _waiting = NULL;
    CVPixelBufferRef upright = [self fit:image orientation:_orientation];
    if (upright && [self publish:upright]) {
        _failures = 0;
        CVPixelBufferRelease(image);
    } else if (++_failures == 60) {
        CVPixelBufferRelease(image);
        // Others would go on seeing the last one.
        [self finish:@"Kafes cannot read the pictures of this screen."];
    } else {
        // Again on its next turn, unless there is a newer one by then: it can be the last.
        _waiting = image;
        // Counted from now, however long this took. Else it could try 60 times in a row.
        _published = clock_gettime_nsec_np(CLOCK_MONOTONIC);
        [self next];
    }
}

- (void)turn {
    @synchronized(self) {
        _scheduled = false;
        [self check];
        [self next];
    }
}

static bool ensure(CVPixelBufferRef *buffer, size_t width, size_t height) {
    if (*buffer && CVPixelBufferGetWidth(*buffer) == width && CVPixelBufferGetHeight(*buffer) == height) return true;
    CVPixelBufferRelease(*buffer);
    *buffer = NULL;
    NSDictionary *attributes = @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    return !CVPixelBufferCreate(NULL, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                (__bridge CFDictionaryRef)attributes, buffer);
}

// Pictures always come the way the display is built in, with how to turn them.
- (CVPixelBufferRef)fit:(CVPixelBufferRef)image orientation:(CGImagePropertyOrientation)orientation {
    CFStringRef rotation = kVTRotation_0;
    if (orientation == kCGImagePropertyOrientationRight) rotation = kVTRotation_CW90;
    if (orientation == kCGImagePropertyOrientationDown) rotation = kVTRotation_180;
    if (orientation == kCGImagePropertyOrientationLeft) rotation = kVTRotation_CCW90;
    bool turned = rotation == kVTRotation_CW90 || rotation == kVTRotation_CCW90;
    double width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image);
    double scale = MIN(1, turned ? MIN(BroadcastWidth / height, BroadcastHeight / width)
                                 : MIN(BroadcastWidth / width, BroadcastHeight / height));
    size_t scaledWidth = MAX(2, (size_t)(width * scale) & ~(size_t)1);
    size_t scaledHeight = MAX(2, (size_t)(height * scale) & ~(size_t)1);
    if (!ensure(&_scaled, scaledWidth, scaledHeight) || VTPixelTransferSessionTransferImage(_scaler, image, _scaled)) return NULL;
    if (rotation == kVTRotation_0) {
        CVPixelBufferRelease(_upright);
        _upright = NULL;
        return _scaled;
    }
    if (!ensure(&_upright, turned ? scaledHeight : scaledWidth, turned ? scaledWidth : scaledHeight)
        || VTSessionSetProperty(_turner, kVTPixelRotationPropertyKey_Rotation, rotation)
        || VTPixelRotationSessionRotateImage(_turner, _scaled, _upright)) return NULL;
    return _upright;
}

- (bool)publish:(CVPixelBufferRef)image {
    size_t width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image);
    uint8_t *target = broadcast_next(_broadcast, (uint32_t)width, (uint32_t)height);
    if (!target || CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly)) return false;
    for (size_t plane = 0; plane < 2; plane++) {
        const uint8_t *source = CVPixelBufferGetBaseAddressOfPlane(image, plane);
        size_t stride = CVPixelBufferGetBytesPerRowOfPlane(image, plane);
        for (size_t row = 0; row < height >> plane; row++, target += width) memcpy(target, source + row * stride, width);
    }
    CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    broadcast_publish(_broadcast);
    return true;
}

- (void)dealloc {
    CVPixelBufferRelease(_waiting);
    CVPixelBufferRelease(_scaled);
    CVPixelBufferRelease(_upright);
    if (_scaler) CFRelease(_scaler);
    if (_turner) CFRelease(_turner);
}

@end
