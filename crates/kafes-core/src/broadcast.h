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
#include <unistd.h>

// No picture is larger than Windows was promised.
enum { BroadcastWidth = 1920, BroadcastHeight = 1080 };

typedef struct {
    // The number of the last complete picture, which is in slot `sequence % 2`.
    _Atomic uint64_t sequence;
    // Set by the app when the connection that this was started for is over.
    _Atomic uint32_t stop;
    struct {
        // Zero without a picture. Both are even.
        uint32_t width, height;
        // NV12 in video range, without padding: the rows of Y, then those of CbCr.
        uint8_t pixels[BroadcastWidth * BroadcastHeight * 3 / 2];
    } slots[2];
} Broadcast;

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

// Leaves nothing of the screen in the file.
static inline void broadcast_clear(Broadcast *broadcast) {
    memset(broadcast->slots, 0, sizeof(broadcast->slots));
}

// MARK: The extension

// The lock says that a broadcast runs, and goes away with the process whatever happens.
static inline bool broadcast_begin(Broadcast *broadcast, int descriptor) {
    if (flock(descriptor, LOCK_EX)) return false;
    broadcast_clear(broadcast);
    atomic_store(&broadcast->stop, 0);
    return true;
}

// Where the next picture goes. The app does not read there until `broadcast_publish`.
static inline uint8_t *broadcast_next(Broadcast *broadcast, uint32_t width, uint32_t height) {
    if (!width || !height || width > BroadcastWidth || height > BroadcastHeight || width % 2 || height % 2) return NULL;
    unsigned slot = (atomic_load(&broadcast->sequence) + 1) % 2;
    broadcast->slots[slot].width = width;
    broadcast->slots[slot].height = height;
    return broadcast->slots[slot].pixels;
}

static inline void broadcast_publish(Broadcast *broadcast) {
    atomic_fetch_add(&broadcast->sequence, 1);
}

// MARK: The app

static inline bool broadcast_is_live(int descriptor) {
    if (flock(descriptor, LOCK_SH | LOCK_NB)) return errno == EWOULDBLOCK;
    flock(descriptor, LOCK_UN);
    return false;
}

// The last picture, or NULL. Copy it, and then ask `broadcast_is_intact` whether it stayed whole.
static inline const uint8_t *broadcast_last(Broadcast *broadcast, uint64_t *sequence, uint32_t *width, uint32_t *height) {
    *sequence = atomic_load(&broadcast->sequence);
    unsigned slot = *sequence % 2;
    *width = broadcast->slots[slot].width;
    *height = broadcast->slots[slot].height;
    if (!*width || !*height || *width > BroadcastWidth || *height > BroadcastHeight || *width % 2 || *height % 2) return NULL;
    return broadcast->slots[slot].pixels;
}

static inline bool broadcast_is_intact(Broadcast *broadcast, uint64_t sequence) {
    atomic_thread_fence(memory_order_acquire);
    return atomic_load(&broadcast->sequence) == sequence;
}
