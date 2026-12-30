// One redirected device: the Mac's default camera, or the front one of an iPhone or iPad. Discovery, startup and
// shutdown run serially away from RDP. AVFoundation may wait for its delegate
// during these operations, so frame delivery uses a separate serial queue.
#import "camera.h"
#include <stdatomic.h>

// Whether the default camera takes 1920x1080 pictures, as of the last look.
typedef enum { CameraUnknown, CameraStandard, CameraFullHD } CameraSize;
static _Atomic(CameraSize) cameraSize;

#if TARGET_OS_IOS
// At most one retained frame. A preview observes the camera Windows already opened.
static CVPixelBufferRef preview;
static CFTimeInterval previewTime;

static void setPreview(CVPixelBufferRef image) {
    @synchronized (KafesCamera.class) {
        CVPixelBufferRelease(preview);
        preview = CVPixelBufferRetain(image);
        previewTime = CACurrentMediaTime();
    }
}

CVPixelBufferRef kafes_camera_preview(void) {
    @synchronized (KafesCamera.class) {
        return CACurrentMediaTime() - previewTime < 0.5 ? CVPixelBufferRetain(preview) : NULL;
    }
}
#endif

dispatch_queue_t cameraQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = captureQueue("dev.kafes.camera"); });
    return queue;
}

static AVCaptureDevice *defaultCamera(void) {
#if TARGET_OS_IOS
    // On an iPhone Duo this one follows the app from display to display.
    AVCaptureDevice *front = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                                                                mediaType:AVMediaTypeVideo
                                                                 position:AVCaptureDevicePositionFront];
    if (front) return front;
#endif
    return [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
}

// VideoToolbox produces length-prefixed NAL units. Windows wants Annex B,
// with the sequence and picture parameter sets in-band for every key frame.
static NSData *annexB(CMSampleBufferRef sample) {
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
    size_t sets = 0;
    int header = 0;
    if (!block || !format || CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, 0, NULL, NULL, &sets, &header) || header != 4) return nil;

    static const uint8_t start[] = {0, 0, 0, 1};
    NSMutableData *frame = [NSMutableData data];
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
    CFDictionaryRef metadata = attachments && CFArrayGetCount(attachments)
        ? CFArrayGetValueAtIndex(attachments, 0) : NULL;
    if (!metadata || CFDictionaryGetValue(metadata, kCMSampleAttachmentKey_NotSync) != kCFBooleanTrue) {
        for (size_t i = 0; i < sets; i++) {
            const uint8_t *bytes;
            size_t length;
            if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, i, &bytes, &length, NULL, NULL)) return nil;
            [frame appendBytes:start length:sizeof(start)];
            [frame appendBytes:bytes length:length];
        }
    }

    size_t left = CMBlockBufferGetDataLength(block);
    if (!left) return nil;
    size_t prefix = frame.length;
    [frame increaseLengthBy:left];
    uint8_t *p = (uint8_t *)frame.mutableBytes + prefix;
    if (CMBlockBufferCopyDataBytes(block, 0, left, p)) return nil;
    while (left) {
        if (left < sizeof(start)) return nil;
        uint32_t size;
        memcpy(&size, p, sizeof(size));
        size = CFSwapInt32BigToHost(size);
        if (!size || size > left - sizeof(start)) return nil;
        memcpy(p, start, sizeof(start));
        p += sizeof(start) + size;
        left -= sizeof(start) + size;
    }
    return frame;
}

@interface KafesCamera () <AVCaptureVideoDataOutputSampleBufferDelegate>
@end

@implementation KafesCamera {
    AVCaptureSession *_session;
    AVCaptureVideoDataOutput *_output;
    CMTime _capturedAt;
    VTCompressionSessionRef _encoder;
    VTPixelTransferSessionRef _scaler;
    int64_t _frameIndex;
    bool _forceKey;
#if TARGET_OS_IOS
    AVCaptureDeviceRotationCoordinator *_rotation;
#endif
}

- (instancetype)init {
    if ((self = [super init])) {
        // Requests can arrive while the capture session is still starting.
        _frames = captureQueue("dev.kafes.camera.frames");
    }
    return self;
}

