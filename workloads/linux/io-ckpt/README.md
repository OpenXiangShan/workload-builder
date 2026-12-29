# Single-hart I/O checkpoints

Build three Linux images and sample each one after a guest warmup. This
opt-in target uses the existing DPDK and RocksDB downloads. It keeps the
scalar RocksDB package and its OpenSBI build separate from the regular suites.

## Build and run

Start at the repository root with the usual single-hart XiangShan Buildroot
prerequisites and the OpenSBI and LibCheckpointAlpha submodules initialized.
Install CMake, Meson, Ninja, pkg-config, pyelftools and GNU cpio. Use a
RISC-V Linux C++20 toolchain with static libraries for RocksDB (tested with
GCC 16). DPDK uses the Buildroot toolchain.

```sh
make linux/io-ckpt JOBS=4 ROCKSDB_CROSS_COMPILE=riscv64-unknown-linux-gnu-

export NEMU=/path/to/riscv64-nemu-interpreter
export SIMPOINT=/path/to/simpoint
python3 workloads/linux/io-ckpt/checkpoint.py --output build/io-slices
python3 workloads/linux/io-ckpt/checkpoint.py --output build/io-slices --verify-only
```

Use a single-hart RV64 NEMU with VLEN=128, deferred profiling on trap 257,
gzip BBVs, zstd memory checkpoints and instruction/PC logging. The host
needs Python 3, GNU stdbuf, zstd and a gzip-capable SimPoint. The script runs
the cases sequentially. Pass `--case dpdk`, `--case readwhilewriting` or
`--case updaterandom` to select one. Use a fresh output directory for each run.
If you set `IO_BUILD_DIR` at build time, pass it as `--images` at run time.
Use a fresh build directory when changing compilers.

By default NEMU collects 20M-instruction intervals, SimPoint uses fixed
seeds and at most five clusters, and NEMU saves 500k instructions of warmup
before each selected interval. Override with `--interval`, `--max-k` and
`--warmup`. Keep the same images, case and interval settings for verification.

The output contains logs, `profiling/<case>/simpoint_bbv.gz`,
`cluster/<case>/{simpoints0,weights0}` and `checkpoint/<case>/<index>/*.zstd`.
Verification checks both GOOD TRAPs, the single marker, operation totals,
BBV coverage, cluster weights and checkpoint positions. It decompresses each
2 GiB image and checks the LibCheckpointAlpha restorer, magic, PC, privilege
and VLENB. For a repeatability check, run twice with identical inputs and
compare the two checkpoint directories with `diff -qr`.

## What the marker includes

* RocksDB 10.7.5 prefills 16,384 keys on tmpfs. Both cases run 12,000 reads
  and 12,000 writes including 512 warmup operations. In `readwhilewriting`
  one reader and one writer synchronize every 128 operations on the same
  hart. `updaterandom` runs one read-modify-write thread. The guest sets UTC
  to 2026 before prefill to avoid TTL underflow. Scalar code, CLINT timers
  and Linux clock syscalls keep the guest compatible with restore targets.
* DPDK 26.11 recirculates 4,096 mbufs through a software ring on lcore 0.
  After 32,768 warmup packets it checks and rewrites 2,097,152 packets in
  bursts of 32 and verifies the byte count, digest and final ring occupancy.
  This measures packet processing without a NIC, PCI or huge pages.

Profiling continues to guest exit, including teardown. Changing the compiler,
guest image or simulator can change the selected points and their weights.
