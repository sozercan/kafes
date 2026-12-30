// A window or screen of the Mac, as a camera that Windows apps can show in a
// call. Nothing leaves the Mac until the user picks it in the picker of macOS,
// which is also what permits the capture. iOS can broadcast the device with
// ReplayKit, or feed a single independent RemoteApp surface to the encoder.
#import "camera.h"
#import <CoreText/CoreText.h>
#if TARGET_OS_OSX
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#else
#include "broadcast.h"
#include <pthread.h>
#endif
#include <stdatomic.h>

#if TARGET_OS_OSX

// Apps restart a camera to go from their preview to the call. Do not ask again for that.
static const CFTimeInterval RestartTime = 5;

bool kafes_screen_available(void) {
    if (@available(macOS 14.0, *)) return true;
    return false;
}

API_AVAILABLE(macos(14.0))
static SCContentFilter *lastFilter;
static CFTimeInterval lastUse;
// Counts connections. The last screen of a connection may stop after the next one begins.
static uint64_t connection;
// The connection that the picker was last opened for.
static _Atomic uint64_t asked;

void kafes_screen_forget(void) {
    dispatch_async(cameraQueue(), ^{
        connection++;
        if (@available(macOS 14.0, *)) lastFilter = nil;
    });
}

API_AVAILABLE(macos(14.0))
@interface KafesScreen () <SCStreamDelegate, SCStreamOutput>
- (void)share:(SCContentFilter *)filter;
- (void)declined;
// On _frames. A stream can still deliver pictures while it stops.
@property(nonatomic, weak) SCStream *receiving;
@end

// The picker is shared by the whole app. Everything here runs on cameraQueue,
// except for the calls to the picker, which belong to the main thread.
API_AVAILABLE(macos(14.0))
@interface KafesPicker : NSObject <SCContentSharingPickerObserver>
@end

API_AVAILABLE(macos(14.0))
static __weak KafesScreen *sharing;

@implementation KafesPicker

// Lets the user change what is shared from the menu bar, and asks for it now if wanted.
+ (void)activate:(bool)ask {
    uint64_t current = connection;
    dispatch_async(dispatch_get_main_queue(), ^{
        atomic_store(&asked, current);
        static KafesPicker *observer;
        SCContentSharingPicker *picker = SCContentSharingPicker.sharedPicker;
        if (!observer) {
            observer = [KafesPicker new];
            SCContentSharingPickerConfiguration *configuration = [SCContentSharingPickerConfiguration new];
            configuration.allowedPickerModes = SCContentSharingPickerModeSingleWindow
                | SCContentSharingPickerModeSingleApplication | SCContentSharingPickerModeSingleDisplay;
            picker.defaultConfiguration = configuration;
            picker.maximumStreamCount = @1;
            [picker addObserver:observer];
        }
        picker.active = YES;
        if (ask) [picker present];
    });
}

// What the user picked for one PC is not for the next one.
+ (void)reply:(void (^)(void))block {
    uint64_t answered = atomic_load(&asked);
    dispatch_async(cameraQueue(), ^{
        if (answered == connection) block();
    });
}

+ (void)dismiss {
    dispatch_async(dispatch_get_main_queue(), ^{ SCContentSharingPicker.sharedPicker.active = NO; });
}

- (void)contentSharingPicker:(SCContentSharingPicker *)picker
         didUpdateWithFilter:(SCContentFilter *)filter
                   forStream:(SCStream *)stream {
    [KafesPicker reply:^{ [sharing share:filter]; }];
}

- (void)contentSharingPicker:(SCContentSharingPicker *)picker didCancelForStream:(SCStream *)stream {
    [KafesPicker reply:^{ [sharing declined]; }];
}

- (void)contentSharingPickerStartDidFailWithError:(NSError *)error {
    NSLog(@"Kafes cannot ask what to share: %@", error.localizedDescription);
    [KafesPicker reply:^{ [sharing declined]; }];
}

@end

#else

static NSString *const StartNote = @"Choose Share Screen in Kafes on the iPhone or iPad";
static NSString *const EndNote = @"The iPhone or iPad stopped sharing";

// Only one of these at a time, or a sweep would look like a broadcast that runs.
static pthread_mutex_t probing = PTHREAD_MUTEX_INITIALIZER;

