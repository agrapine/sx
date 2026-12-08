int shared() { return 1; }
extern "C" int from_a(void) { return shared(); }
