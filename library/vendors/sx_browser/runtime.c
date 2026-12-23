// The SX system allocator and C libraries share the single Wasm memory.
#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct Block Block;
struct Block {
    size_t bytes;     // Includes the header and alignment padding.
    Block *before;    // Previous block in memory.
    Block *next;
    Block **link;     // Points back into a free list while this block is free.
};

enum {
    ALIGNMENT = _Alignof(max_align_t),
    MIN_BLOCK = sizeof(Block) + ALIGNMENT,
    BIN_COUNT = sizeof(size_t) * CHAR_BIT,
    PAGE_BYTES = 65536
};
_Static_assert(sizeof(Block) % ALIGNMENT == 0, "block payload alignment");

extern Block __heap_base[];
static Block *bins[BIN_COUNT];
static Block *tail;

static unsigned bin(size_t bytes) {
    return BIN_COUNT - 1 - __builtin_clz(bytes);
}

static void insert(Block *block) {
    Block **head = &bins[bin(block->bytes)];
    block->link = head;
    block->next = *head;
    if (*head) (*head)->link = &block->next;
    *head = block;
}

static void unlink_block(Block *block) {
    *block->link = block->next;
    if (block->next) block->next->link = block->link;
    block->link = NULL;
}

static Block *after(Block *block) {
    return (Block *)((uintptr_t)block + block->bytes);
}

// Extra alignment leaves a free block in front of the allocation.
static size_t prefix(Block *block, size_t align) {
    size_t pad = -(uintptr_t)(block + 1) & (align - 1);
    if (pad && pad < MIN_BLOCK) pad += align;
    return pad;
}

static Block *split(Block *block, size_t bytes) {
    Block *suffix = (Block *)((uintptr_t)block + bytes);
    *suffix = (Block){.bytes = block->bytes - bytes, .before = block};
    if (block == tail) tail = suffix;
    else after(block)->before = suffix;
    block->bytes = bytes;
    return suffix;
}

static Block *reserve(size_t bytes, size_t align) {
    for (unsigned i = bin(bytes); i < BIN_COUNT; ++i) {
        for (Block *b = bins[i]; b; b = b->next) {
            if (b->bytes < bytes || prefix(b, align) > b->bytes - bytes) continue;
            unlink_block(b);
            return b;
        }
    }

    Block *b = tail ? after(tail) : __heap_base;
    uint64_t total = (uint64_t)bytes + prefix(b, align);
    uint64_t end = (uintptr_t)b + total;
    if (end > UINTPTR_MAX) return NULL;
    size_t pages = (end + PAGE_BYTES - 1) / PAGE_BYTES;
    size_t current = __builtin_wasm_memory_size(0);
    if (pages > current && __builtin_wasm_memory_grow(0, pages - current) == SIZE_MAX)
        return NULL;
    *b = (Block){.bytes = (size_t)total, .before = tail};
    tail = b;
    return b;
}

void *sx_wasm_alloc(uint64_t size, uint64_t align) {
    if (!align || (align & (align - 1)) || align > SIZE_MAX) return NULL;
    if (size > SIZE_MAX - sizeof(Block) - (ALIGNMENT - 1)) return NULL;
    if (!size) size = 1;
    size_t bytes = sizeof(Block) + ((size + ALIGNMENT - 1) & ~(ALIGNMENT - 1));
    Block *b = reserve(bytes, align);
    if (!b) return NULL;
    size_t pad = prefix(b, align);
    if (pad) {
        Block *prefix_block = b;
        b = split(b, pad);
        insert(prefix_block);
    }
    if (b->bytes - bytes >= MIN_BLOCK) insert(split(b, bytes));
    return b + 1;
}

void *malloc(size_t size) {
    return sx_wasm_alloc(size, ALIGNMENT);
}

void free(void *ptr) {
    if (!ptr) return;
    Block *b = (Block *)ptr - 1;
    Block *left = b->before;
    if (left && left->link) {
        unlink_block(left);
        left->bytes += b->bytes;
        if (tail == b) tail = left;
        b = left;
    }
    if (b == tail) {
        tail = b->before;
        return;
    }
    Block *right = after(b);
    if (right->link) {
        unlink_block(right);
        b->bytes += right->bytes;
    }
    after(b)->before = b;
    insert(b);
}

void sx_wasm_free(void *ptr) {
    free(ptr);
}

void *realloc(void *ptr, size_t size) {
    if (!ptr) return malloc(size);
    if (!size) {
        free(ptr);
        return NULL;
    }
    size_t capacity = ((Block *)ptr - 1)->bytes - sizeof(Block);
    if (size <= capacity) return ptr;
    void *p = malloc(size);
    if (p) {
        memcpy(p, ptr, capacity);
        free(ptr);
    }
    return p;
}

void *memcpy(void *restrict dst, const void *restrict src, size_t size) {
    return __builtin_memcpy(dst, src, size);
}

void *memmove(void *dst, const void *src, size_t size) {
    return __builtin_memmove(dst, src, size);
}

void *memset(void *dst, int value, size_t size) {
    return __builtin_memset(dst, value, size);
}

int memcmp(const void *a, const void *b, size_t size) {
    const unsigned char *x = a;
    const unsigned char *y = b;
    for (size_t i = 0; i < size; ++i)
        if (x[i] != y[i]) return x[i] - y[i];
    return 0;
}

size_t strlen(const char *s) {
    size_t n = 0;
    while (s[n]) ++n;
    return n;
}

// Four 32-bit limbs keep the low product and its carries within Wasm i64.
typedef unsigned __int128 u128;
u128 __multi3(u128 a, u128 b) {
    uint64_t al = (uint32_t)a, ah = (uint64_t)a >> 32;
    uint64_t bl = (uint32_t)b, bh = (uint64_t)b >> 32;
    uint64_t low = al * bl;
    uint64_t cross = ah * bl + (low >> 32);
    uint64_t mid = al * bh + (uint32_t)cross;
    uint64_t high = ah * bh + (cross >> 32) + (mid >> 32);
    high += (uint64_t)(a >> 64) * (uint64_t)b + (uint64_t)a * (uint64_t)(b >> 64);
    return ((u128)high << 64) | (mid << 32) | (uint32_t)low;
}

// The compiler lowers print directly to write on stdout.
__attribute__((import_module("env"), import_name("sx_console_write")))
extern void sx_console_write(int fd, const unsigned char *ptr, size_t len);
ptrdiff_t write(int fd, const void *ptr, size_t len) {
    if (fd != 1 && fd != 2) return -1;
    sx_console_write(fd, ptr, len);
    return len;
}