static uint32_t liveRun(Broadcast *broadcast, int lock) {
    pthread_mutex_lock(&probing);
    uint32_t run = broadcast_live(broadcast, lock, broadcast_clock());
    pthread_mutex_unlock(&probing);
    return run;
}

static bool sweep(Broadcast *broadcast, int lock) {
    pthread_mutex_lock(&probing);
    bool swept = broadcast_sweep(broadcast, lock);
    pthread_mutex_unlock(&probing);
    return swept;
}

bool kafes_screen_available(void) {
    // Only ReplayKit needs a shared app group. RemoteApp pictures are in process.
    return true;
}

static void useBroadcast(void (^body)(Broadcast *, int)) {
    NSString *path = broadcast_path();
    int lock;
    Broadcast *broadcast = path ? broadcast_open(path.fileSystemRepresentation, &lock) : NULL;
    if (!broadcast) return;
    body(broadcast, lock);
    broadcast_close(broadcast, lock);
}

// In the order of the calls. Not on cameraQueue: a camera can take a second to stop, and the end of
// a connection must not wait for that.
static dispatch_queue_t broadcastQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = captureQueue("dev.kafes.broadcast"); });
    return queue;
}

static void withBroadcast(void (^body)(Broadcast *, int)) {
    dispatch_async(broadcastQueue(), ^{ useBroadcast(body); });
}

// Changes of source invalidate even a picture already in the encoder. The generation
// advances only at start/stop, not on each repaint (encoding can take several frames).
static CGImageRef windowImage;
static uint64_t revision;
static _Atomic uint64_t generation;
static _Atomic bool deviceSelected;

bool kafes_screen_window(CGImageRef image) {
    @synchronized (KafesScreen.class) {
        if (!!image != !!windowImage) {
            if (image) {
                __block bool available = true;
                dispatch_sync(broadcastQueue(), ^{
                    useBroadcast(^(Broadcast *broadcast, int lock) {
                        available = broadcast_select_window(broadcast, lock);
                    });
                });
                if (!available) return false;
                atomic_store(&deviceSelected, false);
            }
            atomic_fetch_add(&generation, 1);
        }
        CGImageRelease(windowImage);
        windowImage = CGImageRetain(image);
        revision++;
        return true;
    }
}

// A broadcast ends itself within a second or two, but iOS can end its process before that is
// done. If another one runs by then, its connection goes on with this.
static void sweepAgain(int attempts) {
    if (!attempts) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), broadcastQueue(), ^{
        useBroadcast(^(Broadcast *broadcast, int lock) {
            if (!sweep(broadcast, lock)) sweepAgain(attempts - 1);
        });
    });
}

void kafes_screen_clear(bool end) {
    if (end) kafes_screen_window(NULL);
    withBroadcast(^(Broadcast *broadcast, int lock) {
        if (end) broadcast_revoke(broadcast);
        if (!sweep(broadcast, lock) && end) sweepAgain(5);
    });
}

// A connection that shares the screen begins. One that comes back after an interruption keeps its
// broadcast: the app calls `kafes_screen_clear` when a connection ends.
void kafes_screen_forget(void) {
    withBroadcast(^(Broadcast *broadcast, int lock) { broadcast_permit(broadcast, broadcast_clock()); });
}

void kafes_screen_connected(void) {
    withBroadcast(^(Broadcast *broadcast, int lock) {
        broadcast_beat(broadcast, broadcast_clock());
        // iOS can end the extension at any time, also while Windows does not look.
        sweep(broadcast, lock);
    });
}

void kafes_screen_invite(bool invited) {
    if (invited) {
        @synchronized (KafesScreen.class) {
            if (windowImage) return;
            atomic_store(&deviceSelected, true);
        }
    }
    // Now, and not once this is its turn.
    BroadcastTime now = broadcast_time();
    withBroadcast(^(Broadcast *broadcast, int lock) { broadcast_invite(broadcast, invited, now); });
}

#endif

// A still window makes no new pictures, but an app that waits for one takes the camera for broken.
static const int64_t RepeatTime = NSEC_PER_SEC / 10;

