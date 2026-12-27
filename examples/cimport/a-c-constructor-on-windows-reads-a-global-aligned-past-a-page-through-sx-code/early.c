extern unsigned long long sx_value(void);

static unsigned long long first, plain;

__attribute__((constructor(101))) static void read_first(void) { first = sx_value(); }
__attribute__((constructor)) static void read_plain(void) { plain = sx_value(); }

unsigned long long seen_first(void) { return first; }
unsigned long long seen_plain(void) { return plain; }