- (void)dealloc {
    if (_releaseContext) _releaseContext(_context);
}

- (void)shutdown {
    self.stopped = YES;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
#if TARGET_OS_IOS
    [_rotation removeObserver:self forKeyPath:@"videoRotationAngleForHorizonLevelCapture"];
    _rotation = nil;
#endif
    [_output setSampleBufferDelegate:nil queue:NULL];
    [_session stopRunning];
    _output = nil;
    // Finish the single in-flight picture before releasing its encoder or
    // delivering an error. The frame queue never waits on the lifecycle queue.
    dispatch_sync(_frames, ^{
        CVPixelBufferRelease(self->_latest);
        self->_latest = NULL;
    });
#if TARGET_OS_IOS
    if (_session) setPreview(NULL);
#endif
    _session = nil;
    if (_encoder) {
        VTCompressionSessionInvalidate(_encoder);
        CFRelease(_encoder);
        _encoder = NULL;
    }
    if (_scaler) {
        VTPixelTransferSessionInvalidate(_scaler);
        CFRelease(_scaler);
        _scaler = NULL;
    }
}

// Windows only sees an error response, so name the cause where the Mac can read it.
- (void)fail:(NSString *)reason {
    if (self.stopped) return;
    NSLog(@"Kafes camera stopped: %@", reason);
    [self shutdown];
    _deliver(_context, NULL, 0);
}

- (void)captureFailed:(NSNotification *)notification {
    NSError *error = notification.userInfo[AVCaptureSessionErrorKey];
    NSString *reason = error ? [NSString stringWithFormat:@"%@ (%@)", notification.name, error.localizedDescription]
                             : notification.name;
    dispatch_async(cameraQueue(), ^{ [self fail:reason]; });
}

// Low-latency rate control disables lookahead and frame reordering. It chooses
// the H.264 profile and level itself. Returns nil, or why it failed.
- (NSString *)prepareEncoder {
    // Teams compresses the picture again, so leave it more detail than it sends.
    int bitRate = _height > 720 ? 6000000 : 3000000;
    NSMutableDictionary *spec = [NSMutableDictionary dictionaryWithObject:@YES
        forKey:(__bridge NSString *)kVTVideoEncoderSpecification_EnableLowLatencyRateControl];
    // Before iOS 17.4 there is no choice: devices always encode in hardware.
    if (@available(iOS 17.4, *))
        spec[(__bridge NSString *)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = @YES;
    NSDictionary *pixels = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
    };
    if (VTCompressionSessionCreate(NULL, _width, _height, kCMVideoCodecType_H264,
            (__bridge CFDictionaryRef)spec, (__bridge CFDictionaryRef)pixels, NULL,
            NULL, NULL, &_encoder)) return @"no hardware H.264 encoder";
    NSDictionary *properties = @{
        (__bridge NSString *)kVTCompressionPropertyKey_RealTime: @YES,
        (__bridge NSString *)kVTCompressionPropertyKey_ExpectedFrameRate: @(FPS),
        (__bridge NSString *)kVTCompressionPropertyKey_AverageBitRate: @(bitRate),
    };
    if (VTSessionSetProperties(_encoder, (__bridge CFDictionaryRef)properties)
        || VTCompressionSessionPrepareToEncodeFrames(_encoder)) return @"cannot set up the H.264 encoder";
    return nil;
}

// Returns nil once capture runs, or why it could not start.
- (NSString *)start {
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo] != AVAuthorizationStatusAuthorized)
        return @"camera access is not granted";
    AVCaptureDevice *device = defaultCamera();
    if (!device) return @"no camera found";
    if (self.stopped) return @"stopped";
    NSError *error;
    AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:&error];
    _session = [AVCaptureSession new];
    if (!input || ![_session canAddInput:input])
        return [NSString stringWithFormat:@"cannot open %@ (%@)", device.localizedName,
                                          error.localizedDescription ?: @"the capture session refused it"];
    [_session addInput:input];