@implementation KafesScreen {
#if TARGET_OS_OSX
    SCStream *_stream;
    SCContentFilter *_filter;
    uint64_t _connection;
    bool _blank;
#else
    Broadcast *_broadcast;
    int _lock;
    dispatch_source_t _timer;
    uint64_t _seen;
    uint64_t _generation, _revision;
    // The broadcast that the last picture is from, or 0 for a note.
    uint32_t _run;
    // For pictures of the last size.
    CVPixelBufferPoolRef _pool;
    uint32_t _poolWidth, _poolHeight;
#endif
    bool _sent;
    // Requests of Windows without a picture. Briefly -1 when the picture comes first.
    int _wanted;
    bool _repeating;
}

#if TARGET_OS_OSX

- (NSString *)start {
    if (self.stopped) return @"stopped";
    NSString *failure = [self prepareEncoder];
    if (failure) return failure;
    sharing = self;
    _connection = connection;
    if (lastFilter && CACurrentMediaTime() - lastUse < RestartTime) {
        [KafesPicker activate:false];
        [self share:lastFilter];
    } else {
        [self ask];
    }
    lastFilter = nil;
    return nil;
}

- (void)ask {
    [self show:@"Choose a window or screen on the Mac"];
    [KafesPicker activate:true];
}

- (void)shutdown {
    self.stopped = YES;
    if (_filter && _connection == connection) {
        lastFilter = _filter;
        lastUse = CACurrentMediaTime();
    }
    _filter = nil;
    [_stream removeStreamOutput:self type:SCStreamOutputTypeScreen error:NULL];
    [_stream stopCaptureWithCompletionHandler:nil];
    _stream = nil;
    if (sharing == self) {
        sharing = nil;
        [KafesPicker dismiss];
    }
    [super shutdown];
}

- (void)declined {
    // Closing the picker of a running share keeps what is shared.
    if (!_filter) [self show:@"Nothing is shared from the Mac"];
}

// On _frames. Do not repeat the last picture even if drawing the note fails.
- (void)forgetPicture {
    CVPixelBufferRelease(_latest);
    _latest = NULL;
}

- (void)forgetStream {
    _stream = nil;
    _filter = nil;
    dispatch_async(_frames, ^{
        self.receiving = nil;
        self->_blank = false;
        [self forgetPicture];
    });
}

- (void)ended:(NSError *)error {
    if (self.stopped || !_stream) return;
    NSLog(@"Kafes screen sharing ended: %@", error.localizedDescription);
    [self forgetStream];
    [self show:@"The Mac stopped sharing"];
}

- (void)share:(SCContentFilter *)filter {
    if (self.stopped) return;
    SCStreamConfiguration *configuration = [SCStreamConfiguration new];
    // Never more pixels than the content has. Encoding fits them to what Windows was promised.
    double width = filter.contentRect.size.width * filter.pointPixelScale;
    double height = filter.contentRect.size.height * filter.pointPixelScale;
    if (width < 1 || height < 1) {
        width = self.width;
        height = self.height;
    }
    double scale = MIN(1, MIN(self.width / width, self.height / height));
    configuration.width = MAX(2, (size_t)(width * scale) & ~(size_t)1);
    configuration.height = MAX(2, (size_t)(height * scale) & ~(size_t)1);
    configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    configuration.colorMatrix = kCGDisplayStreamYCbCrMatrix_ITU_R_709_2;
    configuration.minimumFrameInterval = CMTimeMake(1, FPS);
    // One picture stays with Kafes, to repeat it.
    configuration.queueDepth = 5;
    _filter = filter;
    if (_stream) {
        SCStream *stream = _stream;
        [stream updateContentFilter:filter completionHandler:^(NSError *failure) {
            if (!failure) return;
            // The stream still shows what the user no longer wants to share.
            [stream stopCaptureWithCompletionHandler:nil];
            dispatch_async(cameraQueue(), ^{
                if (stream == self->_stream) [self ended:failure];
            });
        }];
        [_stream updateConfiguration:configuration completionHandler:nil];
        return;
    }
    SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:configuration delegate:self];
    NSError *error;
    if (![stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:_frames error:&error]) {
        _stream = stream;
        [self ended:error];
        return;
    }
    _stream = stream;
    dispatch_async(_frames, ^{ self.receiving = stream; });
    [stream startCaptureWithCompletionHandler:^(NSError *failure) {
        if (!failure) return;
        NSLog(@"Kafes cannot share the screen: %@", failure.localizedDescription);
        dispatch_async(cameraQueue(), ^{
            if (self.stopped || stream != self->_stream) return;
            [self forgetStream];
            [self ask];
        });
    }];
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    dispatch_async(cameraQueue(), ^{
        if (stream == self->_stream) [self ended:error];
    });
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample
        ofType:(SCStreamOutputType)type {
    if (stream != self.receiving || self.stopped) return;
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
    if (type != SCStreamOutputTypeScreen || !attachments || !CFArrayGetCount(attachments)) return;
    NSDictionary *frame = (__bridge NSDictionary *)CFArrayGetValueAtIndex(attachments, 0);
    SCFrameStatus status = [frame[SCStreamFrameInfoStatus] integerValue];
    // Do not keep showing what is no longer there.
    bool blank = status == SCFrameStatusBlank || status == SCFrameStatusSuspended;
    if (blank && !_blank) {
        [self forgetPicture];
        // At once, so that it cannot cover a picture that comes after it.
        CVPixelBufferRef image = [self draw:@"Nothing to show from the Mac"];
        _blank = image != NULL;
        [self took:image];
        CVPixelBufferRelease(image);
    }
    // The first picture of a still window may be the only one.
    if (status != SCFrameStatusComplete && status != SCFrameStatusStarted) return;
    _blank = false;
    [self took:CMSampleBufferGetImageBuffer(sample)];
}

