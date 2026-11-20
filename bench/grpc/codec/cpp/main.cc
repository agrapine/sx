// Measures the protobuf C++ runtime on the shapes of the codec benchmark.
// Prints one JSON line for each shape and operation. Each decode runs in a
// fresh arena whose first block the process reuses.

#include <time.h>

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <iterator>
#include <string>

#include "bench.pb.h"

namespace {

constexpr double kBatchTargetNs = 100e6;
constexpr int kBatches = 15;

alignas(16) char block[4 << 20];
const void* volatile sink;

double NowNs() {
  timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return static_cast<double>(t.tv_sec) * 1e9 + static_cast<double>(t.tv_nsec);
}

template <class F>
double TimeIt(F& run, uint64_t n) {
  double start = NowNs();
  run(n);
  return NowNs() - start;
}

template <class F>
void Measure(const char* shape, const char* op, size_t size, F run) {
  uint64_t n = 1;
  double t = TimeIt(run, n);
  while (t < kBatchTargetNs / 5) {
    n *= 2;
    t = TimeIt(run, n);
  }
  n = static_cast<uint64_t>(static_cast<double>(n) * kBatchTargetNs / t);
  double per[kBatches];
  for (double& p : per) p = TimeIt(run, n) / static_cast<double>(n);
  std::sort(per, per + kBatches);
  std::printf(
      "{\"impl\":\"protobuf-cpp\",\"shape\":\"%s\",\"op\":\"%s\",\"ns\":%.2f,\"min_ns\":%.2f,\"bytes\":%zu,\"n\":%llu}\n",
      shape, op, per[kBatches / 2], per[0], size, static_cast<unsigned long long>(n));
  std::fflush(stdout);
}

template <class M>
void Cases(const char* dir, const char* shape) {
  std::ifstream f(std::string(dir) + "/" + shape + ".pb", std::ios::binary);
  const std::string data((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
  if (data.empty()) std::abort();

  google::protobuf::ArenaOptions options;
  options.initial_block = block;
  options.initial_block_size = sizeof block;
  Measure(shape, "decode", data.size(), [&](uint64_t n) {
    for (uint64_t i = 0; i < n; i++) {
      google::protobuf::Arena arena(options);
      M* m = google::protobuf::Arena::Create<M>(&arena);
      if (!m->ParseFromString(data)) std::abort();
      sink = m;
    }
  });

  M m;
  if (!m.ParseFromString(data)) std::abort();
  std::string out(data.size(), '\0');
  Measure(shape, "encode", data.size(), [&](uint64_t n) {
    for (uint64_t i = 0; i < n; i++) {
      if (!m.SerializeToArray(out.data(), static_cast<int>(out.size()))) std::abort();
      sink = out.data();
    }
  });
  if (out != data) {
    std::fprintf(stderr, "protobuf-cpp %s: the encoded bytes differ from the input\n", shape);
    std::exit(1);
  }
}

}  // namespace

int main(int argc, char** argv) {
  if (argc != 2) {
    std::fprintf(stderr, "usage: %s <data dir>\n", argv[0]);
    return 2;
  }
  Cases<bench::Small>(argv[1], "small");
  Cases<bench::Nested>(argv[1], "nested");
  Cases<bench::Numbers>(argv[1], "numbers");
  Cases<bench::Strings>(argv[1], "strings");
  Cases<bench::Large>(argv[1], "large");
  return 0;
}