#if TARGET_OS_IOS
    // For an iPad that shows Kafes beside another app.
    if (_session.multitaskingCameraAccessSupported) _session.multitaskingCameraAccessEnabled = YES;
#endif
    // The preset is a request. The camera may still deliver another size, which encoding fits.
    NSString *preset = _height > 720 ? AVCaptureSessionPreset1920x1080 : AVCaptureSessionPreset1280x720;
    if ([_session canSetSessionPreset:preset]) _session.sessionPreset = preset;
    _output = [AVCaptureVideoDataOutput new];
    if (![_session canAddOutput:_output]) return @"cannot add the video output";
    [_session addOutput:_output];
    NSNumber *nv12 = @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    if (![_output.availableVideoCVPixelFormatTypes containsObject:nv12]) return @"camera offers no NV12 frames";
    _output.videoSettings = @{(__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: nv12};
    _output.alwaysDiscardsLateVideoFrames = YES;
    AVCaptureConnection *connection = [_output connectionWithMediaType:AVMediaTypeVideo];
    if (connection.supportsVideoMinFrameDuration) connection.videoMinFrameDuration = CMTimeMake(1, FPS);
    if (!connection) return @"camera has no video connection";
#if TARGET_OS_IOS
    // Keep the picture upright while the device turns. Encoding fits its shape.
    _rotation = [[AVCaptureDeviceRotationCoordinator alloc] initWithDevice:device previewLayer:nil];
    [_rotation addObserver:self forKeyPath:@"videoRotationAngleForHorizonLevelCapture" options:0 context:NULL];
    [self turn:_rotation.videoRotationAngleForHorizonLevelCapture];
#endif
    if (self.stopped) return @"stopped";
    NSString *failure = [self prepareEncoder];
    if (failure) return failure;
    [_output setSampleBufferDelegate:self queue:_frames];

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(captureFailed:)
                   name:AVCaptureSessionRuntimeErrorNotification object:_session];
#if !TARGET_OS_IOS
    // iOS interrupts the camera whenever the app leaves the screen, and resumes it afterwards.
    [center addObserver:self selector:@selector(captureFailed:)
                   name:AVCaptureSessionWasInterruptedNotification object:_session];
#endif
    [center addObserver:self selector:@selector(captureFailed:)
                   name:AVCaptureDeviceWasDisconnectedNotification object:device];
    if (self.stopped) return @"stopped";
    [_session startRunning];
    return _session.running ? nil : @"capture session did not start";
}

#if TARGET_OS_IOS
// On any thread, and still running while shutdown removes the observer.
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(AVCaptureDeviceRotationCoordinator *)rotation
                        change:(NSDictionary *)change context:(void *)context {
    CGFloat angle = rotation.videoRotationAngleForHorizonLevelCapture;
    dispatch_async(cameraQueue(), ^{ if (!self.stopped) [self turn:angle]; });
}

// On cameraQueue.
- (void)turn:(CGFloat)angle {
    AVCaptureConnection *connection = [_output connectionWithMediaType:AVMediaTypeVideo];
    if ([connection isVideoRotationAngleSupported:angle]) connection.videoRotationAngle = angle;
}
#endif

// Windows was promised one size, and the encoder one pixel format. Convert
// any other to them, with black bars when the shape differs. Returns NULL
// when that fails.
- (CVPixelBufferRef)fit:(CVPixelBufferRef)image CF_RETURNS_RETAINED {
    if (CVPixelBufferGetWidth(image) == (size_t)_width && CVPixelBufferGetHeight(image) == (size_t)_height
        && CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        return CVPixelBufferRetain(image);
    if (!_scaler) {
        if (VTPixelTransferSessionCreate(NULL, &_scaler)) return NULL;
        VTSessionSetProperty(_scaler, kVTPixelTransferPropertyKey_ScalingMode, kVTScalingMode_Letterbox);
    }
    CVPixelBufferPoolRef pool = VTCompressionSessionGetPixelBufferPool(_encoder);
    CVPixelBufferRef fitted = NULL;
    if (!pool || CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &fitted)) return NULL;
    if (VTPixelTransferSessionTransferImage(_scaler, image, fitted)) {
        CFRelease(fitted);
        return NULL;
    }
    return fitted;
}

