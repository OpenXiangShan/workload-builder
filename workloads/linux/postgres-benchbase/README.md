# PostgreSQL 17 BenchBase Linux Workloads

This suite packages a Debian Trixie RV64 PostgreSQL 17.12 server/client and
OpenJDK 21 JRE headless runtime together with CMU BenchBase `v2023` built for
the `postgres` profile. Four OLTP benchmarks are exposed as separate cases:

`smallbank`, `sibench`, `twitter`, and `ycsb`.

`links.txt` pins the BenchBase `v2023` source archive, Apache Maven 3.9.9
(from Maven Central), and the 56 Debian `.deb` files (PostgreSQL 17, OpenJDK
21, `iproute2`, `util-linux` for `setpriv`, and their minimal runtime closure)
by SHA-256. Every Debian package uses a permanent
`snapshot.debian.org/archive/debian/<timestamp>/pool/...` URL. No host root,
`sudo`, `proot`, or QEMU is required to build an image.

## Build

```sh
make postgres-benchbase-list
make CROSS_COMPILE=/path/to/riscv64-linux- linux/postgres-benchbase-sibench -j$(nproc)
make CROSS_COMPILE=/path/to/riscv64-linux- linux/postgres-benchbase -j$(nproc)   # all four cases
make CROSS_COMPILE=/path/to/riscv64-linux- postgres-benchbase-images -j$(nproc)   # export images
```

The default cross compiler is the Buildroot toolchain at
`$(BUILDROOT_DIR)/output/host/bin/riscv64-linux-`; override it with
`CROSS_COMPILE`, `POSTGRES_BENCHBASE_CROSS_COMPILE`, or `BUILDROOT_DIR`. In a
cold tree the default toolchain is built before the shared runtime.
`LINUX_IMAGE`/`POSTGRES_BENCHBASE_LINUX_IMAGE`,
`GCPT_BIN`/`POSTGRES_BENCHBASE_GCPT_BIN`,
`SBI_BUILD_DIR`/`SBI_BIN`/`POSTGRES_BENCHBASE_SBI_BUILD_DIR`/`POSTGRES_BENCHBASE_SBI_BIN`,
and `DTC`/`POSTGRES_BENCHBASE_DTC` can also be overridden on the command line
or through the corresponding make variables. `POSTGRES_BENCHBASE_DTC` inherits
`$(DTC)` when set and otherwise falls back to the Buildroot `dtc`; `SBI_BIN` is
copied as a regular file so firmware size checks never see a symlink. Firmware
variant stamps include the Linux image, GCPT, SBI, and DTC paths, and the
shared runtime stamp uses content SHA-256 fingerprints of
`POSTGRES_BENCHBASE_DIST_TGZ` and `POSTGRES_BENCHBASE_SEED_TAR` (empty
placeholder when unset or missing).

The shared runtime is built once (`common.stamp`). To keep shared NFS traffic
to large sequential files, all small-file work (`dpkg-deb -x`, pruning,
BenchBase staging, hook compilation, and Maven) happens in a node-local
`mktemp -d` directory under `/tmp`; the finished tree is written as the
uncompressed archive `build/linux-workloads/postgres-benchbase/common-package.tar`.
Each case unpacks that archive in its own local `/tmp` directory, writes its XML
and config, and atomically moves `rootfs.cpio.tmp` to `rootfs.cpio`.

BenchBase is built from the pinned `v2023` source with Maven 3.9.9 and the
`postgres` profile; the build adds `<tarLongFileMode>posix</tarLongFileMode>`
to `pom.xml` so assembly succeeds with large host GIDs. The patched Java
overlay (`patch_benchbase.py` plus `FactoryPgBenchBase.java`) is compiled
against the resulting kit with the host Java 21 JDK (`jdk.compiler`) and staged
as `/postgres-benchbase/classes`. A host Java 21 JDK is therefore required in
both build modes; building from source also needs Maven Central access (the
Maven local repository and build tree live inside the node-local temporary
directory and are removed on exit). To skip Maven and its network download,
pass a prebuilt BenchBase distribution:

```sh
make POSTGRES_BENCHBASE_DIST_TGZ=/path/to/benchbase-postgres.tgz \
  linux/postgres-benchbase -j$(nproc)
```

