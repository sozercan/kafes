// Gives a runner a Retina display of its own and keeps it until killed.
#import <AppKit/AppKit.h>
@interface CGVirtualDisplayDescriptor : NSObject
@property(retain) dispatch_queue_t queue; @property(retain) NSString *name;
@property unsigned int maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum;
@property CGSize sizeInMillimeters; @property CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint;
@property(copy) void (^terminationHandler)(id, id);
@end
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned)w height:(unsigned)h refreshRate:(double)r;
@end
@interface CGVirtualDisplaySettings : NSObject
@property unsigned int hiDPI; @property(retain) NSArray *modes;
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(id)d; - (BOOL)applySettings:(id)s; @property(readonly) unsigned int displayID;
@end
int main(int argc, char **argv) { @autoreleasepool {
    unsigned w = 1600, h = 1000;
    CGVirtualDisplayDescriptor *d = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
    d.queue = dispatch_get_main_queue(); d.name = @"Shots"; d.maxPixelsWide = w * 2; d.maxPixelsHigh = h * 2;
    d.sizeInMillimeters = CGSizeMake(345, 215); d.vendorID = 0x1234; d.productID = 0x5678; d.serialNum = 1;
    d.redPrimary = CGPointMake(.680, .320); d.greenPrimary = CGPointMake(.265, .690);
    d.bluePrimary = CGPointMake(.150, .060); d.whitePoint = CGPointMake(.3127, .3290);
    CGVirtualDisplay *v = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d];
    CGVirtualDisplaySettings *s = [NSClassFromString(@"CGVirtualDisplaySettings") new];
    s.hiDPI = 1; s.modes = @[[[NSClassFromString(@"CGVirtualDisplayMode") alloc] initWithWidth:w height:h refreshRate:60]];
    BOOL ok = [v applySettings:s];
    NSLog(@"display %u settings %d", v.displayID, ok);
    sleep(2);
    uint32_t n; CGDirectDisplayID ids[8]; CGGetOnlineDisplayList(8, ids, &n);
    // Mirror every other display to it, so that it is the only and main one.
    CGDisplayConfigRef c; CGBeginDisplayConfiguration(&c);
    for (uint32_t i = 0; i < n; i++) if (ids[i] != v.displayID) CGConfigureDisplayMirrorOfDisplay(c, ids[i], v.displayID);
    NSLog(@"mirror %d", CGCompleteDisplayConfiguration(c, kCGConfigureForSession));
    sleep(2);
    CGDisplayModeRef m = CGDisplayCopyDisplayMode(v.displayID);
    NSLog(@"mode %zux%zu points, %zux%zu pixels, main %u", CGDisplayModeGetWidth(m), CGDisplayModeGetHeight(m),
          CGDisplayModeGetPixelWidth(m), CGDisplayModeGetPixelHeight(m), CGMainDisplayID());
    [[NSRunLoop mainRunLoop] run];
} }
