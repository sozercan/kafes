#import <XCTest/XCTest.h>
#include "broadcast.h"

static BroadcastTime at(uint64_t clock) {
    return (BroadcastTime){clock, 1000000 + clock};
}

// The two ends open the file on their own, as the app and its extension do.
@interface BroadcastTests : XCTestCase
@end

@implementation BroadcastTests {
    NSString *_path;
    Broadcast *_app, *_extension;
    int _appLock, _extensionLock;
}

- (BOOL)setUpWithError:(NSError **)error {
    _path = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    _app = broadcast_open(_path.fileSystemRepresentation, &_appLock);
    _extension = broadcast_open(_path.fileSystemRepresentation, &_extensionLock);
    if (_app && _extension) return YES;
    if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
    return NO;
}

- (void)tearDown {
    if (_app) broadcast_close(_app, _appLock);
    if (_extension) broadcast_close(_extension, _extensionLock);
    unlink(_path.fileSystemRepresentation);
}

- (bool)beginAt:(uint64_t)now {
    return broadcast_lock(_extensionLock) && broadcast_begin(_extension, _extensionLock, at(now));
}

// As the user does in the sheet of the app.
- (bool)start {
    broadcast_permit(_app, 100);
    broadcast_invite(_app, true, at(100));
    return [self beginAt:100];
}

- (void)testABroadcastNeedsAnInvitation {
    XCTAssertFalse([self beginAt:100]);
    broadcast_permit(_app, 100);
    // From Control Center.
    XCTAssertFalse([self beginAt:100]);
    broadcast_invite(_app, true, at(100));
    XCTAssertFalse(broadcast_live(_app, _appLock, 100));
    XCTAssertTrue([self beginAt:100]);
    XCTAssertTrue(broadcast_live(_app, _appLock, 100));
    // It is good for one.
    XCTAssertFalse([self beginAt:100]);
}

- (void)testABroadcastEndsWithItsConnection {
    XCTAssertTrue([self start]);
    // The same connection comes back after an interruption.
    broadcast_permit(_app, 100);
    XCTAssertTrue(broadcast_live(_app, _appLock, 100));
    broadcast_revoke(_app);
    XCTAssertFalse(broadcast_live(_app, _appLock, 100));
    broadcast_permit(_app, 100);
    XCTAssertFalse(broadcast_live(_app, _appLock, 100));
    XCTAssertFalse(broadcast_is_permitted(_extension, 100));
}

- (void)testWindowSharingCancelsACountdownButCannotReplaceALiveBroadcast {
    XCTAssertTrue([self start]);
    XCTAssertFalse(broadcast_select_window(_app, _appLock));
    XCTAssertTrue(broadcast_live(_app, _appLock, 100));
    broadcast_end(_extension);
    flock(_extensionLock, LOCK_UN);
    broadcast_invite(_app, true, at(100));
    XCTAssertTrue(broadcast_select_window(_app, _appLock));
    XCTAssertFalse([self beginAt:101]);
    broadcast_invite(_app, true, at(101));
    XCTAssertTrue([self beginAt:101]);
}

- (void)testACountdownForTheLastConnectionStartsNothing {
    broadcast_permit(_app, 100);
    broadcast_invite(_app, true, at(100));
    broadcast_revoke(_app);
    broadcast_permit(_app, 100);
    XCTAssertFalse([self beginAt:100]);
}

- (void)testAnInvitationEndsByItself {
    broadcast_permit(_app, 100);
    broadcast_invite(_app, true, at(100));
    XCTAssertFalse([self beginAt:100 + BroadcastInvitation]);
    broadcast_invite(_app, true, at(100));
    XCTAssertTrue([self beginAt:100 + BroadcastInvitation - 1]);
}

- (void)testAnInvitationDoesNotOutliveARestart {
    broadcast_permit(_app, 100);
    broadcast_invite(_app, true, at(100));
    // The clock is where it was, a minute later.
    BroadcastTime restarted = {100, at(100).date + 60};
    XCTAssertFalse(broadcast_lock(_extensionLock) && broadcast_begin(_extension, _extensionLock, restarted));
}

- (void)testABroadcastEndsWithoutTheApp {
    XCTAssertTrue([self start]);
    XCTAssertTrue(broadcast_is_permitted(_extension, 100 + BroadcastPatience - 1));
    XCTAssertFalse(broadcast_is_permitted(_extension, 100 + BroadcastPatience));
    // The clock starts over with the device.
    XCTAssertFalse(broadcast_is_permitted(_extension, 10));
    // The app comes back too late for this one, but the user can start another.
    broadcast_beat(_app, 100 + BroadcastPatience);
    XCTAssertFalse(broadcast_is_permitted(_extension, 100 + BroadcastPatience));
    broadcast_invite(_app, true, at(100 + BroadcastPatience));
    XCTAssertTrue([self beginAt:100 + BroadcastPatience]);
}