The archive must contain `benchbase-postgres/benchbase.jar`,
`benchbase-postgres/config/plugin.xml`, and
`benchbase-postgres/data/twitter/twitter_{tweetids,user_ids}.txt`; it is
staged as the `benchbase-postgres` directory in the guest image. Unused TPC-H
and templated data files are pruned, while the Twitter trace files are retained.
Guest man pages, info/locale data, systemd/init integration, unused PostgreSQL
client tools, and unused iproute2/util-linux binaries are stripped from the
private chroot to keep each initramfs compact; license material
(`usr/share/common-licenses`, per-package `usr/share/doc/*/copyright*`, and
OpenJDK `legal/`) is preserved.

Each NEMU firmware image is written to
`build/linux-workloads/postgres-benchbase/<case>/fw_payload.bin`. Exported
images use the same case names under `build/images/postgres-benchbase/bin/`.
The default device tree is `xiangshan-fpga-noAIA-mem16g-novec` with
`DTB_MIN_MEMORY_BYTES=17179869184`; override `DEFAULT_DTB` or
`POSTGRES_BENCHBASE_DEFAULT_DTB` for another compatible machine. This suite is
not added to `WORKLOADS_LINUX`/`ROOTFS`/`DT_DIRS`, so `make tarball` and
`make workloads` skip it. It is a single-hart deterministic suite: `MULTIHART=1`,
`WORKLOAD_CPUS`, and `WORKLOAD_RT_POLICY` are rejected, and default single-hart
builds install no scheduling helpers.

## Runtime layout and flow

The workload rootfs overlays the Buildroot base initramfs. Its `/etc/inittab`
runs `/postgres-benchbase/launch.sh`, which mounts `devtmpfs`, `proc`, `sys`, a
6 GiB `/work` tmpfs, a 512 MiB `/tmp` tmpfs, and a 1 GiB `/dev/shm` tmpfs
inside `/opt/debian`, then chroots into the Debian runtime and runs
`/bin/sh /postgres-benchbase/run.sh`.
`/usr/bin/nemu-trap` in the chroot is a statically linked RV64 helper compiled
from the workload's `nemu-trap.c` (accepts decimal or `0x`-prefixed hex codes);
it invokes the NEMU trap instruction and returns 0 normally (so code 257 starts
profiling without stopping the guest).

For each case the guest performs:

1. Bring up loopback (`127.0.0.1/8`) and, when `POSTGRES_BENCHBASE_LO_QUICKACK=1`
   (the default for `ycsb`; opt-in for the other cases), configure an 8 MiB
   loopback TCP window (`tcp_rmem`/`tcp_wmem` = `4096 8388608 16777216`,
   `rmem_default`/`wmem_default` = `8388608`, `rmem_max`/`wmem_max` =
   `16777216`, `tcp_moderate_rcvbuf=0`, `tcp_autocorking=0`,
   `tcp_low_latency=1`, `tcp_slow_start_after_idle=0`) and replace both local
   routes (`127.0.0.1` and `127.0.0.0/8`) with
   `quickack 1 initcwnd 64 initrwnd 64`. Configuration is verified strictly:
   the full `tcp_rmem` and `tcp_wmem` triples, defaults, scalar sysctls, and
   both routes must be applied or the run fails through `nemu-trap 1`.
2. Without `POSTGRES_BENCHBASE_SEED_TAR`, initialize `/work/pgdata` with
   `initdb --auth=trust --encoding=UTF8 --locale=C`, start PostgreSQL 17, create
   role `admin` (password `password`) and database `benchbase`, then run one
   preparation JVM with `--create=true --load=true` against the generated
   `seed.xml`. With a pre-seeded datadir archive, extract it over `/work/pgdata`
   and skip both `initdb` and the preparation JVM. The seeded datadir must
   correspond to the selected case and scale.
3. Start `postgres` as the `postgres` user (uid/gid 100 via `/usr/bin/setpriv`)
   with `wal_level=minimal`, `max_wal_senders=0`, `archive_mode=off`,
   `shared_buffers=512MB`, `synchronous_commit=off`, `fsync=off`,
   `autovacuum=off`, `jit=off`, `max_connections=64`,
   `shared_memory_type=mmap`, `ssl=off`, and UTC timezone on `127.0.0.1:5432`
   and `/work/pgrun`. `SHOW` verification requires `wal_level=minimal`,
   `max_wal_senders=0`, `archive_mode=off`, `shared_buffers=512MB`, and
   `jit=off`. Table row counts and key ranges are validated against the case
   scale, and `MemAvailable` must remain at least 4 GiB.
