#pragma once

#include <vector>

#include "absl/strings/cord.h"

using CordDataset = std::vector<std::vector<absl::Cord>>;
using CordIteration = void (*)(CordDataset&);

void SetCordRoiWarmup(int iterations);
void PrepareCordRoi(CordIteration iteration, CordDataset& cords);
