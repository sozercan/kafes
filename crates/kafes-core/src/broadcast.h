// How the broadcast extension of the iOS app hands pictures of the screen to the app. iOS runs
// the two as separate processes, which share only files of their app group. This maps one.
#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

// No picture is larger than Windows was promised.
enum { BroadcastWidth = 1920, BroadcastHeight = 1080 };

typedef struct {
    // The number of the last complete picture, which is in slot `sequence % 2`.
    _Atomic uint64_t sequence;
    // Which connection may have a broadcast now, or 0, and which one the running broadcast is for.
    _Atomic uint32_t permit, permits, holder;
    // The number of the last broadcast, never 0.
    _Atomic uint32_t run;
    // The permit that the user is about to use, from the sheet in the app, or 0.
    _Atomic uint32_t invited;
    // Until when that is so, on both clocks of `BroadcastTime`.
    _Atomic uint64_t invited_until, invited_until_date;
    // When the app last said that its connection goes on, in seconds of `broadcast_clock`.
    _Atomic uint64_t alive;
    // When the app last looked for a picture, in seconds of `broadcast_clock`.
    _Atomic uint64_t read;
    // Whether there may be pictures, and whether they are being erased.
    _Atomic uint32_t used, clearing;
    struct {
        // Zero without a picture. Both are even.
        uint32_t width, height;
        // NV12 in video range, without padding: the rows of Y, then those of CbCr.
        uint8_t pixels[BroadcastWidth * BroadcastHeight * 3 / 2];
    } slots[2];
} Broadcast;

// How long a broadcast goes on without a word from the app: iOS ended or suspended it, and nobody
// sees the pictures. A lock would tell sooner, but iOS ends an app that is suspended with one.
enum { BroadcastPatience = 60 };

// How long an invitation is good for, which includes the countdown of iOS.
enum { BroadcastInvitation = 10 };

// The same for both processes.
static inline uint64_t broadcast_clock(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec;
}

// The clock above starts over with the device, and the file stays. So an invitation from before
// could look like a new one, if it did not have a date too.
typedef struct {
    uint64_t clock, date;
} BroadcastTime;

static inline BroadcastTime broadcast_time(void) {
    return (BroadcastTime){broadcast_clock(), (uint64_t)time(NULL)};
}

static inline bool broadcast_is_soon(uint64_t until, uint64_t now) {
    // Both are whole seconds, which have begun already.
    return now < until && until <= now + 2 * BroadcastInvitation;
}

// Returns NULL if it fails. The descriptor is for the lock.
static inline Broadcast *broadcast_open(const char *path, int *descriptor) {
    int file = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    if (file < 0) return NULL;
    void *memory = ftruncate(file, sizeof(Broadcast)) ? MAP_FAILED
        : mmap(NULL, sizeof(Broadcast), PROT_READ | PROT_WRITE, MAP_SHARED, file, 0);
    if (memory == MAP_FAILED) {
        close(file);
        return NULL;
    }
    *descriptor = file;
    return (Broadcast *)memory;
}

static inline void broadcast_close(Broadcast *broadcast, int descriptor) {
    munmap(broadcast, sizeof(Broadcast));
    close(descriptor);
}

// Leaves nothing of the screen in the file. Only with the exclusive lock.
static inline void broadcast_clear(Broadcast *broadcast) {
    if (!atomic_load(&broadcast->used)) return;
    atomic_store(&broadcast->clearing, 1);
    // Nobody may see an erased pixel without this.
    atomic_thread_fence(memory_order_seq_cst);
    memset(broadcast->slots, 0, sizeof(broadcast->slots));
    atomic_fetch_add(&broadcast->sequence, 1);
    atomic_store(&broadcast->clearing, 0);
    // Only now: a process that ends before this leaves the rest to the next one.
    atomic_store(&broadcast->used, 0);
}

// MARK: The extension

// Whether the app said lately that its connection goes on.
static inline bool broadcast_is_attended(Broadcast *broadcast, uint64_t now) {
    uint64_t alive = atomic_load(&broadcast->alive);
    // A word from the future is from before a restart, unless it has just come.
    return alive <= now + 5 && now < alive + BroadcastPatience;
}

