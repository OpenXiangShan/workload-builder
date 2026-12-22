# DaCapo 23.11-MR2 Chopin Linux Workloads

This suite packages nine verified Java benchmarks from DaCapo
`23.11-MR2-chopin` (`tomcat`, `cassandra`, `kafka`, `spring`, `h2`, `h2o`,
`xalan`, `lusearch`, and `luindex`) for single-hart NEMU Linux images.

Each case runs a Debian 13 (Trixie) RV64 OpenJDK 21 JRE unpacked without
privileges into `/opt/debian` inside the initramfs. Unpacking happens directly
on the build host without namespaces, user-mode emulation, package maintainer
scripts, or elevated privileges: the pinned `.deb` closure is unpacked with
`dpkg-deb -x`, merged-usr symlinks are created, and the dynamic loader paths are
supplied through `LD_LIBRARY_PATH` at runtime. An optional RV64 JDK directory or
tar archive can replace the Debian JRE with `DACAPO_RV_JDK_INPUT=/path/to/rv64-jdk`.

## Build

```sh
make -s dacapo-list
make DACAPO_DEFAULT_DTB=xiangshan-fpga-noAIA-mem16g-novec \
  linux/dacapo-tomcat -j$(nproc)
make DACAPO_DEFAULT_DTB=xiangshan-fpga-noAIA-mem16g-novec \
  linux/dacapo -j$(nproc)          # all nine cases
make dacapo-images -j$(nproc)      # export build/images/dacapo/bin/<case>.fw_payload.bin
```

The build host needs `java` (for `javac` or the bundled `ecj-4.27.jar` fallback)
and a RISC-V Linux cross compiler for a tiny static guest helper; the buildroot
toolchain is used by default. The defaults can be overridden with `BUILDROOT_DIR`,
`LINUX_IMAGE`, `GCPT_BIN`, `SBI_BUILD_DIR`, `SBI_BIN`, `CROSS_COMPILE`,
`DEFAULT_DTB`, and `DACAPO_DEFAULT_DTB`. The default DTB is
`xiangshan-fpga-noAIA-mem16g-novec` and the firmware builder enforces at least
16 GiB of memory (`DTB_MIN_MEMORY_BYTES=17179869184`).

`links.txt` pins the official DaCapo Chopin archive plus the 58 Debian Trixie
`openjdk-21-jre-headless` closure packages using immutable
`snapshot.debian.org` URLs and SHA-256 digests. A shared `common.stamp` unpacks
the Debian root and prepares one trimmed payload archive per case; each case
overlays only its payload into `/opt/debian/dacapo`, so the 6.3 GB distribution
is never fully extracted or duplicated into every image.

The suite is intentionally independent of the default `make tarball` workload
lists, so the upstream tarball CI target skips it. `WORKLOAD_DIRS` still
includes the build directory for `clean-workloads`.

## Per-case payload trimming and compatibility patches

Only files named by each case's DaCapo checksum manifest (plus the harness JAR
and `dat/logging.properties`) are extracted from the DaCapo archive. Large
unused inputs are excluded while the checksum manifest is updated accordingly:

- `h2o` keeps only the selected size's CSV (`citibiketripdata201908s.csv` for
  `small`, `citibiketripdata201908.csv` for `default`) instead of all 466 MB;
  the stock `DacapoH2OFacade` DRF random seed is fixed to 42 for reproducibility.
- `luindex` keeps only the selected size's Markdown inputs instead of the 9 GB
  `enwiki-1.txt`/`enwiki-2.txt` corpus.
- `lusearch` removes the unused `index-enwiki/` corpus from both the payload and
  `META-INF/md5/lusearch.MD5`, retaining `index-default/` and `queries/` for the
  `small` and `default` sizes.
- `tomcat` switches the HTTP connector to `127.0.0.1` with
  `Http11NioProtocol`, removes `AprLifecycleListener`, and refreshes the
  `dat/tomcat/conf/server.xml` MD5 entry.
