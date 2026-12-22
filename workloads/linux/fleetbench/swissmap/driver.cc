#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstdlib>

#include "absl/container/internal/hashtablez_sampler.h"
#include "fixed_batches.h"
#include "fleetbench/common/common.h"
#include "roi_helper.h"

namespace fleetbench {
// The selected kernels use only the RNG portion of common.cc. Keep its seed
// semantics and avoid the Bazel runfiles dependency in the rest of that file.
Random& Random::instance() {
  static Random instance(true, 42);
  return instance;
}
Random::Random(bool fixed_seed, int seed)
    : fixed_seed_(fixed_seed), seed_(seed), rng_(seed) {}
void Random::Reset() {
  if (fixed_seed_) rng_.seed(seed_);
}
}  // namespace fleetbench

namespace {
uint64_t ParseCount(const char* value) {
  if (value == nullptr || *value < '1' || *value > '9') return 0;
  char* end = nullptr;
  errno = 0;
  const auto count = std::strtoull(value, &end, 10);
  return errno == 0 && *end == '\0' && count <= 100000000 ? count : 0;
}
}  // namespace

int main(int argc, char** argv) {
  if (argc != 4) {
    std::fprintf(stderr, "usage: %s WARMUP_BATCHES HOT_BATCHES COLD_BATCHES\n",
                 argv[0]);
    return 2;
  }
  const uint64_t warmup = ParseCount(argv[1]);
  const uint64_t hot = ParseCount(argv[2]);
  const uint64_t cold = ParseCount(argv[3]);
  if (!warmup || !hot || !cold) {
    std::fprintf(stderr, "invalid batch counts\n");
    return 2;
  }

  absl::container_internal::SetHashtablezEnabled(false);
  const auto warm_hot = fleetbench::RunHot(1);
  const auto warm_cold = fleetbench::RunCold(1);
  if (!warm_hot || !warm_cold) return 1;
  if (warmup > 1) {
    if (!fleetbench::RunHot(warmup - 1) || !fleetbench::RunCold(warmup - 1)) return 1;
  }
  std::printf("FLEETBENCH_READY case=swissmap seed=42 hot_lookups=%llu cold_lookups=%llu\n",
              static_cast<unsigned long long>(warm_hot),
              static_cast<unsigned long long>(warm_cold));
  std::fflush(stdout);
  if (fleetbench_roi::Enabled() && !fleetbench_roi::Start()) {
    std::fprintf(stderr, "SWISSMAP_FAILED ROI start\n");
    return 1;
  }

  const auto hot_ops = fleetbench::RunHot(hot);
  const auto cold_ops = fleetbench::RunCold(cold);
  if (hot_ops != hot * warm_hot || cold_ops != cold * warm_cold) {
    std::fprintf(stderr, "SWISSMAP_FAILED inconsistent lookup totals\n");
    return 1;
  }
  std::printf("FLEETBENCH_OK case=swissmap hot_batches=%llu cold_batches=%llu "
              "hot_lookups=%llu cold_lookups=%llu\n",
              static_cast<unsigned long long>(hot),
              static_cast<unsigned long long>(cold),
              static_cast<unsigned long long>(hot_ops),
              static_cast<unsigned long long>(cold_ops));
  std::fflush(stdout);
  return 0;
}
