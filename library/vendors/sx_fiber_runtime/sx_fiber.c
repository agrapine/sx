// The worker of the current thread of a fiber scheduler (std/evented.sx).
//
// A separately-linked C helper, for the reason of `sx_trace.c`: the ORC JIT
// does not initialise the TLS of the objects it adds. Each function is
// `noinline`: a fiber can park on one thread and go on on another, so no
// caller keeps the address of the slot across a call that can park.

static _Thread_local void *sx_fiber_worker_slot;

__attribute__((noinline)) void *sx_fiber_worker(void) {
    return sx_fiber_worker_slot;
}

__attribute__((noinline)) void sx_fiber_set_worker(void *w) {
    sx_fiber_worker_slot = w;
}
