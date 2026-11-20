// Measures upb on the shapes of the codec benchmark. Prints one JSON line for
// each mode, shape and operation. Each decode and each encode runs in a fresh
// arena over one block that the process reuses.

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "bench.upb.h"
#include "upb/mem/arena.h"
#include "upb/wire/decode.h"

#ifndef IMPL
#define IMPL "upb"
#endif

#define BATCH_TARGET_NS 100e6
#define BATCHES 15

struct input {
  const char* data;
  size_t size;
  int options;
  const void* msg;
};

typedef void (*run_fn)(const struct input* in, uint64_t n);

static _Alignas(16) char block[4 << 20];
static const void* volatile sink;

static double now_ns(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (double)t.tv_sec * 1e9 + (double)t.tv_nsec;
}

static double time_it(run_fn run, const struct input* in, uint64_t n) {
  double start = now_ns();
  run(in, n);
  return now_ns() - start;
}

static int cmp_double(const void* a, const void* b) {
  double x = *(const double*)a, y = *(const double*)b;
  return (x > y) - (x < y);
}

static void measure(const char* mode, const char* shape, const char* op, run_fn run,
                    const struct input* in) {
  uint64_t n = 1;
  double t = time_it(run, in, n);
  while (t < BATCH_TARGET_NS / 5) {
    n *= 2;
    t = time_it(run, in, n);
  }
  n = (uint64_t)((double)n * BATCH_TARGET_NS / t);
  double per[BATCHES];
  for (int i = 0; i < BATCHES; i++) per[i] = time_it(run, in, n) / (double)n;
  qsort(per, BATCHES, sizeof per[0], cmp_double);
  printf("{\"impl\":\"%s\",\"shape\":\"%s\",\"op\":\"%s\",\"ns\":%.2f,\"min_ns\":%.2f,\"bytes\":%zu,\"n\":%llu}\n",
         mode, shape, op, per[BATCHES / 2], per[0], in->size, (unsigned long long)n);
  fflush(stdout);
}

static char* read_file(const char* dir, const char* shape, size_t* size) {
  char path[4096];
  snprintf(path, sizeof path, "%s/%s.pb", dir, shape);
  FILE* f = fopen(path, "rb");
  if (!f) {
    perror(path);
    exit(1);
  }
  fseek(f, 0, SEEK_END);
  long len = ftell(f);
  fseek(f, 0, SEEK_SET);
  char* data = malloc((size_t)len);
  if (fread(data, 1, (size_t)len, f) != (size_t)len) {
    perror(path);
    exit(1);
  }
  fclose(f);
  *size = (size_t)len;
  return data;
}

#define SHAPE(name, T)                                                                   \
  static void decode_##name(const struct input* in, uint64_t n) {                        \
    for (uint64_t i = 0; i < n; i++) {                                                   \
      upb_Arena* a = upb_Arena_Init(block, sizeof block, &upb_alloc_global);             \
      T* m = T##_parse_ex(in->data, in->size, NULL, in->options, a);                     \
      if (!m) abort();                                                                   \
      sink = m;                                                                          \
      upb_Arena_Free(a);                                                                 \
    }                                                                                    \
  }                                                                                      \
  static void encode_##name(const struct input* in, uint64_t n) {                        \
    for (uint64_t i = 0; i < n; i++) {                                                   \
      upb_Arena* a = upb_Arena_Init(block, sizeof block, &upb_alloc_global);             \
      size_t size;                                                                       \
      char* out = T##_serialize(in->msg, a, &size);                                      \
      if (!out) abort();                                                                 \
      sink = out;                                                                        \
      upb_Arena_Free(a);                                                                 \
    }                                                                                    \
  }                                                                                      \
  static void cases_##name(const char* dir) {                                            \
    struct input in = {0};                                                               \
    char* data = read_file(dir, #name, &in.size);                                        \
    in.data = data;                                                                      \
    upb_Arena* keep = upb_Arena_New();                                                   \
    T* m = T##_parse(data, in.size, keep);                                               \
    if (!m) abort();                                                                     \
    in.msg = m;                                                                          \
    measure(IMPL, #name, "decode", decode_##name, &in);                                  \
    in.options = kUpb_DecodeOption_AliasString;                                          \
    measure(IMPL "-alias", #name, "decode", decode_##name, &in);                         \
    measure(IMPL, #name, "encode", encode_##name, &in);                                  \
    size_t size;                                                                         \
    char* out = T##_serialize(m, keep, &size);                                           \
    if (!out || size != in.size || memcmp(out, data, size) != 0) {                       \
      fprintf(stderr, "%s %s: the encoded bytes differ from the input\n", IMPL, #name);  \
      exit(1);                                                                           \
    }                                                                                    \
    upb_Arena_Free(keep);                                                                \
    free(data);                                                                          \
  }

SHAPE(small, bench_Small)
SHAPE(nested, bench_Nested)
SHAPE(numbers, bench_Numbers)
SHAPE(strings, bench_Strings)
SHAPE(large, bench_Large)

int main(int argc, char** argv) {
  if (argc != 2) {
    fprintf(stderr, "usage: %s <data dir>\n", argv[0]);
    return 2;
  }
  cases_small(argv[1]);
  cases_nested(argv[1]);
  cases_numbers(argv[1]);
  cases_strings(argv[1]);
  cases_large(argv[1]);
  return 0;
}