// Returns nil when the picture was handled, or why encoding cannot continue.
- (NSString *)encode:(CVPixelBufferRef)source {
    _delivered = false;
    if (!source) return @"capture delivered no image";
    CVPixelBufferRef image = [self fit:source];
    if (!image)
        return [NSString stringWithFormat:@"cannot scale a %zux%zu picture to %dx%d",
                CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source), _width, _height];
    NSDictionary *options = nil;
    if (_forceKey || _frameIndex % (FPS * 2) == 0)
        options = @{(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES};
    dispatch_semaphore_t completed = dispatch_semaphore_create(0);
    __block NSData *frame;
    __block bool dropped = false;
    __block OSStatus encoded = 0;
    VTEncodeInfoFlags info = 0;
    OSStatus result = VTCompressionSessionEncodeFrameWithOutputHandler(
        _encoder, image, CMTimeMake(_frameIndex++, FPS), CMTimeMake(1, FPS),
        (__bridge CFDictionaryRef)options, &info,
        ^(OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
            @autoreleasepool {
                encoded = status;
                dropped = !status && (flags & kVTEncodeInfo_FrameDropped) != 0;
                if (!status && !dropped && sample) frame = annexB(sample);
            }
            dispatch_semaphore_signal(completed);
        });
    CFRelease(image);
    if (result) return [NSString stringWithFormat:@"encoder rejected a frame (%d)", (int)result];
    if (info & kVTEncodeInfo_FrameDropped) return nil;
    // Keep one picture in flight while AVFoundation discards late raw frames.
    // A stalled encoder must not keep teardown waiting indefinitely. A late
    // callback owns only its result and semaphore, never the stream or context.
    if (dispatch_semaphore_wait(completed, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)))
        return @"encoder did not finish a frame within a second";
    if (dropped || self.stopped) return nil;
    if (!frame) return [NSString stringWithFormat:@"encoder produced no usable frame (%d)", (int)encoded];
    // It can have ended while the encoder worked. Windows cannot use the next one without this one.
    if (![self isCurrent]) {
        _forceKey = true;
        return nil;
    }
    _delivered = _deliver(_context, frame.bytes, frame.length);
    _forceKey = !_delivered;
    return nil;
}

- (bool)isCurrent {
    return true;
}

- (void)submit:(CVPixelBufferRef)image {
    NSString *failure = [self encode:image];
#if TARGET_OS_IOS
    // iOS ends the encoder of an app that leaves the screen. Another one starts with a key frame.
    if (failure && !self.stopped) {
        VTCompressionSessionInvalidate(_encoder);
        CFRelease(_encoder);
        _encoder = NULL;
        _forceKey = true;
        failure = [self prepareEncoder] ?: [self encode:image];
    }
#endif
    if (failure) {
        _encodingFailed = true;
        dispatch_async(cameraQueue(), ^{ [self fail:failure]; });
    }
}

// Both callbacks run on _frames. Keep only the newest unencoded picture.
// Encoding without a request could break the H.264 reference chain.
- (void)captured:(CVPixelBufferRef)image at:(CMTime)capturedAt {
    if (self.stopped || _encodingFailed) return;
    CVPixelBufferRelease(_latest);
    _latest = NULL;
    if (_pending(_context)) {
        [self submit:image];
    } else if (CMTIME_IS_NUMERIC(capturedAt)) {
        _latest = CVPixelBufferRetain(image);
        _capturedAt = capturedAt;
    }
}

- (CVPixelBufferRef)takeRecentAt:(CMTime)now CF_RETURNS_RETAINED {
    CVPixelBufferRef image = _latest;
    if (!image) return NULL;
    _latest = NULL;
    // Beyond half a frame period the next capture is closer to the request.
    CMTime age = CMTimeSubtract(now, _capturedAt);
    if (!self.stopped && !_encodingFailed && CMTIME_IS_NUMERIC(age) &&
        age.value >= 0 && CMTimeCompare(age, CMTimeMake(1, 2 * FPS)) < 0 &&
        _pending(_context)) return image;
    CVPixelBufferRelease(image);
    return NULL;
}

