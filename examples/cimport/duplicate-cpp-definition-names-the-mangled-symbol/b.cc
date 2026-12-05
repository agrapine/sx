int shared() { return 2; }
extern "C" int from_b(void) { return shared(); }