#else

- (NSString *)start {
    if (self.stopped) return @"stopped";
    NSString *failure = [self prepareEncoder];
    if (failure) return failure;
    NSString *path = broadcast_path();
    if (path) _broadcast = broadcast_open(path.fileSystemRepresentation, &_lock);
    [self show:StartNote];
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _frames);
    dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / FPS, NSEC_PER_MSEC);
    __weak KafesScreen *weak = self;
    dispatch_source_set_event_handler(_timer, ^{ [weak look]; });
    dispatch_resume(_timer);
    return nil;
}

- (void)shutdown {
    self.stopped = YES;
    if (_timer) dispatch_source_cancel(_timer);
    _timer = nil;
    // Waits for the last look at the memory.
    [super shutdown];
    if (_broadcast) broadcast_close(_broadcast, _lock);
    _broadcast = NULL;
    CVPixelBufferPoolRelease(_pool);
    _pool = NULL;
}

- (CVPixelBufferRef)bufferOfWidth:(uint32_t)width height:(uint32_t)height CF_RETURNS_RETAINED {
    if (!_pool || width != _poolWidth || height != _poolHeight) {
        CVPixelBufferPoolRelease(_pool);
        _pool = NULL;
        NSDictionary *attributes = @{
            (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            (__bridge NSString *)kCVPixelBufferWidthKey: @(width),
            (__bridge NSString *)kCVPixelBufferHeightKey: @(height),
        };
        if (CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attributes, &_pool)) return NULL;
        _poolWidth = width;
        _poolHeight = height;
    }
    CVPixelBufferRef image = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, _pool, &image)) return NULL;
    // As the extension made them.
    CVBufferSetAttachment(image, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(image, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(image, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    return image;
}

// On _frames.
- (void)look {
    if (self.stopped) return;
    CGImageRef picture = NULL;
    bool presenting, changed;
    @synchronized (KafesScreen.class) {
        changed = _generation != atomic_load(&generation);
        if (changed) {
            _generation = atomic_load(&generation);
            CVPixelBufferRelease(_latest);
            _latest = NULL;
            _run = 0;
        }
        presenting = windowImage != NULL;
        if (presenting && _revision != revision && self.pending(self.context)) {
            picture = CGImageRetain(windowImage);
            _revision = revision;
        }
    }
    if (picture) {
        CVPixelBufferRef image = [self windowPicture:picture];
        CGImageRelease(picture);
        if (image) [self took:image];
        else _revision = 0;
        CVPixelBufferRelease(image);
    }
    if (presenting) return;
    if (changed) {
        CVPixelBufferRef note = [self draw:EndNote];
        [self took:note];
        CVPixelBufferRelease(note);
    }
    if (!_broadcast || !atomic_load(&deviceSelected)) return;
    broadcast_read(_broadcast, broadcast_clock());
    uint32_t run = liveRun(_broadcast, _lock);
    if (run != _run) {
        if (_run) {
            // Also if there is no memory for the note, or another broadcast is there already.
            CVPixelBufferRelease(_latest);
            _latest = NULL;
        }
        _run = run;
        _seen = 0;
        if (!run) {
            sweep(_broadcast, _lock);
            CVPixelBufferRef note = [self draw:EndNote];
            [self took:note];
            CVPixelBufferRelease(note);
        }
    }
    // Windows gets the newest one when it can take one.
    if (!run || !self.pending(self.context)) return;
    // A sweep, which erases the pictures, waits for this.
    pthread_mutex_lock(&probing);
    CVPixelBufferRef image = [self copyLast];
    pthread_mutex_unlock(&probing);
    if (image) [self took:image];
    CVPixelBufferRelease(image);
}

// Off the main thread. The encoder fits this picture to the negotiated video size.
- (CVPixelBufferRef)windowPicture:(CGImageRef)picture CF_RETURNS_RETAINED {
    size_t width = CGImageGetWidth(picture), height = CGImageGetHeight(picture);
    double scale = MIN(1, MIN((double)self.width / width, (double)self.height / height));
    width = MAX(2, (size_t)(width * scale) & ~(size_t)1);
    height = MAX(2, (size_t)(height * scale) & ~(size_t)1);
    NSDictionary *attributes = @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    CVPixelBufferRef image = NULL;
    if (CVPixelBufferCreate(NULL, width, height, kCVPixelFormatType_32BGRA,
                            (__bridge CFDictionaryRef)attributes, &image)) return NULL;
    if (CVPixelBufferLockBaseAddress(image, 0)) {
        CVPixelBufferRelease(image);
        return NULL;
    }
    CGColorSpaceRef colors = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(image), width, height, 8,
        CVPixelBufferGetBytesPerRow(image), colors, kCGImageAlphaNoneSkipFirst | (CGBitmapInfo)kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(colors);
    if (context) {
        CGRect bounds = CGRectMake(0, 0, width, height);
        CGContextFillRect(context, bounds);
        CGContextDrawImage(context, bounds, picture);
    }
    CVPixelBufferUnlockBaseAddress(image, 0);
    if (!context) {
        CVPixelBufferRelease(image);
        return NULL;
    }
    CGContextRelease(context);
    return image;
}

// The last picture, if there is a new one that stayed whole.
- (CVPixelBufferRef)copyLast CF_RETURNS_RETAINED {
    uint64_t sequence;
    uint32_t width, height;
    const uint8_t *pixels = broadcast_last(_broadcast, &sequence, &width, &height);
    if (!pixels || sequence == _seen) return NULL;
    CVPixelBufferRef image = [self bufferOfWidth:width height:height];
    if (!image) return NULL;
    if (CVPixelBufferLockBaseAddress(image, 0)) {
        CVPixelBufferRelease(image);
        return NULL;
    }
    for (size_t plane = 0; plane < 2; plane++) {
        uint8_t *target = CVPixelBufferGetBaseAddressOfPlane(image, plane);
        size_t stride = CVPixelBufferGetBytesPerRowOfPlane(image, plane);
        for (uint32_t row = 0; row < height >> plane; row++, pixels += width) memcpy(target + row * stride, pixels, width);
    }
    CVPixelBufferUnlockBaseAddress(image, 0);
    // The next look gets the picture that replaced this one meanwhile.
    if (broadcast_is_intact(_broadcast, sequence)) {
        _seen = sequence;
        return image;
    }
    CVPixelBufferRelease(image);
    return NULL;
}

#endif

- (void)took:(CVPixelBufferRef)image {
    if (!image || self.stopped) return;
    CVPixelBufferRetain(image);
    CVPixelBufferRelease(_latest);
    _latest = image;
    _sent = false;
    [self send];
}

- (void)send {
    if (!_latest || self.stopped || _encodingFailed || !self.pending(self.context)) return;
#if !TARGET_OS_OSX
    // The next look replaces a picture from a broadcast that has ended meanwhile.
    if (![self isCurrent]) return;
#endif
    [self submit:_latest];
    _sent = _delivered;
    if (_delivered) _wanted--;
}

#if !TARGET_OS_OSX
- (bool)isCurrent {
    return _generation == atomic_load(&generation) && (!_run || liveRun(_broadcast, _lock) == _run);
}
#endif

- (void)request {
    dispatch_async(_frames, ^{
        self->_wanted++;
        if (!self->_sent) [self send];
        [self repeat];
    });
}

// The session may have no room for a picture yet, and a still window makes no other. So this
// goes on until Windows has what it asked for.
- (void)repeat {
    if (_repeating || _wanted <= 0 || self.stopped) return;
    _repeating = true;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, RepeatTime), _frames, ^{
        self->_repeating = false;
        if (self->_wanted > 0) [self send];
        [self repeat];
    });
}

