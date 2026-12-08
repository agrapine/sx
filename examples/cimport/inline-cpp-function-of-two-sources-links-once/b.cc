inline __attribute__((noinline)) int shared() { return 20; }
extern "C" int from_b(void) { return shared() + 2; }
