# Renaissance 0.16.2 Linux Workloads

This workload packages five pure-Java/Scala Renaissance 0.16.2 benchmarks for
single-hart XiangShan Linux runs:

`dotty`, `finagle-http`, `finagle-chirper`, `neo4j-analytics`, and `movie-lens`.

Each case image contains a minimal Debian Trixie OpenJDK 21 root under
`/opt/debian`, a static `nemu-trap` helper, a single-benchmark trimmed
Renaissance launcher, and the unified `XiangShanPlugin`. The guest mounts
`/proc`, `/sys`, `/dev`, and `/tmp`, enables the `127.0.0.1` loopback
interface, enters `/opt/debian` with a plain `chroot`, runs the
benchmark, validates the Renaissance JSON result, and finishes with
`nemu-trap 0` (or `nemu-trap 1` on failure).

## Build

```sh
make renaissance-list
make linux/renaissance-dotty -j$(nproc)
make linux/renaissance -j$(nproc)       # all five cases
make renaissance-images -j$(nproc)       # export all images
```

Each firmware image is written to
`build/linux-workloads/renaissance/<case>/fw_payload.bin`. Exported images use
`build/images/renaissance/bin/<case>.fw_payload.bin`. These workloads are not
part of the default `make tarball` image set.

The default device tree is
`xiangshan-fpga-noAIA-mem16g-novec` and firmware assembly requires at least
16 GiB of DTS memory. The usual `DEFAULT_DTB=`, `BUILDROOT_DIR=`,
`LINUX_IMAGE=`, `GCPT_BIN=`, `SBI_BUILD_DIR=`, `SBI_BIN=`, and
`CROSS_COMPILE=` overrides are supported. By default the cross compiler is
taken from `$(BUILDROOT_DIR)/output/host/bin/riscv64-linux-`.

`links.txt` pins the immutable Renaissance GPL release JAR, a small `ecj`
compiler JAR (used only when the host neither provides `javac` nor the
`jdk.compiler` module), and the complete Debian Trixie OpenJDK 21 dependency
closure. Every Debian `.deb` URL is resolved through the Debian Snapshot API
to its permanent `https://snapshot.debian.org/archive/debian/<timestamp>/...`
location, and every entry carries a SHA-256 checksum. `build.sh` unpacks the
packages with `dpkg-deb -x` into the shared `/opt/debian` tree, creates the
merged-usr symlinks and minimal `/etc` files, builds a static `nemu-trap` with
`$(CROSS_COMPILE)gcc`, extracts `asm-9.7.1.jar` from the pinned Renaissance
release to compile the Finagle bytecode patch tool, and compiles
`XiangShanPlugin.java`.

Set `RENAISSANCE_RV_JDK_INPUT=/path/to/rv64-jdk` (directory or tar/zip
archive) to stage an alternative RV64 JDK at
`/opt/debian/usr/lib/jvm/java-21-openjdk-riscv64` instead of the pinned
OpenJDK 21 packages.

## Per-case JAR trimming and adaptations

Each case keeps only its Renaissance module closure instead of the full suite
JAR:

| case | retained modules | notable adaptations |
|---|---|---|
| `dotty` | `scala-dotty`, `renaissance-harness_3` | pure Java compiler run |
| `finagle-http` | `twitter-finagle`, `renaissance-harness_3`, `renaissance-core` | optional native JARs (Zstd JNI, Netty epoll, tcnative) omitted; bytecode adapts bind address to `127.0.0.1:0`, requires HTTP 200 per response, awaits server close future; Java NIO Netty properties |
| `finagle-chirper` | `twitter-finagle`, `renaissance-core`, `renaissance-harness_2.13`, `renaissance-harness_3` | Zstd JNI omitted; benchmark metadata filtered to Chirper; Java NIO Netty properties |
| `neo4j-analytics` | standalone `single/neo4j-analytics.jar` plus its `shared/` and `unique/` classpath | index-online wait extended from 100 s to 3600 s in `neo4j_2.13-0.16.2.jar`; RV64 `libjnidispatch.so` extracted to `/usr/lib/neo4j-jna`; native Netty/Snappy/Neo4j native access disabled |
| `movie-lens` | `apache-spark`, `renaissance-core`, `renaissance-harness_2.13`, `renaissance-harness_3` | standalone MovieLens metadata; Java NIO Spark transport with LZF compression and Hadoop native libraries disabled |

