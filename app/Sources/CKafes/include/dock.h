#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// One private staging buffer per connection for large Dock app repaints.
// The caller owns the mapping and must close the descriptor after sending it.
enum { KAFES_DOCK_CAPACITY = 32 * 1024 * 1024 };
void *kafes_dock_create(int *reader);
int kafes_dock_send_reader(int socket, int reader);
void *kafes_dock_receive(int socket);

// A decoded picture for the CPU to convert when the GPU cannot. See KafesPicture for the sizes.
typedef struct {
    const uint8_t *luma, *chroma;
    size_t luma_stride, chroma_stride;
    uint32_t mapped_width, mapped_height, content_width, content_height;
    bool opaque;
} KafesPlanes;
// Paints a region of the premultiplied BGRA rows of the whole content.
void kafes_picture_convert(const KafesPlanes *picture, uint8_t *bgra, size_t stride,
                           size_t x, size_t y, size_t width, size_t height);
