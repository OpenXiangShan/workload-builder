# Fleetbench Linux Workloads

This workload packages four C++ benchmarks from Google Fleetbench
(`b5d5f1bd507c228c0c9f82a62e1230f1eb48cd0c`):

`proto`, `swissmap`, `tcmalloc`, and `stl-cord`.

The source archives (Fleetbench, Protocol Buffers `33.0`, Abseil
`20260107.1`, Google Benchmark `1.9.5`, and TCMalloc `12f2552`) are pinned in
`links.txt`. All four benchmarks are built without Bazel using CMake and the
RISC-V Linux toolchain, with `-march=rv64gc_zba_zbb_zbc_zbs`, `-mabi=lp64d`,
`-O3 -fno-tree-vectorize`, and static linking. No optional compression
libraries or Bazel runfiles are required at runtime, so the binaries run
directly inside the Buildroot initramfs. The build compiles all four binaries
once into a shared package; each case's rootfs differs only in
`/etc/default/fleetbench` and `/etc/inittab`.

- `proto` runs `BM_PROTO_Arena`, exercising Protocol Buffers arena message
  lifecycles across the twenty Fleetbench message schemas. After the measured
  window the driver verifies a serialize/parse round trip for every schema.
- `swissmap` runs `absl::flat_hash_set` find-miss hot and cold lookup batches
  with a fixed seed. `fixed-batches.patch` pins the batch sizes and the Abseil
  hash-table seed so replays are deterministic.
- `tcmalloc` replays Fleetbench's empirical TCMalloc allocation traces for
  profiles `1`, `5`, and `8` with a 64 MiB live heap per profile, using the
  bundled CSV distributions under `/fleetbench/distributions`. The patches
  remove the Bazel runfiles dependency, provide a deterministic replay clock,
  and disable profiling sampling.
- `stl-cord` runs `BM_CORD_Fleet`, exercising `absl::Cord` with a fixed
  iteration count and seed.

## Build

```sh
make fleetbench-list
make FLEETBENCH_CROSS_COMPILE=/path/to/riscv64-linux- \
  linux/fleetbench-proto -j$(nproc)
make FLEETBENCH_CROSS_COMPILE=/path/to/riscv64-linux- \
  linux/fleetbench -j$(nproc)       # all four cases
make FLEETBENCH_CROSS_COMPILE=/path/to/riscv64-linux- \
  fleetbench-images -j$(nproc)      # export all four images
```

When `build/buildroot/output/host/bin/riscv64-linux-` exists, it is selected
automatically; otherwise the build falls back to `CROSS_COMPILE` and then
`riscv64-unknown-linux-gnu-`. The build also honors `BUILDROOT_DIR`,
`LINUX_IMAGE`, `GCPT_BIN`, `SBI_BUILD_DIR`, and `SBI_BIN`, plus
`FLEETBENCH_MARCH`, `FLEETBENCH_MABI`, and `FLEETBENCH_OPT_FLAGS`.
Parallel compilation defaults to 16 jobs; override it with `FLEETBENCH_JOBS`
or `CMAKE_BUILD_PARALLEL_LEVEL`. Each NEMU firmware image is written to
`build/linux-workloads/fleetbench/<case>/fw_payload.bin`; exported images use
the same case names under `build/images/fleetbench/bin/`.

The default device tree is `xiangshan-fpga-noAIA-mem8g-novec`, and firmware
assembly requires at least 8 GiB of memory
(`FLEETBENCH_DTB_MIN_MEMORY_BYTES=8589934592`). Override the machine with
`DEFAULT_DTB=<basename>` or `FLEETBENCH_DEFAULT_DTB=<basename>`, and the
minimum memory check with `FLEETBENCH_DTB_MIN_MEMORY_BYTES`. The suite is
opt-in: it is not part of the default `make workloads`, `make rootfs`, or
`make tarball` targets.

## Runtime controls

Each image runs its selected case from `/etc/default/fleetbench` through the
shared `/fleetbench/run.sh`. The run script mounts `/proc`, `/sys`, and `/tmp`
and starts the case driver. Each driver runs the warmup iterations, emits
`nemu-trap 257` after warmup when profiling is enabled, runs the measured
iterations, and reports success. The script verifies that the driver produced
a non-empty `FLEETBENCH_OK` result and then emits `nemu-trap 0` for normal
completion (`Hit GOOD TRAP`); any failure emits `nemu-trap 1`. Timer
interrupts stay enabled throughout.

The iteration controls are captured into `/etc/default/fleetbench` at image
build time:

| variable | default | meaning |
|---|---:|---|
| `FLEETBENCH_CASE` | per image | selected case: `proto`, `swissmap`, `tcmalloc`, or `stl-cord` |
| `FLEETBENCH_WARMUP_ITERS` | `2` / `1` / `2` / `32` | warmup rounds (`proto`), batches per kernel (`swissmap`), replays per profile (`tcmalloc`), or iterations (`stl-cord`) |
| `FLEETBENCH_MEASURE_ITERS` | `29` / `42` / `176` / `100000` | measured rounds (`proto`), hot batches (`swissmap`), replays (`tcmalloc`), or iterations (`stl-cord`) |
| `FLEETBENCH_COLD_BATCHES` | `134000` | cold batches (`swissmap` only) |
| `FLEETBENCH_PROFILING` | `1` | emit `nemu-trap 257` after warmup (`0` disables it) |

The defaults correspond to the steady-state runs: `proto` warms up 2 rounds
and measures 29 rounds (10 lifecycles per round); `swissmap` warms up one
batch pair and measures 42 hot and 134,000 cold batches at seed 42; `tcmalloc`
warms up 2 replays per profile and measures 176 rounds across profiles 1, 5,
and 8; `stl-cord` warms up 32 iterations and measures 100,000 iterations at
seed 1.

For an NEMU smoke test, pass small iteration counts at image build time and
run with a guest instruction budget, for example:

```sh
make FLEETBENCH_WARMUP_ITERS=1 FLEETBENCH_MEASURE_ITERS=1 \
  FLEETBENCH_COLD_BATCHES=10 \
  linux/fleetbench-proto -j$(nproc)
```

```sh
make FLEETBENCH_WARMUP_ITERS=1 FLEETBENCH_MEASURE_ITERS=1 \
  FLEETBENCH_COLD_BATCHES=10 \
  linux/fleetbench-swissmap -j$(nproc)
```

A fixed NEMU `-I` budget keeps comparisons between cases at an exact common
length; natural completion is bounded by the configured iteration counts.

Profiling is enabled by default. The run script emits `nemu-trap 257` after
warmup and immediately before the measured iterations; this is the marker NEMU
uses to begin workload-only instruction profiling. To omit this begin marker,
use the same top-level switch as the other Linux workloads:

```sh
PROFILING=0 make linux/fleetbench-proto
PROFILING=0 make fleetbench-images
```

`FLEETBENCH_PROFILING=0` is an equivalent workload-specific spelling. The
final `nemu-trap` that terminates the guest is always retained.
