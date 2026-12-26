#ifdef __EMSCRIPTEN__
#include <poll.h>

// Emscripten releases differ on the width of nfds_t on wasm64.
int sx_wasm_poll(struct pollfd *fds, unsigned count, int timeout_ms) {
    return poll(fds, count, timeout_ms);
}
#endif
