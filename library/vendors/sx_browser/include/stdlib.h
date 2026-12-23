#pragma once
#include <stddef.h>

void *malloc(size_t size);
void *realloc(void *ptr, size_t size);
void free(void *ptr);
static inline int abs(int n) { return __builtin_abs(n); }
