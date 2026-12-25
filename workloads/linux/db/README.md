# PostgreSQL and MariaDB workloads

Build one case with `make linux/db-pg-smallbank`, list all six with `make db-list`,
or export the suite with `make db-images`. The default is single-hart NEMU.
These targets are independent of the default workload tarball.

For a four-hart QEMU image with one server CPU and three client CPUs, run

```sh
make -j4 db-images PLATFORM=qemu MULTIHART=1 HARTS=4 PROFILING=1 \
  DEFAULT_DTB=xiangshan-fpga-noAIA-4hart-mem16g-novec \
  DB_SERVER_CPUS=0 DB_CLIENT_CPUS=1-3 \
  WORKLOAD_RT_POLICY=fifo WORKLOAD_RT_PRIORITY=99
```

Images go to `build/images/db/bin/<case>.fw_payload.qemu.bin` or
`<case>.fw_payload.bin` for NEMU. Override the export directory with
`DB_IMAGE_DIR`. For QEMU, use `HARTS=4 QEMU_MEMORY=16G` with the repository
runner and the matching four-hart firmware.

| Case | Warmup (s) | Measurement (s) | Initial scale |
| --- | ---: | ---: | --- |
| pg-smallbank | 5 | 148 | 1 |
| pg-sibench | 3 | 135 | 1 |
| pg-twitter | 3 | 133 | 1 |
| pg-ycsb | 12 | 135 | 10 |
| pg-sysbench | 5 | 120 | 4 tables of 100,000 rows |
| mysql-sysbench | 5 | 120 | 4 tables of 100,000 rows |

Use `DB_WARMUP_SEC` and `DB_ROI_SEC` for positive whole-second overrides.
`DB_SCALE` sets the BenchBase scale factor. Keep it large enough to populate
the benchmark, especially SIBench which has only ten records at scale 1.
`DB_TABLES` and `DB_TABLE_SIZE` control sysbench. For example, a short run
can use `DB_WARMUP_SEC=3 DB_ROI_SEC=6 DB_TABLES=2 DB_TABLE_SIZE=1000`.

## Build and execution

The build uses Bash, GNU cpio, dpkg-deb, Python 3.9+, the Linux toolchain,
and for BenchBase, patch and JDK 21. Each component's `links.txt` pins its
downloads by SHA-256. The guest uses Debian riscv64 packages unpacked without
running maintainer scripts. BenchBase v2023 compiles from source with the
PostgreSQL profile's pinned jars. Building sysbench needs no JDK.

Each guest starts one local database in tmpfs. PostgreSQL 17 runs initdb and
the postmaster as postgres. The loopback-only server trusts local connections
inside the disposable guest. MariaDB uses a local socket for administration.
The guest checks readiness, disables Linux RT bandwidth throttling
(`sched_rt_runtime_us=-1`) when `WORKLOAD_RT_POLICY` is `fifo` or `rr`, and
exits immediately after ROI validation when `PROFILING=1` so `nemu-trap 258`
and `GOOD TRAP` stop profiling before server shutdown. With `PROFILING=0`, it
shuts down the server and verifies the shutdown log before reporting success.

* BenchBase reuses the MySQL suite's transaction mixes, READ COMMITTED isolation,
  timing and scale defaults. A separate JVM creates and loads the schema.
  The measurement JVM uses native warmup. The patch invokes the ROI marker
  at the state transition and counts successful commits only for requests
  entirely within the measurement window.
* sysbench prepares the schema once and runs `oltp_read_write` for warmup and
  measurement. Each client runs in a separate single-threaded process with a
  distinct seed to avoid concurrent RV64 LuaJIT initialization in one process.
  The ROI begins before starting the measured clients. Each client must report
  positive transaction and query counts in both phases.

Profiling defaults to 1. Trap 257 is broadcast to the other harts before hart 0.
Use `PROFILING=0` to omit this marker. The common launcher ends profiling after
validation and shutdown.

## Optional scheduling

Set both role masks or leave both unset. They must be disjoint subsets of
`WORKLOAD_CPUS` (all guest CPUs by default) and together include hart 0 for
multi-hart profiling. The number of client CPUs determines the BenchBase
terminal count, JVM processor count and number of sysbench clients.
`WORKLOAD_RT_POLICY=fifo|rr` enables real-time scheduling with
`WORKLOAD_RT_PRIORITY=1..99` (default 50). The postmaster inherits the policy
before dropping privileges, and its backends inherit it on fork.
`WORKLOAD_POLICY_DEBUG=1` additionally samples live processes via procfs when
scheduling is enabled. With no affinity or RT policy, scheduling helpers are
omitted.
