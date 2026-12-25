#import <XCTest/XCTest.h>
#include "broadcast.h"

// The two ends open the file on their own, as the app and its extension do.
@interface BroadcastTests : XCTestCase
@end

@implementation BroadcastTests {
    NSString *_path;
    Broadcast *_app, *_extension;
    int _appLock, _extensionLock;
}

- (void)setUp {
    _path = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    _app = broadcast_open(_path.fileSystemRepresentation, &_appLock);
    _extension = broadcast_open(_path.fileSystemRepresentation, &_extensionLock);
    XCTAssert(_app && _extension);
}

- (void)tearDown {
    broadcast_close(_app, _appLock);
    if (_extension) broadcast_close(_extension, _extensionLock);
    unlink(_path.fileSystemRepresentation);
}

- (void)testTheAppSeesWhetherABroadcastRuns {
    XCTAssertFalse(broadcast_is_live(_app, _appLock));
    XCTAssertTrue(broadcast_begin(_extension, _extensionLock));
    XCTAssertTrue(broadcast_is_live(_app, _appLock));
    broadcast_close(_extension, _extensionLock);
    _extension = NULL;
    XCTAssertFalse(broadcast_is_live(_app, _appLock));
}

- (void)testABroadcastForTheLastConnectionIsNotRead {
    broadcast_begin(_extension, _extensionLock);
    broadcast_retire(_app, _appLock, false);
    XCTAssertTrue(broadcast_is_live(_app, _appLock));
    broadcast_retire(_app, _appLock, true);
    XCTAssertFalse(broadcast_is_live(_app, _appLock));
    XCTAssertEqual(atomic_load(&_extension->stop), 1u);
}

- (void)testNothingStaysOfABroadcastThatWasKilled {
    broadcast_begin(_extension, _extensionLock);
    memset(broadcast_next(_extension, 4, 2), 7, 12);
    broadcast_publish(_extension);
    uint64_t sequence;
    uint32_t width, height;
    const uint8_t *pixels = broadcast_last(_app, &sequence, &width, &height);
    broadcast_close(_extension, _extensionLock);
    _extension = NULL;
    broadcast_retire(_app, _appLock, false);
    XCTAssertEqual(pixels[0], 0);
    // Whoever was copying it notices.
    XCTAssertFalse(broadcast_is_intact(_app, sequence));
    XCTAssert(!broadcast_last(_app, &sequence, &width, &height));
}

- (void)testTheAppReadsOnlyWholePictures {
    broadcast_begin(_extension, _extensionLock);
    uint64_t sequence;
    uint32_t width, height;
    XCTAssert(!broadcast_last(_app, &sequence, &width, &height));

    memset(broadcast_next(_extension, 4, 2), 7, 12);
    XCTAssert(!broadcast_last(_app, &sequence, &width, &height));
    broadcast_publish(_extension);
    const uint8_t *pixels = broadcast_last(_app, &sequence, &width, &height);
    XCTAssert(pixels && pixels[0] == 7 && pixels[11] == 7);
    XCTAssertEqual(width, 4u);
    XCTAssertEqual(height, 2u);

    // The next picture goes elsewhere. From the one after it, this one can be overwritten.
    memset(broadcast_next(_extension, 4, 2), 8, 12);
    XCTAssert(pixels[0] == 7 && broadcast_is_intact(_app, sequence));
    broadcast_publish(_extension);
    XCTAssertFalse(broadcast_is_intact(_app, sequence));
}

- (void)testNoPictureIsLargerThanItsPlace {
    XCTAssert(broadcast_next(_extension, BroadcastWidth, BroadcastHeight));
    XCTAssert(!broadcast_next(_extension, BroadcastWidth + 2, BroadcastHeight));
    XCTAssert(!broadcast_next(_extension, 0, 2));
    XCTAssert(!broadcast_next(_extension, 3, 2));
}

- (void)testANewBroadcastStartsEmpty {
    broadcast_next(_extension, 4, 2);
    broadcast_publish(_extension);
    atomic_store(&_app->stop, 1);
    broadcast_begin(_extension, _extensionLock);
    uint64_t sequence;
    uint32_t width, height;
    XCTAssert(!broadcast_last(_app, &sequence, &width, &height));
    XCTAssertEqual(atomic_load(&_extension->stop), 0u);
}

@end
