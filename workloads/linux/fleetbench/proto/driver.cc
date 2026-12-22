#include <benchmark/benchmark.h>
#include <google/protobuf/util/message_differencer.h>

#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>

#include "fleetbench/dynamic_registrar.h"
#include "fleetbench/proto/lifecycle.h"
#include "roi_helper.h"
#include "verify_messages.inc"

namespace fleetbench {
// The benchmark receives --benchmark_min_time=<iterations>x through Initialize.
// Provide the one common.cc function the proto benchmark uses without Bazel
// runfiles.
bool UseExplicitIterationCounts() { return false; }
}  // namespace

namespace {

using Clock = std::chrono::steady_clock;

class IterationReporter : public benchmark::BenchmarkReporter {
 public:
  bool ReportContext(const Context&) override { return true; }

  void ReportRuns(const std::vector<Run>& runs) override {
    for (const auto& run : runs) {
      if (run.skipped != benchmark::internal::NotSkipped) {
        std::fprintf(stderr, "benchmark skipped: %s\n", run.skip_message.c_str());
        failed = true;
      }
      iterations += run.iterations;
    }
  }

  benchmark::IterationCount iterations = 0;
  bool failed = false;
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

void RunWarmup(long rounds) {
  fleetbench::proto::ProtoLifecycle warmup(10);
  for (long i = 0; i < rounds; ++i) {
    google::protobuf::Arena arena;
    warmup.Init(&arena);
    warmup.Run();
  }
}

}  // namespace

int main(int argc, char** argv) {
  if (argc != 3) {
    std::fprintf(stderr, "usage: %s WARMUP_ROUNDS MEASURE_ROUNDS\n", argv[0]);
    return 2;
  }
  long warmup_rounds = 0;
  long measure_rounds = 0;
  if (!ParsePositive(argv[1], &warmup_rounds, 1000000) ||
      !ParsePositive(argv[2], &measure_rounds, 1000000)) {
    std::fprintf(stderr, "invalid warmup or measurement round count\n");
    return 2;
  }

  auto iteration_flag = std::string("--benchmark_min_time=") + argv[2] + "x";
  char filter[] = "--benchmark_filter=^BM_PROTO_Arena$";
  char* bench_argv[] = {argv[0], iteration_flag.data(), filter, nullptr};
  int bench_argc = 3;
  benchmark::Initialize(&bench_argc, bench_argv);
  if (benchmark::ReportUnrecognizedArguments(bench_argc, bench_argv)) return 2;
  fleetbench::DynamicRegistrar::Get()->Run();
  // Complete BenchmarkReporter::Context initialization before the measured window.
  (void)benchmark::CPUInfo::Get();
  (void)benchmark::SystemInfo::Get();

  RunWarmup(warmup_rounds);
  std::printf("FLEETBENCH_READY case=proto warmup_rounds=%ld working_set=10\n",
              warmup_rounds);
  std::fflush(stdout);
  if (fleetbench_roi::Enabled() && !fleetbench_roi::Start()) {
    std::fprintf(stderr, "failed to start NEMU profiling\n");
    return 1;
  }

  IterationReporter reporter;
  const auto start = Clock::now();
  const auto selected = benchmark::RunSpecifiedBenchmarks(&reporter);
  const double seconds = std::chrono::duration<double>(Clock::now() - start).count();
  if (selected != 1 || reporter.failed ||
      reporter.iterations != static_cast<benchmark::IterationCount>(measure_rounds) ||
      seconds <= 0) {
    std::fprintf(stderr, "benchmark failed selected=%zu completed=%lld expected=%ld\n",
                 selected, static_cast<long long>(reporter.iterations), measure_rounds);
    return 1;
  }

  size_t verified_bytes = 0;
  if (!VerifyMessages(&verified_bytes)) return 1;
  std::printf("FLEETBENCH_OK case=proto rounds=%ld lifecycles=%ld seconds=%.9f "
              "rounds_per_sec=%.6f lifecycles_per_sec=%.6f verified_messages=20 "
              "verified_wire_bytes=%zu\n",
              measure_rounds, measure_rounds * 10, seconds, measure_rounds / seconds,
              measure_rounds * 10 / seconds, verified_bytes);
  std::fflush(stdout);
  return 0;
}
