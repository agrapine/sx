// Each OS thread has a default ring. A fiber scheduler makes the ring of
// the running fiber active with sx_trace_swap so the trace follows the
// fiber when it resumes on another thread.

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#define SX_TRACE_CAP 32

// `count` is the logical length (saturating at CAP); `head` is the index of
// the next write. When count == CAP the ring has wrapped and `frame_at(0)` is
// the oldest *surviving* frame (at `head`), not slot 0. The layout MUST match
// `Ring` in library/modules/std/trace.sx.
typedef struct {
    uint64_t frames[SX_TRACE_CAP];
    uint32_t count;
    uint32_t head;
    uint32_t truncated; // 0/1: did any frame get overwritten
} SxTraceRing;

static _Thread_local SxTraceRing sx_trace_own;
// Null selects the thread's own ring (`sx_trace_own`).
static _Thread_local SxTraceRing *sx_trace_active;

// The thread's active ring. A fiber that parks can resume on another OS thread,
// so no caller may keep a thread-local address across a call that can switch
// fibers: every operation reads it here, once, and never parks while it holds
// it. `noinline` keeps an optimizer from moving the thread-local read into a
// caller and reusing it after a switch.
__attribute__((noinline)) static SxTraceRing *sx_trace_ring(void) {
    SxTraceRing *r = sx_trace_active;
    return r ? r : &sx_trace_own;
}

// Make `ring` the calling thread's active ring, or restore the thread's own
// ring (`sx_trace_own`) when `ring` is NULL, and return the ring that was
// active.
SxTraceRing *sx_trace_swap(SxTraceRing *ring) {
    SxTraceRing *prev = sx_trace_ring();
    sx_trace_active = ring;
    return prev;
}

void sx_trace_push(uint64_t frame) {
    SxTraceRing *r = sx_trace_ring();
    r->frames[r->head] = frame;
    r->head = (r->head + 1u) % SX_TRACE_CAP;
    if (r->count < SX_TRACE_CAP) {
        r->count += 1u;
    } else {
        // Ring full: the write above overwrote the oldest frame.
        r->truncated = 1u;
    }
}

void sx_trace_clear(void) {
    SxTraceRing *r = sx_trace_ring();
    r->count = 0u;
    r->head = 0u;
    r->truncated = 0u;
}

uint32_t sx_trace_len(void) {
    return sx_trace_ring()->count;
}

uint32_t sx_trace_truncated(void) {
    return sx_trace_ring()->truncated;
}

// Frame `i` in oldest-to-newest order, 0-based over the surviving frames.
// Out-of-range returns 0 (a frame value of 0 is never a valid PC / packed id).
uint64_t sx_trace_frame_at(uint32_t i) {
    SxTraceRing *r = sx_trace_ring();
    if (i >= r->count) return 0u;
    // When wrapped (count == CAP), the oldest surviving frame is at `head`;
    // otherwise frames start at slot 0.
    uint32_t base = (r->count == SX_TRACE_CAP) ? r->head : 0u;
    return r->frames[(base + i) % SX_TRACE_CAP];
}

// Keep the layout in sync with emitTraceFrame in compiler/backend/llvm/ops.sx
// and Frame in library/modules/std/trace.sx.
typedef struct { const char *ptr; int64_t len; } SxStr;
typedef struct { SxStr file; int32_t line; int32_t col; SxStr func; SxStr line_text; } SxFrame;

// The failable-`main` entry-point reporter (ERR step E4.2). Called by the
// emitted main wrapper when an error reaches the function boundary: prints the
// unhandled-error header (with the `Owner.Member` spelling passed in — the
// compiler resolves it from the qualified-name table) followed by the surviving trace
// frames, all to stderr. `name` is borrowed (a `string` slice, not NUL-
// terminated), so `name_len` bounds the print. The frame format mirrors
// trace.sx's `to_string` — `func at file:line:col`.
void sx_trace_report_unhandled(uint32_t tag, const char *name, size_t name_len) {
    (void)tag;
    fprintf(stderr, "error: unhandled error reached main: %.*s\n",
            (int)name_len, name ? name : "");
    uint32_t n = sx_trace_len();
    if (n == 0u) return;
    fprintf(stderr, "error return trace (most recent call last):\n");
    if (sx_trace_truncated() != 0u) {
        fprintf(stderr, "  ... older frames omitted (buffer full)\n");
    }
    for (uint32_t i = 0u; i < n; i++) {
        const SxFrame *f = (const SxFrame *)(uintptr_t)sx_trace_frame_at(i);
        fprintf(stderr, "  %.*s at %.*s:%d:%d\n",
                (int)f->func.len, f->func.ptr,
                (int)f->file.len, f->file.ptr,
                f->line, f->col);
        if (f->line_text.len > 0) {
            fprintf(stderr, "    %.*s\n", (int)f->line_text.len, f->line_text.ptr);
            fprintf(stderr, "    %*s^\n", f->col > 0 ? f->col - 1 : 0, "");
        }
    }
}
