#include <cstdlib>
#include <new>
#include <string>

static int blocks = 0;

void *operator new(std::size_t size) {
    blocks++;
    if (void *memory = std::malloc(size)) return memory;
    throw std::bad_alloc();
}

void operator delete(void *memory) noexcept { std::free(memory); }
void operator delete(void *memory, std::size_t) noexcept { std::free(memory); }

// The text is too long for the bytes inside a string, so libc++ allocates it.
extern "C" int blocks_of_a_long_text(void) {
    blocks = 0;
    std::to_string(1.5e40);
    return blocks;
}