// Whether the connection that the broadcast is for goes on.
static inline bool broadcast_is_permitted(Broadcast *broadcast, uint64_t now) {
    // In the opposite order of `broadcast_beat`. Else this could take the old permit with the new
    // word, for a broadcast that is over.
    if (!broadcast_is_attended(broadcast, now)) return false;
    uint32_t permit = atomic_load(&broadcast->permit);
    return permit && permit == atomic_load(&broadcast->holder);
}

// Call this before `broadcast_begin`, which needs the time from after it. The app has the lock for
// a moment while it sweeps, and so can a broadcast that is just ending. The lock goes away with
// the process whatever happens.
static inline bool broadcast_lock(int descriptor) {
    for (int attempt = 0; attempt < 100; attempt++) {
        if (!flock(descriptor, LOCK_EX | LOCK_NB)) return true;
        if (errno != EWOULDBLOCK && errno != EINTR) return false;
        usleep(10000);
    }
    return false;
}

// Starts the broadcast that the user chose in the app, for the connection of then. False if there
// is none, or if it is over. Gives the lock back then.
static inline bool broadcast_begin(Broadcast *broadcast, int descriptor, BroadcastTime now) {
    // One that was killed left its own.
    atomic_store(&broadcast->holder, 0);
    broadcast_clear(broadcast);
    if (!(atomic_fetch_add(&broadcast->run, 1) + 1)) atomic_fetch_add(&broadcast->run, 1);
    // In the opposite order of `broadcast_invite`, so that these are not older than the invitation.
    uint32_t invited = atomic_exchange(&broadcast->invited, 0);
    bool isInvited = broadcast_is_soon(atomic_load(&broadcast->invited_until), now.clock)
        && broadcast_is_soon(atomic_load(&broadcast->invited_until_date), now.date);
    atomic_store(&broadcast->holder, isInvited ? invited : 0);
    if (!broadcast_is_permitted(broadcast, now.clock)) {
        atomic_store(&broadcast->holder, 0);
        flock(descriptor, LOCK_UN);
        return false;
    }
    atomic_store(&broadcast->used, 1);
    return true;
}

// Before the process ends or gives the lock back. The app stops to use the pictures first.
static inline void broadcast_end(Broadcast *broadcast) {
    atomic_store(&broadcast->holder, 0);
    broadcast_clear(broadcast);
}

// Whether Windows has the camera open. Else a picture now and then will do.
static inline bool broadcast_is_read(Broadcast *broadcast, uint64_t now) {
    uint64_t read = atomic_load(&broadcast->read);
    return read <= now + 1 && now <= read + 2;
}

// Where the next picture goes. The app does not read there until `broadcast_publish`.
static inline uint8_t *broadcast_next(Broadcast *broadcast, uint32_t width, uint32_t height) {
    if (!width || !height || width > BroadcastWidth || height > BroadcastHeight || width % 2 || height % 2) return NULL;
    unsigned slot = (atomic_load(&broadcast->sequence) + 1) % 2;
    // Whoever still copies the picture that was here sees that there is a newer one.
    atomic_thread_fence(memory_order_seq_cst);
    broadcast->slots[slot].width = width;
    broadcast->slots[slot].height = height;
    return broadcast->slots[slot].pixels;
}

static inline void broadcast_publish(Broadcast *broadcast) {
    atomic_fetch_add(&broadcast->sequence, 1);
}

// MARK: The app

static inline uint32_t broadcast_new_permit(Broadcast *broadcast) {
    uint32_t next = atomic_fetch_add(&broadcast->permits, 1) + 1;
    return next ? next : 1;
}

// Call every few seconds while the connection goes on.
static inline void broadcast_beat(Broadcast *broadcast, uint64_t now) {
    // After too long without this, a broadcast is over for good, even if the extension did not
    // notice yet. The connection can have another one.
    if (atomic_load(&broadcast->permit) && !broadcast_is_attended(broadcast, now)) {
        atomic_store(&broadcast->invited, 0);
        atomic_store(&broadcast->permit, broadcast_new_permit(broadcast));
    }
    atomic_store(&broadcast->alive, now);
}

