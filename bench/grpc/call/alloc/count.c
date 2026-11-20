// An LD_PRELOAD library that counts the allocations of a process and the
// bytes they ask for. The two counts are the first 16 bytes of the file that
// $BENCH_ALLOC_FILE names, so that the load generator reads them while the
// server runs. Each count is a little-endian uint64.

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

extern void* __libc_malloc(size_t size);
extern void* __libc_calloc(size_t count, size_t size);
extern void* __libc_realloc(void* ptr, size_t size);
extern void* __libc_memalign(size_t align, size_t size);

// Counts before the constructor maps the file go here.
static _Atomic uint64_t early[2];
static _Atomic uint64_t* counts = early;

__attribute__((constructor)) static void map_counts(void) {
  const char* path = getenv("BENCH_ALLOC_FILE");
  if (!path) abort();
  int fd = open(path, O_RDWR | O_CREAT, 0644);
  if (fd < 0 || ftruncate(fd, 16) != 0) abort();
  void* mem = mmap(NULL, 16, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if (mem == MAP_FAILED) abort();
  close(fd);
  counts = mem;
}

static inline void count(size_t size) {
  atomic_fetch_add_explicit(&counts[0], 1, memory_order_relaxed);
  atomic_fetch_add_explicit(&counts[1], size, memory_order_relaxed);
}

void* malloc(size_t size) {
  count(size);
  return __libc_malloc(size);
}

void* calloc(size_t n, size_t size) {
  count(n * size);
  return __libc_calloc(n, size);
}

void* realloc(void* ptr, size_t size) {
  count(size);
  return __libc_realloc(ptr, size);
}

void* memalign(size_t align, size_t size) {
  count(size);
  return __libc_memalign(align, size);
}

void* aligned_alloc(size_t align, size_t size) {
  count(size);
  return __libc_memalign(align, size);
}

int posix_memalign(void** out, size_t align, size_t size) {
  count(size);
  void* p = __libc_memalign(align, size);
  if (!p) return ENOMEM;
  *out = p;
  return 0;
}

void* valloc(size_t size) {
  count(size);
  return __libc_memalign((size_t)sysconf(_SC_PAGESIZE), size);
}