`run.sh` adds `--add-opens=...` module openings for the Finagle, Neo4j, and
Spark JVMs, sets `java.io.tmpdir=/work/tmp`, and runs with
`-XX:ActiveProcessorCount=1 -XX:+UseSerialGC -XX:TieredStopAtLevel=1`.

## Build-time controls

The case image reads `/etc/default/renaissance` at boot. These Make variables
are baked into each image and change the corresponding configuration:

| variable | default | meaning |
|---|---|---|
| `PROFILING`, `RENAISSANCE_PROFILING` | `1` | emit `nemu-trap 257` (0x101) before the first measured iteration (`0` disables it, leaving timer interrupts enabled) |
| `RENAISSANCE_REPS` | per-case (3/42/10/2/2) | total repetitions; override to `1` or `2` for a quick NEMU smoke test (warmup count is clamped below repetitions) |
| `RENAISSANCE_WARMUP_REPS` | per-case (2/2/2/1/1) | explicit warmup repetitions; must be less than `RENAISSANCE_REPS` |
| `RENAISSANCE_REQUESTS` | `150` for `finagle-http`, `50` for `finagle-chirper` | per-operation request count override |
| `RENAISSANCE_CONFIGURATION` | `test` | MovieLens configuration name |
| `RENAISSANCE_NEO4J_LONG_QUERY_THREADS` | `1` | Neo4j long-query threads |
| `RENAISSANCE_NEO4J_SHORT_QUERY_REPEATS` | `1` | Neo4j short-query repeats |
| `RENAISSANCE_NEO4J_MUTATOR_QUERY_REPEATS` | `1` | Neo4j mutation-query repeats |
| `RENAISSANCE_JVM_XMS` / `RENAISSANCE_JVM_XMX` | `256m` / `3072m` | JVM heap limits |

The default repetitions and overrides match the calibrated workloads. For a
short NEMU smoke test, for example:

```sh
make linux/renaissance-dotty RENAISSANCE_REPS=2 -j$(nproc)
make linux/renaissance-dotty PROFILING=0 RENAISSANCE_REPS=1 -j$(nproc)
```

## Profiling marker

`XiangShanPlugin` implements `Plugin.AfterOperationSetUpListener` and
`Plugin.MeasurementResultListener`. When `afterOperationSetUp` reports the
first measured iteration (`index == warmup_reps`), it prints
`RENAISSANCE_WARMUP_DONE` and, if profiling is enabled, `RENAISSANCE_ROI_BEGIN`
and invokes `/usr/bin/nemu-trap 257` (0x101). It never calls `0x100`, so timer
interrupts stay enabled for the workload, and no extra helper arguments are
passed.

The guest JVM console (including `-Xlog:library=info`) is captured in
`/work/renaissance_java.log` and checked by `verify-jvm-log.awk`. Native load
failures (`UnsatisfiedLinkError`, `Failed to load native library`,
`wrong ELF class`) and unexpected application JNI libraries are rejected:
loaded libraries must live under `/usr/lib/jvm/java-21-openjdk-riscv64/lib/`,
except that `neo4j-analytics` also loads the extracted RV64
`/usr/lib/neo4j-jna/libjnidispatch.so`. A separate `/work` tmpfs is mounted in
the guest (`4g` for `dotty`, `6g` for the other cases) for scratch, temporary,
result, and log files.

After the benchmark exits, the result JSON is verified with
`verify-result.awk` (format version 6, strict bracket/string completeness, one
`normal` termination, exactly `reps` positive durations, non-zero measured
elapsed time, and per-case request/query accounting). Only then does the guest
call `nemu-trap 0`; any failure routes to `nemu-trap 1`.
