#include "kafes.h"
#include "dock.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

void *kafes_dock_create(int *reader) {
    // The name never crosses the socket. The mapping disappears when the
    // last process releases it.
    char name[32];
    snprintf(name, sizeof(name), "/kf%08x%08x%08x", arc4random(), arc4random(), arc4random());
    int writer = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
    if (writer < 0) return NULL;
    void *base = MAP_FAILED;
    if (shm_unlink(name) == 0 && ftruncate(writer, KAFES_DOCK_CAPACITY) == 0) {
        base = mmap(NULL, KAFES_DOCK_CAPACITY, PROT_READ | PROT_WRITE, MAP_SHARED, writer, 0);
    }
    if (base == MAP_FAILED) {
        close(writer);
        return NULL;
    }
    *reader = writer;
    return base;
}

// Pass exactly one descriptor beside a single byte. The ordinary stream
// reader stops at the preceding frame header before calling recvmsg.
int kafes_dock_send_reader(int socket, int reader) {
    char byte = 0;
    struct iovec data = {&byte, 1};
    union { struct cmsghdr align; char bytes[CMSG_SPACE(sizeof(int))]; } control = {0};
    struct msghdr msg = {.msg_iov = &data, .msg_iovlen = 1, .msg_control = &control,
                         .msg_controllen = sizeof(control)};
    struct cmsghdr *header = CMSG_FIRSTHDR(&msg);
    header->cmsg_level = SOL_SOCKET;
    header->cmsg_type = SCM_RIGHTS;
    header->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(header), &reader, sizeof(reader));
    ssize_t sent;
    do { sent = sendmsg(socket, &msg, 0); } while (sent < 0 && errno == EINTR);
    return sent == 1;
}

void *kafes_dock_receive(int socket) {
    char byte;
    struct iovec data = {&byte, 1};
    union { struct cmsghdr align; char bytes[CMSG_SPACE(sizeof(int))]; } control = {0};
    struct msghdr msg = {.msg_iov = &data, .msg_iovlen = 1, .msg_control = &control,
                         .msg_controllen = sizeof(control)};
    ssize_t received;
    do { received = recvmsg(socket, &msg, 0); } while (received < 0 && errno == EINTR);
    if (received != 1) return NULL;
    struct cmsghdr *header = CMSG_FIRSTHDR(&msg);
    if (!header || header->cmsg_level != SOL_SOCKET || header->cmsg_type != SCM_RIGHTS ||
        header->cmsg_len != CMSG_LEN(sizeof(int))) return NULL;
    int reader;
    memcpy(&reader, CMSG_DATA(header), sizeof(reader));
    struct stat info;
    void *base = MAP_FAILED;
    if (!(msg.msg_flags & MSG_CTRUNC) && fstat(reader, &info) == 0 &&
        (info.st_mode & S_IFMT) == 0 && info.st_size == KAFES_DOCK_CAPACITY &&
        (fcntl(reader, F_GETFL) & O_ACCMODE) == O_RDWR) {
        base = mmap(NULL, KAFES_DOCK_CAPACITY, PROT_READ | PROT_WRITE, MAP_SHARED, reader, 0);
    }
    close(reader);
    return base == MAP_FAILED ? NULL : base;
}
