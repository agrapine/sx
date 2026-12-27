static _Thread_local int from_ten = 10;
static _Thread_local char zeroed[64] __attribute__((aligned(64)));

int next_of_thread(void) {
    zeroed[63]++;
    return from_ten++ * 100 + zeroed[63];
}

int is_aligned(void) { return ((unsigned long long)zeroed & 63) == 0; }
