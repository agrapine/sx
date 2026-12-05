inline __attribute__((noinline)) int shared() { return 20; }
extern "C" int from_a(void) { return shared() + 1; }
