#pragma once

#include <cstddef>
#include <cstdint>

namespace fleetbench {
class FixedBatches {
 public:
  explicit FixedBatches(uint64_t batches) : remaining_(batches) {}

  // Select the same min-density, size-256 case from each upstream family.
  int range(int index) const { return index == 0 ? 256 : 0; }
  bool KeepRunningBatch(size_t operations) {
    if (remaining_ == 0) return false;
    --remaining_;
    operations_ += operations;
    return true;
  }

  uint64_t operations() const { return operations_; }

 private:
  uint64_t remaining_;
  uint64_t operations_ = 0;
};

uint64_t RunHot(uint64_t batches);
uint64_t RunCold(uint64_t batches);
}  // namespace fleetbench