- (void)request {
    dispatch_async(_frames, ^{
        CVPixelBufferRef image = [self takeRecentAt:CMClockGetTime(CMClockGetHostTimeClock())];
        if (image) {
            [self submit:image];
            CVPixelBufferRelease(image);
        }
    });
}

- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sample
       fromConnection:(AVCaptureConnection *)connection {
#if TARGET_OS_IOS
    setPreview(CMSampleBufferGetImageBuffer(sample));
#endif
    // A delayed callback can deliver an old picture. Measure its age from
    // the sample timestamp on the capture session's synchronization clock.
    CMClockRef clock = _session.synchronizationClock;
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
    CMTime capturedAt = clock && CMTIME_IS_NUMERIC(pts)
        ? CMSyncConvertTime(pts, clock, CMClockGetHostTimeClock()) : kCMTimeInvalid;
    [self captured:CMSampleBufferGetImageBuffer(sample) at:capturedAt];
}

// Exercise the same encode and recovery path in tests without camera access.
- (int)encodeSyntheticFrames:(size_t)width height:(size_t)height {
    if ([self prepareEncoder]) return _encoder ? -1 : 1;
    NSDictionary *attributes = @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    for (int i = 0; i < 3; i++) {
        CVPixelBufferRef image;
        if (CVPixelBufferCreate(NULL, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                (__bridge CFDictionaryRef)attributes, &image)) return -1;
        if (CVPixelBufferGetPlaneCount(image) != 2 || CVPixelBufferLockBaseAddress(image, 0)) {
            CFRelease(image);
            return -1;
        }
        for (int plane = 0; plane < 2; plane++) {
            memset(CVPixelBufferGetBaseAddressOfPlane(image, plane), plane ? 128 : 16 + i * 16,
                   CVPixelBufferGetBytesPerRowOfPlane(image, plane) * CVPixelBufferGetHeightOfPlane(image, plane));
        }
        CVPixelBufferUnlockBaseAddress(image, 0);
        NSString *failure = [self encode:image];
        CFRelease(image);
        if (failure) return -1;
    }
    return 0;
}

@end

// What the user shares ends while the encoder has the second picture.
@interface KafesEndingCamera : KafesCamera
@end

@implementation KafesEndingCamera {
    int _asked;
}

- (bool)isCurrent {
    return ++_asked != 2;
}

@end

static bool testPending(void *context) { return *(bool *)context; }

// Drive the same selection logic without a camera, encoder or wall-clock sleeps.
bool kafes_camera_test_recent_frame(void) {
    @autoreleasepool {
        KafesCamera *camera = [KafesCamera new];
        bool pending = false;
        camera.context = &pending;
        camera.pending = testPending;
        CVPixelBufferRef first = NULL, second = NULL;
        if (CVPixelBufferCreate(NULL, 16, 16, kCVPixelFormatType_32BGRA, NULL, &first)) return false;
        if (CVPixelBufferCreate(NULL, 16, 16, kCVPixelFormatType_32BGRA, NULL, &second)) {
            CVPixelBufferRelease(first);
            return false;
        }
        const int scale = 4 * FPS;
        [camera captured:first at:kCMTimeZero];
        [camera captured:second at:CMTimeMake(4, scale)];
        pending = true;
        CVPixelBufferRef fresh = [camera takeRecentAt:CMTimeMake(5, scale)];
        CVPixelBufferRef duplicate = [camera takeRecentAt:CMTimeMake(5, scale)];
        pending = false;
        [camera captured:first at:CMTimeMake(8, scale)];
        pending = true;
        CVPixelBufferRef stale = [camera takeRecentAt:CMTimeMake(10, scale)];
        pending = false;
        [camera captured:first at:CMTimeMake(12, scale)];
        pending = true;
        CVPixelBufferRef future = [camera takeRecentAt:CMTimeMake(11, scale)];
        pending = false;
        [camera captured:first at:kCMTimeInvalid];
        pending = true;
        CVPixelBufferRef invalid = [camera takeRecentAt:CMTimeMake(13, scale)];
        pending = false;
        [camera captured:second at:CMTimeMake(16, scale)];
        [camera shutdown];
        pending = true;
        CVPixelBufferRef stopped = [camera takeRecentAt:CMTimeMake(16, scale)];
        bool ok = fresh == second && !duplicate && !stale && !future && !invalid && !stopped;
        CVPixelBufferRelease(fresh);
        CVPixelBufferRelease(duplicate);
        CVPixelBufferRelease(stale);
        CVPixelBufferRelease(future);
        CVPixelBufferRelease(invalid);
        CVPixelBufferRelease(stopped);
        CVPixelBufferRelease(first);
        CVPixelBufferRelease(second);
        return ok;
    }
}