- (void)testABroadcastGoesOnWithTheApp {
    XCTAssertTrue([self start]);
    for (uint64_t now = 100; now < 400; now += 5) {
        XCTAssertTrue(broadcast_is_permitted(_extension, now));
        broadcast_beat(_app, now);
    }
}

- (void)testNothingStaysOfABroadcastThatWasKilled {
    XCTAssertTrue([self start]);
    memset(broadcast_next(_extension, 4, 2), 7, 12);
    broadcast_publish(_extension);
    uint64_t sequence;
    uint32_t width, height;
    const uint8_t *pixels = broadcast_last(_app, &sequence, &width, &height);
    XCTAssert(pixels);
    if (!pixels) return;
    // Not while it runs.
    XCTAssertFalse(broadcast_sweep(_app, _appLock));
    XCTAssertEqual(pixels[0], 7);
    broadcast_close(_extension, _extensionLock);
    _extension = NULL;
    XCTAssertFalse(broadcast_live(_app, _appLock, 100));
    // As if it was killed while it erased them.
    _app->slots[0].width = _app->slots[1].width = 0;
    broadcast_sweep(_app, _appLock);
    XCTAssertEqual(pixels[0], 0);
    // Whoever was copying it notices.
    XCTAssertFalse(broadcast_is_intact(_app, sequence));
}

- (void)testTheAppReadsOnlyWholePictures {
    XCTAssertTrue([self start]);
    uint64_t sequence;
    uint32_t width, height;
    XCTAssert(!broadcast_last(_app, &sequence, &width, &height));

    memset(broadcast_next(_extension, 4, 2), 7, 12);
    XCTAssert(!broadcast_last(_app, &sequence, &width, &height));
    broadcast_publish(_extension);
    const uint8_t *pixels = broadcast_last(_app, &sequence, &width, &height);
    XCTAssert(pixels);
    if (!pixels) return;
    XCTAssert(pixels[0] == 7 && pixels[11] == 7);
    XCTAssertEqual(width, 4u);
    XCTAssertEqual(height, 2u);

    // The next picture goes elsewhere. From the one after it, this one can be overwritten.
    memset(broadcast_next(_extension, 4, 2), 8, 12);
    XCTAssert(pixels[0] == 7 && broadcast_is_intact(_app, sequence));
    broadcast_publish(_extension);
    XCTAssertFalse(broadcast_is_intact(_app, sequence));
}

- (void)testPicturesAreForWhoeverReads {
    XCTAssertFalse(broadcast_is_read(_extension, 100));
    broadcast_read(_app, 100);
    XCTAssertTrue(broadcast_is_read(_extension, 102));
    XCTAssertFalse(broadcast_is_read(_extension, 103));
    // From before a restart.
    XCTAssertFalse(broadcast_is_read(_extension, 10));
}

- (void)testTheLockAloneIsNoBroadcast {
    XCTAssertTrue([self start]);
    uint32_t first = broadcast_live(_app, _appLock, 100);
    XCTAssertNotEqual(first, 0u);
    // It ends, but still has the lock.
    broadcast_end(_extension);
    XCTAssertEqual(broadcast_live(_app, _appLock, 100), 0u);
    // Pictures of the first one are not for the second.
    XCTAssertTrue([self start]);
    XCTAssertNotEqual(broadcast_live(_app, _appLock, 100), 0u);
    XCTAssertNotEqual(broadcast_live(_app, _appLock, 100), first);
}

- (void)testABroadcastDoesNotWaitLongForTheLock {
    XCTAssertEqual(flock(_appLock, LOCK_EX), 0);
    XCTAssertFalse(broadcast_lock(_extensionLock));
    flock(_appLock, LOCK_UN);
    XCTAssertTrue(broadcast_lock(_extensionLock));
}

- (void)testNoPictureIsLargerThanItsPlace {
    XCTAssert(broadcast_next(_extension, BroadcastWidth, BroadcastHeight));
    XCTAssert(!broadcast_next(_extension, BroadcastWidth + 2, BroadcastHeight));
    XCTAssert(!broadcast_next(_extension, 0, 2));
    XCTAssert(!broadcast_next(_extension, 3, 2));
}

- (void)testANewBroadcastStartsEmpty {
    XCTAssertTrue([self start]);
    broadcast_next(_extension, 4, 2);
    broadcast_publish(_extension);
    XCTAssertTrue([self start]);
    uint64_t sequence;
    uint32_t width, height;
    XCTAssert(!broadcast_last(_app, &sequence, &width, &height));
}

@end
