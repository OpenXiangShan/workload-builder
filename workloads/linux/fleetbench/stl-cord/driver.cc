#include "cord_roi.h"

#include <benchmark/benchmark.h>

#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <random>
#include <string>
#include <vector>

#include "absl/strings/internal/cordz_functions.h"
#include "fleetbench/common/common.h"
#include "fleetbench/dynamic_registrar.h"
#include "roi_helper.h"

namespace {

constexpr int kSeed = 1;  // std::default_random_engine's canonical seed for upstream seed 0.
constexpr char kBenchmark[] = "BM_CORD_Fleet";
bool roi_started = false;
int warmup_iterations = 32;
std::time_t synthetic_tick = 0;

[[noreturn]] void Fail(const char* message) {
  std::fprintf(stderr, "FLEETBENCH_FAILED stl-cord %s\n", message);
  std::exit(1);
}

class IterationReporter : public benchmark::BenchmarkReporter {
 public:
  bool ReportContext(const Context&) override { return true; }

  void ReportRuns(const std::vector<Run>& runs) override {
    for (const auto& run : runs) {
      if (run.run_type != Run::RT_Iteration ||
          run.skipped != benchmark::internal::NotSkipped) {
        Fail("unexpected benchmark result");
      }
      ++reported_runs;
      iterations += run.iterations;
    }
  }

  int reported_runs = 0;
  benchmark::IterationCount iterations = 0;
};

bool ParsePositive(const char* value, long* out, long maximum) {
  if (value == nullptr || *value < '1' || *value > '9') return false;
  char* end = nullptr;
  errno = 0;
  const long parsed = std::strtol(value, &end, 10);
  if (errno != 0 || *end != '\0' || parsed <= 0 || parsed > maximum) return false;
  *out = parsed;
  return true;
}

}  // namespace

namespace fleetbench {

// FleetBench's common.cc also implements Bazel runfile utilities. Cord needs
// only these fixed-iteration and fixed-seed interfaces.
bool UseExplicitIterationCounts() { return false; }

Random::Random(bool fixed_seed, int seed)
    : fixed_seed_(fixed_seed), seed_(seed), rng_(seed) {}

Random& Random::instance() {
  static Random instance(true, kSeed);
  return instance;
}

void Random::Reset() { rng_.seed(seed_); }

}  // namespace fleetbench

extern "C" int __real_clock_gettime(clockid_t clock, timespec* value);

extern "C" int __wrap_clock_gettime(clockid_t clock, timespec* value) {
  if (!roi_started) return __real_clock_gettime(clock, value);
  // Google Benchmark still reads its timers with a fixed iteration count.
  // Supply deterministic ticks inside the ROI and discard the timing results.
  value->tv_sec = ++synthetic_tick;
  value->tv_nsec = 0;
  return 0;
}

// External symbols give simulators exact user-mode measurement points.
extern "C" __attribute__((noinline, noipa)) void cord_roi_begin() {
  roi_started = true;
}

extern "C" __attribute__((noinline, noipa)) void cord_roi_end() {
  asm volatile("" ::: "memory");
}

void SetCordRoiWarmup(int iterations) {
  if (iterations <= 0) Fail("invalid warmup iterations");
  warmup_iterations = iterations;
}

void PrepareCordRoi(CordIteration iteration, CordDataset& cords) {
  if (roi_started) Fail("benchmark invoked more than once");
  for (int i = 0; i < warmup_iterations; ++i) iteration(cords);
  fleetbench::Random::instance().Reset();
  std::printf("FLEETBENCH_READY case=stl-cord benchmark=%s warmup=%d seed=%d\n",
              kBenchmark, warmup_iterations, kSeed);
  std::fflush(stdout);

  if (fleetbench_roi::Enabled() && !fleetbench_roi::Start()) {
    Fail("failed to start NEMU profiling");
  }
  cord_roi_begin();
}

int main(int argc, char** argv) {
  if (argc != 3) {
    std::fprintf(stderr, "usage: %s WARMUP_ITERATIONS MEASURE_ITERATIONS\n", argv[0]);
    return 2;
  }
  long warmup_iters = 0;
  long iterations = 0;
  if (!ParsePositive(argv[1], &warmup_iters, 100000000) ||
      !ParsePositive(argv[2], &iterations, 100000000)) {
    std::fprintf(stderr, "invalid warmup or measurement iteration count\n");
    return 2;
  }
  SetCordRoiWarmup(static_cast<int>(warmup_iters));

  absl::cord_internal::set_cordz_mean_interval(0);
  auto iteration_flag = std::string("--benchmark_min_time=") + argv[2] + "x";
  char filter[] = "--benchmark_filter=^BM_CORD_Fleet$";
  char* bench_argv[] = {argv[0], iteration_flag.data(), filter, nullptr};
  int bench_argc = 3;
  benchmark::Initialize(&bench_argc, bench_argv);
  if (benchmark::ReportUnrecognizedArguments(bench_argc, bench_argv)) return 2;
  fleetbench::DynamicRegistrar::Get()->Run();

  IterationReporter reporter;
  const auto selected = benchmark::RunSpecifiedBenchmarks(&reporter);
  cord_roi_end();
  if (!roi_started || selected != 1 || reporter.reported_runs != 1 ||
      reporter.iterations != static_cast<benchmark::IterationCount>(iterations)) {
    Fail("incorrect fixed iteration count");
  }
  std::printf("FLEETBENCH_OK case=stl-cord benchmark=%s iterations=%ld seed=%d\n",
              kBenchmark, iterations, kSeed);
  std::fflush(stdout);
  return 0;
}
