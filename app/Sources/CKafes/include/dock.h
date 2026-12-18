#pragma once

// One private staging buffer per connection for large Dock app repaints.
// The caller owns the mapping and must close the descriptor after sending it.
enum { KAFES_DOCK_CAPACITY = 32 * 1024 * 1024 };
void *kafes_dock_create(int *reader);
int kafes_dock_send_reader(int socket, int reader);
void *kafes_dock_receive(int socket);