4. Run **one measured JVM** with `-Dss.pg.count_mode=true`,
   `-Dss.pg.warmup_txns=W`, and `-Dss.pg.roi_txns=R` against `run.xml`. All
   random sources (`Phase`, `distributions.Utils`, `BenchmarkModule`) and
   business timestamps (`InsertTweet`, `TwitterWorker`) are patched for
   determinism using `POSTGRES_BENCHBASE_SEED` (default `20261226`), and
   `LatencyRecord` accumulation is disabled in count mode. `FactoryPgBenchBase`
   counts completed transactions rather than wall-clock time: after exactly `W`
   warmup transactions it emits `PG_<CASE>_WARMUP_DONE` directly to
   `/dev/console`, invokes `/usr/bin/nemu-trap 257` when
   `PROFILING=1`, and starts the measured ROI; after exactly `R` ROI
   transactions it emits `PG_<CASE>_ROI_SUMMARY` (with `half_stats` and
   `txn_stats`) directly to `/dev/console` and invokes
   `/usr/bin/nemu-trap 0` (`HIT GOOD TRAP`) before `Collections.sort` or DB
   shutdown. JVM flags include `-XX:-UsePerfData -Xms256m -Xmx1536m
   -XX:ActiveProcessorCount=1 -XX:+UseSerialGC -XX:TieredStopAtLevel=1
   -XX:-UseRVV`, and the guest sets `OPENSSL_riscvcap=RV64GC`.
5. Strict validation: `Worker.doWork()` and `ThreadBench` never swallow
   errors. In count mode, PostgreSQL serialization conflicts (SQLState `40001`,
   errorCode `0`) are retryable: each retry increments `internal_retries` and
   the transaction is retried up to the `maxRetries` cap (XML `retries`,
   default `3`); exhausting that cap or any non-retryable SQLException,
   commit/rollback failure, or uncaught exception traps immediately (`0x1`).
   SmallBank's six procedures enforce `updated == 1` on every balance update
   and require positive affected rows for successful transactions; only explicit
   insufficient-funds / negative-balance user aborts are allowed, and any user
   abort in another case is fatal. The SmallBank 5% user-abort guardrail
   (`measure_user_aborts * 20 <= measure_ok`) applies to the ROI phase only:
   warmup user aborts are still recorded verbatim in `warmup_user_aborts` but
   do not trigger the ROI guardrail. The 4 GiB `MemAvailable` floor is checked
   synchronously during warmup/ROI sampling.

`validate_results.sh CASE LOG_FILE [EXPECTED_WARMUP_TXNS EXPECTED_ROI_TXNS
[EXPECTED_SCALE]] [--guest-only] [--expect-quickack 0|1]
[--expect-profiling 0|1]` cross-checks a captured console log (BusyBox awk
only): every JSON marker (`PG_SHOW_CHECK`, `PG_MEM_CHECK`, `PG_TABLE_COUNTS`,
`PG_<CASE>_WARMUP_DONE`, `PG_<CASE>_ROI_SUMMARY`) must be fully closed and
syntactically valid JSON with all numeric fields present and legal; exactly one
`PG_SHOW_CHECK`, `PG_<CASE>_WARMUP_DONE`, and `PG_<CASE>_ROI_SUMMARY` marker;
exact warmup/ROI transaction and abort counts; `failed_requests=0`; per-sample
and summary 4 GiB memory floors; `half_stats` and `txn_stats` sums; optional
`PG_TABLE_COUNTS` row/key bounds when `EXPECTED_SCALE` is given. A complete NEMU
log must contain exactly one `HIT GOOD TRAP` after `ROI_SUMMARY` and no
`HIT BAD TRAP`, non-zero trap code, or FATAL marker; `--guest-only` skips only
the `HIT GOOD TRAP` requirement while still rejecting BAD TRAP/FATAL and
checking every guest marker. `PG_LO_QUICKACK_OK` defaults to required for
`ycsb` and forbidden for the other cases (override with
`--expect-quickack`); `PG_<CASE>_PROFILING_SKIPPED` is cross-checked against
the NEMU trap-`0x101`/`Start profiling` events unless `--guest-only` or an
explicit `--expect-profiling` value selects the expected behavior.