int kafes_camera_test_encode(void *context, Deliver deliver, size_t width, size_t height,
                             int outputWidth, int outputHeight, bool ends) {
    @autoreleasepool {
        KafesCamera *camera = ends ? [KafesEndingCamera new] : [KafesCamera new];
        camera.context = context;
        camera.deliver = deliver;
        camera.width = outputWidth;
        camera.height = outputHeight;
        int result = [camera encodeSyntheticFrames:width height:height];
        [camera shutdown];
        return result;
    }
}

bool kafes_camera_authorized(void) {
    @autoreleasepool {
        return [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo] == AVAuthorizationStatusAuthorized;
    }
}

static dispatch_group_t cameraLooks(void) {
    static dispatch_group_t looks;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ looks = dispatch_group_create(); });
    return looks;
}

// Finding the camera can take a while.
void kafes_camera_look(void) {
    dispatch_group_async(cameraLooks(), cameraQueue(), ^{
        AVCaptureDevice *device = defaultCamera();
        bool hd = [device supportsAVCaptureSessionPreset:AVCaptureSessionPreset1920x1080];
        atomic_store(&cameraSize, hd ? CameraFullHD : CameraStandard);
    });
}

// Answers with what the last look found. Windows picks a size from the first answer and keeps it,
// so that one waits for the first look, but not for long, as the session waits too.
bool kafes_camera_full_hd(void) {
    if (atomic_load(&cameraSize) == CameraUnknown) {
        dispatch_group_wait(cameraLooks(), dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    }
    bool found = atomic_load(&cameraSize) == CameraFullHD;
    kafes_camera_look();
    return found;
}

// The context belongs to the stream until the last queued operation lets go,
// including when startup fails or the caller cancels before capture starts.
void *kafes_camera_start(void *context, Pending pending, Deliver deliver, ReleaseContext release,
                         int width, int height, bool screen) {
    @autoreleasepool {
        KafesCamera *camera = nil;
        if (!screen) camera = [KafesCamera new];
        else if (@available(macOS 14.0, *)) camera = [KafesScreen new];
        if (!camera) {
            release(context);
            return NULL;
        }
        camera.context = context;
        camera.width = width;
        camera.height = height;
        camera.pending = pending;
        camera.deliver = deliver;
        camera.releaseContext = release;
        if (!screen && !kafes_camera_authorized()) return NULL;
        dispatch_async(cameraQueue(), ^{
            // RDP may replace a stream before issuing the old handle's stop.
            // Close its session before opening the same device a second time.
            static __weak KafesCamera *streams[2];
            if (camera.stopped) return;
            KafesCamera *previous = streams[screen];
            [previous shutdown];
            streams[screen] = camera;
            NSString *failure = [camera start];
            if (failure) [camera fail:failure];
        });
        return (__bridge_retained void *)camera;
    }
}

void kafes_camera_request(void *handle) {
    [(__bridge KafesCamera *)handle request];
}

void kafes_camera_stop(void *handle) {
    KafesCamera *camera = (__bridge_transfer KafesCamera *)handle;
    camera.stopped = YES;
    dispatch_async(cameraQueue(), ^{ [camera shutdown]; });
}
