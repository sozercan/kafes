// The encoder and stream shared by the camera and the screen, both of which
// Windows sees as cameras.
#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <TargetConditionals.h>

typedef bool (*Pending)(void *);
typedef bool (*Deliver)(void *, const uint8_t *, size_t);
typedef void (*ReleaseContext)(void *);

enum { FPS = 30 };

// Release temporary images after every capture operation, including during a long stream.
static inline dispatch_queue_t captureQueue(const char *label) {
    return dispatch_queue_create(label, dispatch_queue_attr_make_with_autorelease_frequency(
        DISPATCH_QUEUE_SERIAL, DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM));
}

// Discovery, startup and shutdown run here, one at a time.
dispatch_queue_t cameraQueue(void);

@interface KafesCamera : NSObject {
@protected
    dispatch_queue_t _frames;
    CVPixelBufferRef _latest;
    bool _encodingFailed;
    // Whether Windows gets the last picture that was submitted.
    bool _delivered;
}
@property(atomic) BOOL stopped;
@property(nonatomic) int width;
@property(nonatomic) int height;
@property(nonatomic) void *context;
@property(nonatomic) Pending pending;
@property(nonatomic) Deliver deliver;
@property(nonatomic) ReleaseContext releaseContext;

// On cameraQueue. Returns nil once pictures can come, or why they cannot.
- (NSString *)start;
- (void)shutdown;
- (void)fail:(NSString *)reason;
- (NSString *)prepareEncoder;
// On _frames.
- (void)submit:(CVPixelBufferRef)image;
// Whether the user still shares what the last picture shows.
- (bool)isCurrent;
// On any thread.
- (void)request;
@end

API_AVAILABLE(macos(14.0))
@interface KafesScreen : KafesCamera
@end