// Something to look at while there is no capture.
- (void)show:(NSString *)text {
    CVPixelBufferRef image = [self draw:text];
    if (!image) return;
    dispatch_async(_frames, ^{
        [self took:image];
        CVPixelBufferRelease(image);
    });
}

- (CVPixelBufferRef)draw:(NSString *)text CF_RETURNS_RETAINED {
    NSDictionary *attributes = @{
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString *)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES,
    };
    CVPixelBufferRef image = NULL;
    if (CVPixelBufferCreate(NULL, self.width, self.height, kCVPixelFormatType_32BGRA,
            (__bridge CFDictionaryRef)attributes, &image)) return NULL;
    CVPixelBufferLockBaseAddress(image, 0);
    CGColorSpaceRef colors = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(image), self.width, self.height, 8,
        CVPixelBufferGetBytesPerRow(image), colors,
        kCGImageAlphaNoneSkipFirst | (CGBitmapInfo)kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(colors);
    if (context) {
        CGContextSetGrayFillColor(context, 0.12, 1);
        CGContextFillRect(context, CGRectMake(0, 0, self.width, self.height));
        CTFontRef font = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, self.height / 20.0, NULL);
        CGColorRef white = CGColorCreateGenericGray(1, 1);
        CFAttributedStringRef string = CFAttributedStringCreate(NULL, (__bridge CFStringRef)text,
            (__bridge CFDictionaryRef)@{
                (__bridge NSString *)kCTFontAttributeName: (__bridge id)font,
                (__bridge NSString *)kCTForegroundColorAttributeName: (__bridge id)white,
            });
        CTLineRef line = CTLineCreateWithAttributedString(string);
        double length = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
        CGContextSetTextPosition(context, (self.width - length) / 2, self.height / 2.0);
        CTLineDraw(line, context);
        CFRelease(line);
        CFRelease(string);
        CGColorRelease(white);
        CFRelease(font);
        CGContextRelease(context);
    }
    CVPixelBufferUnlockBaseAddress(image, 0);
    return image;
}

// For tests: waits until Windows has what it asked for. Encoders can be slow to start.
- (void)settle {
    __block bool done = false;
    for (int i = 0; i < 100 && !done; i++) {
        usleep(RepeatTime / 1000);
        dispatch_sync(_frames, ^{ done = self->_wanted <= 0; });
    }
}

@end

#if TARGET_OS_OSX

// Drive what an app sees before the user picks anything: a picture at once,
// and the same one again for the next request.
int kafes_screen_test_repeat(void *context, Pending pending, Deliver deliver, int width, int height) {
    if (@available(macOS 14.0, *)) {
        @autoreleasepool {
            KafesScreen *screen = [KafesScreen new];
            screen.context = context;
            screen.pending = pending;
            screen.deliver = deliver;
            screen.width = width;
            screen.height = height;
            __block NSString *failure;
            dispatch_sync(cameraQueue(), ^{ failure = [screen prepareEncoder]; });
            if (failure) return 1;
            [screen show:@"Test"];
            [screen request];
            [screen request];
            [screen settle];
            dispatch_sync(cameraQueue(), ^{ [screen shutdown]; });
            return 0;
        }
    }
    return 1;
}

#endif
