// Reuse upstream SimThread, including its trace repair and replay transitions.
#include "fleetbench/tcmalloc/empirical_driver.cc"

#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <memory>
#include <unistd.h>
#include <vector>

#include "roi_helper.h"
#include "tcmalloc/internal/config.h"

namespace fleetbench::tcmalloc {
namespace {

constexpr unsigned kProfiles[] = {1, 5, 8};
constexpr size_t kHeapMiB = 64;
static_assert(::tcmalloc::tcmalloc_internal::kHugePageShift == 21);

int Fail(const char* message) {
  std::fprintf(stderr, "FLEETBENCH_FAILED tcmalloc %s\n", message);
  return 1;
}

bool ParseCount(const char* value, unsigned* out) {
  if (value == nullptr || *value < '1' || *value > '9') return false;
  char* end = nullptr;
  errno = 0;
  const unsigned long parsed = std::strtoul(value, &end, 10);
  if (errno != 0 || *end != '\0' || parsed == 0 || parsed > 1000000) return false;
  *out = static_cast<unsigned>(parsed);
  return true;
}

int Run(unsigned warmup_replays, unsigned rounds, const std::filesystem::path& distributions) {
  using ::tcmalloc::MallocExtension;
  if (!std::filesystem::is_directory(distributions)) {
    return Fail("missing distribution directory");
  }
  MallocExtension::SetProfileSamplingRate(0);
  MallocExtension::SetGuardedSamplingRate(-1);
  const auto allocated_before =
      MallocExtension::GetNumericProperty("generic.current_allocated_bytes");
  if (!allocated_before ||
      !MallocExtension::GetNumericProperty("tcmalloc.pageheap_free_bytes") ||
      sysconf(_SC_PAGESIZE) != 4096) {
    return Fail("TCMalloc or guest page size check failed");
  }

  std::vector<std::unique_ptr<SimThread>> traces;
  Random::instance().Reset();  // Upstream fixed-seed default is zero.
  size_t replay_operations = 0;
  for (unsigned profile : kProfiles) {
    const auto path = distributions / ("TCMALLOC_" + std::to_string(profile) + ".csv");
    if (!std::filesystem::is_regular_file(path)) {
      return Fail("missing distribution");
    }
    constexpr size_t kHeapBytes = kHeapMiB << 20;
    auto trace = std::make_unique<SimThread>(
        0, 1, kHeapBytes, kHeapBytes / 10000, path.string());
    trace->RecordTraceIfNeeded();
    for (unsigned warmup = 0; warmup < warmup_replays; ++warmup) {
      trace->ReplayTrace();
    }
    replay_operations += trace->TraceLength();
    traces.push_back(std::move(trace));
  }
  const auto allocated_after =
      MallocExtension::GetNumericProperty("generic.current_allocated_bytes");
  if (!allocated_after || *allocated_after <= *allocated_before + (kHeapMiB << 20)) {
    return Fail("TCMalloc did not own the populated heaps");
  }

  size_t bytes_at_start = 0;
  size_t allocations_at_start = 0;
  for (const auto& trace : traces) {
    bytes_at_start += trace->total_bytes_allocated();
    allocations_at_start += trace->load_allocations();
  }
  std::printf("FLEETBENCH_READY case=tcmalloc profiles=1,5,8\n");
  std::fflush(stdout);
  if (fleetbench_roi::Enabled() && !fleetbench_roi::Start()) {
    return Fail("ROI start trap failed");
  }
  for (unsigned round = 0; round < rounds; ++round) {
    for (auto& trace : traces) {
      trace->ReplayTrace();
    }
  }
  size_t bytes = 0;
  size_t allocations = 0;
  for (const auto& trace : traces) {
    bytes += trace->total_bytes_allocated();
    allocations += trace->load_allocations();
  }
  if (bytes <= bytes_at_start || allocations < allocations_at_start) {
    return Fail("inconsistent allocator counters");
  }
  const size_t measured_bytes = bytes - bytes_at_start;
  const size_t measured_allocations = allocations - allocations_at_start;
  const size_t measured_operations = rounds * replay_operations;
  if (measured_operations == 0 || measured_allocations == 0 || measured_bytes == 0 ||
      measured_operations != 2 * measured_allocations) {
    return Fail("inconsistent allocator counters");
  }
  std::printf("FLEETBENCH_OK case=tcmalloc rounds=%u profiles=1,5,8 operations=%zu "
              "allocations=%zu bytes=%zu\n",
              rounds, measured_operations, measured_allocations, measured_bytes);
  std::fflush(stdout);
  return 0;
}

}  // namespace
}  // namespace fleetbench::tcmalloc

int main(int argc, char** argv) {
  if (argc != 4) {
    return fleetbench::tcmalloc::Fail(
        "expected warmup replays, measurement rounds, and CSV directory");
  }
  unsigned warmup_replays = 0;
  unsigned rounds = 0;
  if (!fleetbench::tcmalloc::ParseCount(argv[1], &warmup_replays) ||
      !fleetbench::tcmalloc::ParseCount(argv[2], &rounds)) {
    return fleetbench::tcmalloc::Fail("invalid iteration count");
  }
  return fleetbench::tcmalloc::Run(warmup_replays, rounds, argv[3]);
}