All four cases share type `POSTGRES`, driver `org.postgresql.Driver`, URL
`jdbc:postgresql://127.0.0.1:5432/benchbase?sslmode=disable&ApplicationName=<case>&reWriteBatchedInserts=true`,
isolation `TRANSACTION_READ_COMMITTED`, batchsize 128, `terminals=1`,
`loaderThreads=1`, `rate=unlimited`, and `randomSeed=POSTGRES_BENCHBASE_SEED`.
Defaults:

| case | scale | weights | procedures | default quickack |
|---|---:|---|---|---:|
| `smallbank` | 1 | 15,15,15,25,15,15 | Amalgamate, Balance, DepositChecking, SendPayment, TransactSavings, WriteCheck | 0 |
| `sibench` | 1 | 50,50 | MinRecord, UpdateRecord | 0 |
| `twitter` | 5 | 1,1,7,90,1 | GetTweet, GetTweetsFromFollowing, GetFollowers, GetUserTweets, InsertTweet | 0 |
| `ycsb` | 100 | 50,5,15,10,10,10 | ReadRecord, InsertRecord, ScanRecord, UpdateRecord, DeleteRecord, ReadModifyWriteRecord | 1 |

`twitter` also sets `tracefile`, `tracefile2`, and `base_ip=10.1.`; `ycsb` sets
`fieldSize=100`. `sibench` must stay at scale 1. Both `gen_benchbase_xml.py`
and `run.sh` enforce upstream `Math.round(base * scale)` minimums, rejecting
scales whose effective counts would break loaders or procedures:
`twitter` users >= 2 and tweets >= 1 (e.g. `scale=0.002` yields 1 user),
`smallbank` accounts >= 2, `sibench` rows >= 1, and `ycsb` rows >= 1.

## Runtime controls

Make variables:

| variable | default | meaning |
|---|---|---|
| `POSTGRES_BENCHBASE_WARMUP_TXNS` | `1000` | exact warmup transaction count before `nemu-trap 257` / ROI transition |
| `POSTGRES_BENCHBASE_ROI_TXNS` | `1000` | exact measured ROI transaction count before `PG_<CASE>_ROI_SUMMARY` + `nemu-trap 0` |
| `POSTGRES_BENCHBASE_SCALE` | per-case table | BenchBase scalefactor override for all cases |
| `POSTGRES_BENCHBASE_SEED` | `20261226` | fixed random seed baked into Java sources and XML |
| `POSTGRES_BENCHBASE_LO_QUICKACK` | empty (`ycsb`→1, others→0) | enable loopback quickack route metric setup and strict verification |
| `POSTGRES_BENCHBASE_PROFILING` / `PROFILING` | `1` | emit `nemu-trap 257` at the warmup boundary; `0` omits the begin marker |
| `POSTGRES_BENCHBASE_DIST_TGZ` | empty | optional prebuilt `benchbase-postgres.tgz` to skip Maven |
| `POSTGRES_BENCHBASE_SEED_TAR` | empty | optional tar.gz of a pre-seeded PostgreSQL datadir |
| `POSTGRES_BENCHBASE_DEFAULT_DTB` | `$(DEFAULT_DTB)` or `xiangshan-fpga-noAIA-mem16g-novec` | target DTB profile |
| `POSTGRES_BENCHBASE_DTB_MIN_MEMORY_BYTES` | `17179869184` | minimum DTB memory validation |

Short NEMU smoke example (tiny transaction counts, online load):

```sh
make CROSS_COMPILE=/path/to/riscv64-linux- linux/postgres-benchbase-sibench \
  POSTGRES_BENCHBASE_DIST_TGZ=/path/to/benchbase-postgres.tgz \
  POSTGRES_BENCHBASE_WARMUP_TXNS=2 POSTGRES_BENCHBASE_ROI_TXNS=4 -j$(nproc)
```

With `POSTGRES_BENCHBASE_SEED_TAR=/path/to/seeded_pg_data.tar.gz`, the archive
is stored at `/postgres-benchbase/seeded_pg_data.tar.gz` in the chroot,
extracted over `/work/pgdata` at boot, and both `initdb` and the preparation
`--create=true --load=true` JVM are skipped. The final `nemu-trap 0` is always
emitted; setting `PROFILING=0` only omits the begin marker. Inside the guest,
the generated `/etc/default/postgres-benchbase` records the case, workload ID,
warmup/ROI counts, scale, profiling, seeded, quickack, random seed, and 16 GiB
memory requirement. `gen_benchbase_xml.py` is the single source of truth for
all four XML templates, their per-case defaults, and the guest defaults file.