// Lets a broadcast begin for a connection. One that was for an earlier connection does not count.
static inline void broadcast_permit(Broadcast *broadcast, uint64_t now) {
    broadcast_beat(broadcast, now);
    if (!atomic_load(&broadcast->permit)) atomic_store(&broadcast->permit, broadcast_new_permit(broadcast));
}

// For when the connection is over. The extension notices within a second, and the app at once.
static inline void broadcast_revoke(Broadcast *broadcast) {
    atomic_store(&broadcast->invited, 0);
    atomic_store(&broadcast->permit, 0);
}

// Whether the next broadcast is one that the user is about to start in the app. Call this again
// and again for as long as that is so: it ends by itself, also if iOS suspends the app.
static inline void broadcast_invite(Broadcast *broadcast, bool invited, BroadcastTime now) {
    atomic_store(&broadcast->invited_until, invited ? now.clock + BroadcastInvitation : 0);
    atomic_store(&broadcast->invited_until_date, invited ? now.date + BroadcastInvitation : 0);
    atomic_store(&broadcast->invited, invited ? atomic_load(&broadcast->permit) : 0);
}

// A window presentation and a device broadcast share one outgoing camera. With
// the extension locked out, withdraw any pending countdown. Never preempt it.
static inline bool broadcast_select_window(Broadcast *broadcast, int descriptor) {
    if (flock(descriptor, LOCK_SH | LOCK_NB)) return false;
    atomic_store(&broadcast->invited, 0);
    flock(descriptor, LOCK_UN);
    return true;
}

static inline void broadcast_read(Broadcast *broadcast, uint64_t now) {
    atomic_store(&broadcast->read, now);
}

// The number of the broadcast that runs now, or 0. A picture of another one must not be used.
// Not while the app itself sweeps, which takes the same lock.
static inline uint32_t broadcast_live(Broadcast *broadcast, int descriptor, uint64_t now) {
    if (flock(descriptor, LOCK_SH | LOCK_NB)) {
        // The lock alone also says that one is about to begin or end.
        return errno == EWOULDBLOCK && broadcast_is_permitted(broadcast, now) ? atomic_load(&broadcast->run) : 0;
    }
    flock(descriptor, LOCK_UN);
    return 0;
}

// Clears what is left of a broadcast that iOS ended. False if one runs, which clears it itself.
static inline bool broadcast_sweep(Broadcast *broadcast, int descriptor) {
    if (flock(descriptor, LOCK_EX | LOCK_NB)) return false;
    broadcast_end(broadcast);
    flock(descriptor, LOCK_UN);
    return true;
}

// The last picture, or NULL. Copy it, and then ask `broadcast_is_intact` whether it stayed whole.
static inline const uint8_t *broadcast_last(Broadcast *broadcast, uint64_t *sequence, uint32_t *width, uint32_t *height) {
    *sequence = atomic_load(&broadcast->sequence);
    if (atomic_load(&broadcast->clearing)) return NULL;
    unsigned slot = *sequence % 2;
    *width = broadcast->slots[slot].width;
    *height = broadcast->slots[slot].height;
    if (!*width || !*height || *width > BroadcastWidth || *height > BroadcastHeight || *width % 2 || *height % 2) return NULL;
    return broadcast->slots[slot].pixels;
}

static inline bool broadcast_is_intact(Broadcast *broadcast, uint64_t sequence) {
    atomic_thread_fence(memory_order_acquire);
    return !atomic_load(&broadcast->clearing) && atomic_load(&broadcast->sequence) == sequence;
}

#ifdef __OBJC__
#import <Foundation/Foundation.h>

// In the folder that the two share, or nil in an app that was signed without their app group.
// iOS keeps caches out of backups.
static inline NSString *broadcast_path(void) {
    NSString *group = [NSBundle.mainBundle objectForInfoDictionaryKey:@"KafesAppGroup"];
    if (!group.length) return nil;
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *caches = [[files containerURLForSecurityApplicationGroupIdentifier:group]
        URLByAppendingPathComponent:@"Library/Caches"];
    if (!caches || ![files createDirectoryAtURL:caches withIntermediateDirectories:YES attributes:nil error:NULL]) return nil;
    return [caches URLByAppendingPathComponent:@"screen"].path;
}
#endif
