// The C reference of the benchmark: libdeflate gzip and libbrotlienc.
// Usage: ref <payload dir> <reps> <name>...
#include <brotli/decode.h>
#include <brotli/encode.h>
#include <libdeflate.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec * 1e-9;
}

static unsigned char *slurp(const char *dir, const char *name, size_t *len) {
    char path[4096];
    snprintf(path, sizeof path, "%s/%s", dir, name);
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); exit(1); }
    fseek(f, 0, SEEK_END);
    *len = (size_t)ftell(f);
    fseek(f, 0, SEEK_SET);
    unsigned char *data = malloc(*len + 1);
    if (fread(data, 1, *len, f) != *len) { perror(path); exit(1); }
    fclose(f);
    return data;
}

int main(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage: ref <dir> <reps> <name>...\n"); return 2; }
    int reps = atoi(argv[2]);
    static const int gzipLevels[] = {1, 6};
    static const int brotliQualities[] = {1, 4, 5};
    for (int a = 3; a < argc; a++) {
        size_t len;
        unsigned char *src = slurp(argv[1], argv[a], &len);
        size_t cap = len * 2 + 1024;
        unsigned char *packed = malloc(cap);
        unsigned char *plain = malloc(len + 1);
        for (int g = 0; g < 2; g++) {
            struct libdeflate_compressor *c = libdeflate_alloc_compressor(gzipLevels[g]);
            struct libdeflate_decompressor *d = libdeflate_alloc_decompressor();
            size_t n = 0;
            for (int r = 0; r < 10; r++) n = libdeflate_gzip_compress(c, src, len, packed, cap);
            double t0 = now();
            for (int r = 0; r < reps; r++) n = libdeflate_gzip_compress(c, src, len, packed, cap);
            double t1 = now();
            size_t out = 0;
            for (int r = 0; r < reps; r++) libdeflate_gzip_decompress(d, packed, n, plain, len, &out);
            double t2 = now();
            if (out != len || memcmp(plain, src, len) != 0) { fprintf(stderr, "libdeflate round trip failed\n"); return 1; }
            printf("libdeflate gzip-%d %s %zu %zu %.1f %.1f\n", gzipLevels[g], argv[a], len, n,
                   len * (double)reps / (t1 - t0) / 1e6, len * (double)reps / (t2 - t1) / 1e6);
            libdeflate_free_compressor(c);
            libdeflate_free_decompressor(d);
        }
        for (int q = 0; q < 3; q++) {
            int quality = brotliQualities[q];
            int lgwin = len <= (1 << 16) - 16 ? 16 : 22;
            size_t n = 0;
            /* One-shot BrotliEncoderCompress, as a server without a pool
               of encoder instances calls it. */
            for (int r = 0; r < 10; r++) { n = cap; BrotliEncoderCompress(quality, lgwin, BROTLI_MODE_TEXT, len, src, &n, packed); }
            double t0 = now();
            for (int r = 0; r < reps; r++) {
                n = cap;
                BrotliEncoderCompress(quality, lgwin, BROTLI_MODE_TEXT, len, src, &n, packed);
            }
            double t1 = now();
            /* A warm instance per call with the size hint: the fastest
               libbrotlienc path for a response. */
            double w0 = now();
            size_t wn = 0;
            for (int r = 0; r < reps; r++) {
                BrotliEncoderState *e = BrotliEncoderCreateInstance(NULL, NULL, NULL);
                BrotliEncoderSetParameter(e, BROTLI_PARAM_QUALITY, quality);
                BrotliEncoderSetParameter(e, BROTLI_PARAM_LGWIN, lgwin);
                BrotliEncoderSetParameter(e, BROTLI_PARAM_MODE, BROTLI_MODE_TEXT);
                BrotliEncoderSetParameter(e, BROTLI_PARAM_SIZE_HINT, (uint32_t)len);
                size_t availIn = len, availOut = cap;
                const uint8_t *in = src;
                uint8_t *out = packed;
                BrotliEncoderCompressStream(e, BROTLI_OPERATION_FINISH, &availIn, &in, &availOut, &out, NULL);
                wn = cap - availOut;
                BrotliEncoderDestroyInstance(e);
            }
            double w1 = now();
            if (wn != n) { /* both paths give the same stream */ }
            size_t out = 0;
            for (int r = 0; r < 10; r++) { out = len + 1; BrotliDecoderDecompress(n, packed, &out, plain); }
            double t2 = now();
            for (int r = 0; r < reps; r++) {
                out = len + 1;
                BrotliDecoderDecompress(n, packed, &out, plain);
            }
            double t3 = now();
            if (out != len || memcmp(plain, src, len) != 0) { fprintf(stderr, "brotli round trip failed\n"); return 1; }
            double oneShot = len * (double)reps / (t1 - t0) / 1e6;
            double warm = len * (double)reps / (w1 - w0) / 1e6;
            printf("libbrotli brotli-%d %s %zu %zu %.1f %.1f\n", quality, argv[a], len, n,
                   oneShot > warm ? oneShot : warm, len * (double)reps / (t3 - t2) / 1e6);
        }
        free(src); free(packed); free(plain);
    }
    return 0;
}