- `kafka` binds ZooKeeper and Kafka to `127.0.0.1`, disables native transport
  and compression, configures scratch log directories on tmpfs, and refreshes
  all modified `dat/kafka` checksums.
- `cassandra` applies the audited pure-Java bytecode patches (JNA/SIGAR/NativeLibrary
  fallbacks, pure-Java LZ4/Snappy, Unsafe memory access, deterministic YCSB seed,
  and clean server drain), widens the server and YCSB CQL client request
  timeouts to 300000 ms (300 s) so host-wall-clock GC/JIT pauses under NEMU do
  not trigger spurious timeout failures, and refreshes its checksum manifest.

All cases share single-core JVM flags (`-XX:-UsePerfData`,
`-XX:ActiveProcessorCount=1`, `-XX:+UseSerialGC`, `-XX:TieredStopAtLevel=1`,
`-Djava.net.preferIPv4Stack=true`, `-Xlog:library=info`) and per-case flags that
suppress native-library lookups (`-Dio.netty.transport.noNative=true`,
`-Dorg.xerial.snappy.purejava=true`, F2j BLAS/LAPACK/ARPACK, disabled XGBoost,
empty `java.library.path` for Spring, etc.).

## Runtime controls

Build-time make variables are baked into `/etc/default/dacapo` and read by
`run.sh`:

| variable | default | meaning |
|---|---|---|
| `DACAPO_SIZE` | `small` | DaCapo input size (`small` or `default`) |
| `DACAPO_ITERS` | per case | total DaCapo iterations |
| `DACAPO_WARMUP_ITERS` | per case | warmup iterations before the first profiling trigger; clamped to `min(warmup, DACAPO_ITERS - 1)`, or `0` when `DACAPO_ITERS=1` |
| `DACAPO_PROFILING` | `1` | `PROFILING=0` or `DACAPO_PROFILING=0` omits the `nemu-trap 257` begin marker |
| `DACAPO_JVM_XMS` | `tomcat=64m`, others `128m` | initial Java heap |
| `DACAPO_JVM_XMX` | `tomcat=768m`, others `2048m` | maximum Java heap |
| `DACAPO_RV_JDK_INPUT` | Debian JRE | optional RV64 JDK directory or archive override |

Per-case default iteration and warmup counts:
`tomcat=10/2`, `cassandra=8/2`, `kafka=2/1`, `spring=17/2`, `h2=7/2`,
`h2o=6/2`, `xalan=40/1`, `lusearch=5/2`, `luindex=3/1`
(total iterations / warmup-ROI warmups). Pass `DACAPO_ITERS=1` or
`DACAPO_ITERS=2` for a quick NEMU smoke test; the configured warmup is
automatically clamped so the first measured iteration still triggers once.

At guest boot, `run.sh` mounts `proc`, `sysfs`, `devtmpfs`, and tmpfs `/tmp`
(including the chroot's `/tmp/scratch`), brings up loopback `127.0.0.1`, and
executes the benchmark inside `chroot /opt/debian`. The embedded
`XiangShanCallback` emits `nemu-trap 257` once, at the start of the first
measured iteration after the configured warmup rounds have validated, when
profiling is enabled; timer interrupts remain enabled and no extra busy-work
loop is inserted. After the JVM exits, `run.sh` validates the DaCapo `PASSED`
line, rejects JNI/load/validation errors (including any loaded JVM native
library outside `$JAVA_HOME/lib/`), and checks case-specific business
evidence: Cassandra YCSB CSV results and server drain, H2O service shutdown,
Kafka producer ACK evidence and processed request counts, and Spring HTTP
request completion plus clean shutdown. NEMU is then terminated with
`/bin/nemu-trap 0` on success or `/bin/nemu-trap 1` on failure.

Example NEMU smoke run through a built image:

```sh
make DACAPO_ITERS=1 linux/dacapo-xalan -j$(nproc)
```

Use `DEFAULT_DTB=<basename>` when targeting a different compatible machine; the
selected DTB must provide enough memory for the JRE heap and tmpfs scratch.
