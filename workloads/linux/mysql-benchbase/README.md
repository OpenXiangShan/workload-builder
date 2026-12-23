# MariaDB BenchBase Linux Workloads

This suite packages a Debian Trixie RV64 MariaDB 11.8.9 server/client and
OpenJDK 21 JRE headless runtime together with CMU BenchBase `v2023` built for
the `mysql` profile. Ten OLTP benchmarks are exposed as separate cases:

`tpcc`, `ycsb`, `smallbank`, `sibench`, `tatp`, `twitter`, `voter`,
`wikipedia`, `epinions`, and `seats`.

`tpcc`, `ycsb`, `smallbank`, `sibench`, `tatp`, `twitter`, `voter`, and
`wikipedia` align with the verified MariaDB 16 GiB parameter set. `epinions`
and `seats` are extended OLTP sub-benchmarks supported on the same BenchBase
framework (with MySQL/MariaDB configs aligned to the upstream samples and the
same transaction mix).

`links.txt` pins the BenchBase `v2023` source archive, Apache Maven 3.9.9, and
the 45 Debian `.deb` files (MariaDB server/client, OpenJDK 21 JRE headless,
base-files license data, and their minimal runtime closure). Every Debian
package uses a permanent
`snapshot.debian.org/archive/debian/<timestamp>/pool/...` URL and a SHA-256
checksum. No host root, `sudo`, `proot`, or QEMU is required to build an image.

## Build

```sh
make mysql-benchbase-list
make CROSS_COMPILE=/path/to/riscv64-linux- linux/mysql-benchbase-tpcc -j$(nproc)
make CROSS_COMPILE=/path/to/riscv64-linux- linux/mysql-benchbase -j$(nproc)   # all ten cases
make CROSS_COMPILE=/path/to/riscv64-linux- mysql-benchbase-images -j$(nproc)   # export images
```

The default cross compiler is the Buildroot toolchain at
`$(BUILDROOT_DIR)/output/host/bin/riscv64-linux-`; override it with
`CROSS_COMPILE`, `MYSQL_BENCHBASE_CROSS_COMPILE`, or `BUILDROOT_DIR`. In a cold
tree the default toolchain is built before the shared runtime. `LINUX_IMAGE`,
`GCPT_BIN`, `SBI_BUILD_DIR`, and `SBI_BIN` can also be overridden on the
command line or through the corresponding make variables; `SBI_BIN` is copied
as a regular file so firmware size checks never see a symlink.

The shared runtime is built once (`common.stamp`). To keep shared NFS traffic
to large sequential files, all small-file work (`dpkg-deb -x`, pruning,
BenchBase staging, hook compilation, and Maven) happens in a node-local
`mktemp -d` directory under `/tmp`; the finished tree is written as the
uncompressed archive
`build/linux-workloads/mysql-benchbase/common-package.tar`. Each case unpacks
that archive in its own local `/tmp` directory, writes its XML/config, and
atomically moves `rootfs.cpio.tmp` to `rootfs.cpio`.

BenchBase is built from the pinned `v2023` source with Maven 3.9.9 and the
`mysql` profile; the build adds `<tarLongFileMode>posix</tarLongFileMode>` to
`pom.xml` so assembly succeeds with large host GIDs. The phase hook
(`ThreadBench`, `Worker`, `Results`, the TATP error-classification patch, and
`MysqlBenchbaseHook`) is compiled against the resulting kit with the host Java
21 JDK (`jdk.compiler`) and staged as `/mysql-benchbase/classes`. A host Java
21 JDK is therefore required in both build modes; building from source also
needs Maven Central access for each fresh build (the Maven local repository and
build tree live inside the node-local temporary directory and are removed on
exit). To skip Maven and its network download, pass a prebuilt BenchBase
distribution:

```sh
make MYSQL_BENCHBASE_DIST_TGZ=/path/to/benchbase-mysql.tgz linux/mysql-benchbase -j$(nproc)
```

The archive must contain `benchbase-mysql/benchbase.jar`,
`config/plugin.xml`, and `data/twitter/twitter_{tweetids,user_ids}.txt`; it is
staged as the `benchbase-mysql` directory in the guest image. Unused TPC-H and
templated data files are pruned, while the Twitter trace files are retained.
Guest man pages, info/locale data, systemd/init integration, and unused MariaDB
CLI binaries are stripped from the private chroot to keep each initramfs
compact; license material (`usr/share/common-licenses`, per-package
`usr/share/doc/*/copyright*`, and OpenJDK `legal/`) is preserved.
`mariadb-install-db` is a POSIX `sh` script and needs only the packaged
`dash`, coreutils, `sed`, and `grep` binaries plus `/usr/share/mariadb`; no
runtime Perl is required.

Each NEMU firmware image is written to
`build/linux-workloads/mysql-benchbase/<case>/fw_payload.bin`. Exported images
use the same case names under `build/images/mysql-benchbase/bin/`. The default
device tree is `xiangshan-fpga-noAIA-mem16g-novec` with
`DTB_MIN_MEMORY_BYTES=17179869184`; override `DEFAULT_DTB` or
`MYSQL_BENCHBASE_DEFAULT_DTB` for another compatible machine. This suite is not
added to `WORKLOADS_LINUX`/`ROOTFS`/`DT_DIRS`, so `make tarball` and
`make workloads` skip it.

## Runtime layout and flow

The workload rootfs overlays the Buildroot base initramfs. Its `/etc/inittab`
runs `/mysql-benchbase/launch.sh`, which mounts `devtmpfs`, `proc`, `sys`, a
6 GiB `/work` tmpfs, and a 512 MiB `/tmp` tmpfs inside `/opt/debian`, then
chroots into the Debian runtime and runs `/mysql-benchbase/run.sh`.
`/usr/bin/nemu-trap` in the chroot is a statically linked RV64 helper compiled
from the workload's `nemu-trap.c`; it invokes the NEMU trap instruction and
returns 0 normally (so code 257 starts profiling without stopping the guest).

For each case the guest performs:

1. Bring up loopback (`127.0.0.1`) and mount `/work` (6 GiB tmpfs).
2. Without `MYSQL_BENCHBASE_SEED_TAR`, initialize the database in
   `/work/mysql_data`:

   ```sh
   mariadb-install-db --no-defaults --basedir=/usr --datadir=/work/mysql_data \
     --user=root --skip-test-db --skip-name-resolve --innodb-use-native-aio=0
   ```

3. Start `mariadbd` with `--user=root --basedir=/usr --datadir=/work/mysql_data
   --tmpdir=/work/tmp --socket=/work/mysqld.sock --bind-address=127.0.0.1
   --port=3306 --innodb-buffer-pool-size=256M
   --innodb-flush-log-at-trx-commit=2 --innodb-use-native-aio=0
   --performance-schema=OFF --skip-name-resolve --skip-ssl
   --max-connections=64 --lc-messages-dir=/usr/share/mariadb
   --character-sets-dir=/usr/share/mariadb/charsets`, wait for `SELECT 1`,
   create database `benchbase`, and create `admin@127.0.0.1` (password
   `password`).
4. When the database starts empty, run one preparation JVM with
   `--create=true --load=true` (no `--execute=true`) against
   `/mysql-benchbase/xml/benchbase.xml`. Then run **one measured JVM** with
   `--execute=true`; `benchbase.xml` contains two `<work>` blocks. The first
   work phase warms up the same JVM, class loading, JIT, and JDBC connection
   pool. At the transition from work 1 to work 2 the `ThreadBench` hook checks
   that warmup completed successful transactions with no `RETRY`, `ERROR`, or
   `UNKNOWN` outcomes (and no `RETRY_DIFFERENT` outside `seats`) and rejects
   any warmup user-abort type outside the case whitelist below. It
   then runs `/mysql-benchbase/capture_db_baseline.sh`, which obtains
   `Com_commit`, `Handler_commit`, and the rows-read counter through a single
   `SHOW GLOBAL STATUS WHERE Variable_name IN (...)` query, preferring
   `Rows_read` (MariaDB 10.6+/MDEV-18582 and MySQL) and falling back to the
   legacy `Innodb_rows_read` only when absent. It records those values plus
   (for Voter) the `votes` row count in `/work/db_pre_roi.txt`, and fails
   with an explicit error if neither rows-read counter is exposed. Only
   after that baseline is written does the hook—when
   `MYSQL_BENCHBASE_PROFILING=1`—directly
   invoke `/usr/bin/nemu-trap 257` and require return status 0; timer
   interrupts stay enabled. `ThreadBench` then resets the measurement window
   and runs the second work phase as pure steady-state ROI, so no cold JVM
   startup occurs after the profiling marker. A pre-seeded datadir skips the
   preparation JVM. JVM flags include `-XX:+UseSerialGC
   -XX:TieredStopAtLevel=1 -XX:-BackgroundCompilation
   -XX:ActiveProcessorCount=1`.
5. Strict validation: the Java hook records measured-phase transaction
   outcomes and rejects any `RETRY`, `ERROR`, or `UNKNOWN` status and any
   `RETRY_DIFFERENT` outside `seats` (both in ROI and in cumulative
   histograms); `seats` alone permits its native `RETRY_DIFFERENT` transition
   when a client-side reservation queue is empty and requires the cumulative
   retry-different histogram to cover the measured count. It requires positive
   successful measured transactions, and allows only benchmark-defined user
   rollbacks: TATP (`InsertCallForwarding`/`DeleteCallForwarding`/
   `UpdateSubscriberData`, with only SQL codes 1062/1452 classified as expected
   rollbacks), Wikipedia (`AddWatchList` duplicate-key abort), SmallBank
   (≤5% user aborts), TPCC (`NewOrder`/`Delivery`), and SEATS
   (`NewReservation`/`UpdateCustomer`/`UpdateReservation` expected
   concurrent-seat business rollbacks). The cumulative success
   histogram must cover both phases (`hist_completed >= warmup_ok + ok`). It
   prints `MYSQL_BENCHBASE_CLIENT_COUNTS` with every status count and abort
   type. `/mysql-benchbase/validate_results.sh` cross-checks that exactly one
   non-empty `*.summary.json` exists under `/work/results_roi`, its measured
   request/elapsed time match the client marker, `Throughput` and `Goodput`
   match the measured request/success rates, and MariaDB actually progressed
   during the pure ROI window: post-ROI minus pre-ROI
   `Com_commit`/`Handler_commit` delta ≥ successful requests,
   `Rows_read` (or legacy `Innodb_rows_read`) delta > 0, and for Voter the
   `votes` row-count delta ≥ successful requests. Any mismatch fails through
   `nemu-trap 1`.
6. Shut down `mariadbd` via `mariadb-admin ... shutdown`, verify
   `Shutdown complete`, and terminate with `/usr/bin/nemu-trap 0` (`Hit GOOD
   TRAP`). On failure the guest prints the BenchBase/MariaDB log tails and
   exits through a nonzero NEMU trap.

All ten cases share type `MYSQL`, driver `com.mysql.cj.jdbc.Driver`, URL
`jdbc:mysql://127.0.0.1:3306/benchbase?rewriteBatchedStatements=true&allowPublicKeyRetrieval=True&sslMode=DISABLED&useSSL=false`,
isolation `TRANSACTION_READ_COMMITTED`, batchsize 128, `rate=unlimited`, and
`randomSeed=20261204` (except the TPCC template, which follows the upstream
MySQL sample without `randomSeed`; `ycsb` adds `fieldSize=100`,
`loaderThreads=1`, `retries=1`; `smallbank`/`sibench`/`tatp`/`voter` add
`loaderThreads=1`; `twitter` references the bundled trace files and
`base_ip=10.1.`). The eight verified MariaDB 16 GiB cases use the production
defaults below; `epinions` and `seats` are extended sub-benchmarks on the same
framework with recipe-aligned mixes:

| case | warmup (s) | ROI (s) | scale | terminals | weights | procedures |
|---|---:|---:|---:|---:|---|---|
| `tpcc` | 3 | 80 | 1 | 2 | 45,43,4,4,4 | NewOrder, Payment, OrderStatus, Delivery, StockLevel |
| `ycsb` | 12 | 135 | 10 | 2 | 50,5,15,10,10,10 | ReadRecord, InsertRecord, ScanRecord, UpdateRecord, DeleteRecord, ReadModifyWriteRecord |
| `smallbank` | 5 | 148 | 1 | 1 | 15,15,15,25,15,15 | Amalgamate, Balance, DepositChecking, SendPayment, TransactSavings, WriteCheck |
| `sibench` | 3 | 135 | 1 | 2 | 50,50 | MinRecord, UpdateRecord |
| `tatp` | 8 | 150 | 1 | 2 | 2,35,10,35,2,14,2 | DeleteCallForwarding, GetAccessData, GetNewDestination, GetSubscriberData, InsertCallForwarding, UpdateLocation, UpdateSubscriberData |
| `twitter` | 3 | 133 | 1 | 2 | 1,1,7,90,1 | GetTweet, GetTweetsFromFollowing, GetFollowers, GetUserTweets, InsertTweet |
| `voter` | 5 | 141 | 1 | 2 | 100 | Vote |
| `wikipedia` | 5 | 151 | 1 | 2 | 1,1,7,90,1 | AddWatchList, RemoveWatchList, UpdatePage, GetPageAnonymous, GetPageAuthenticated |
| `epinions` | 10 | 145 | 1 | 2 | 10,10,10,10,10,10,10,10,20 | GetReviewItemById, GetReviewsByUser, GetAverageRatingByTrustedUser, GetItemAverageRating, GetItemReviewsByTrustedUser, UpdateUserName, UpdateItemTitle, UpdateReviewRating, UpdateTrustRating |
| `seats` | 8 | 140 | 0.02 | 2 | 10,10,35,20,10,15 | DeleteReservation, FindFlights, FindOpenSeats, NewReservation, UpdateCustomer, UpdateReservation |

`build/linux-workloads/mysql-benchbase/<case>/rootfs.cpio` contains the same
shared runtime and staged BenchBase directory for every case; only
`/etc/default/mysql-benchbase` and `/mysql-benchbase/xml/benchbase.xml`
inside the chroot differ.

## Runtime controls

Make variables:

| variable | default | meaning |
|---|---|---|
| `MYSQL_BENCHBASE_WARMUP_SEC` | per-case table | warmup work duration in seconds |
| `MYSQL_BENCHBASE_ROI_SEC` | per-case table | measured work duration in seconds |
| `MYSQL_BENCHBASE_SCALE` | per-case table | BenchBase scalefactor override for all cases |
| `MYSQL_BENCHBASE_PROFILING` / `PROFILING` | `1` | emit `nemu-trap 257` between work phases; `0` omits the begin marker |
| `MYSQL_BENCHBASE_DIST_TGZ` | empty | optional prebuilt `benchbase-mysql.tgz` to skip Maven |
| `MYSQL_BENCHBASE_SEED_TAR` | empty | optional tar.gz of a pre-seeded MariaDB datadir |
| `MYSQL_BENCHBASE_DEFAULT_DTB` | `$(DEFAULT_DTB)` or `xiangshan-fpga-noAIA-mem16g-novec` | target DTB profile |
| `MYSQL_BENCHBASE_DTB_MIN_MEMORY_BYTES` | `17179869184` | minimum DTB memory validation |

Quick NEMU smoke example (small durations, 16 GiB DTB):

```sh
make CROSS_COMPILE=/path/to/riscv64-linux- linux/mysql-benchbase-tpcc \
  MYSQL_BENCHBASE_WARMUP_SEC=1 MYSQL_BENCHBASE_ROI_SEC=2 -j$(nproc)
```

With `MYSQL_BENCHBASE_SEED_TAR=/path/to/seeded_mysql_data.tar.gz`, the archive is
stored at `/mysql-benchbase/seeded_mysql_data.tar.gz` in the chroot, extracted
over `/work/mysql_data` at boot, and both `mariadb-install-db` and the
preparation `--create=true --load=true` process are skipped. The seeded datadir
must correspond to the selected case and scale. The final `nemu-trap 0` is
always emitted; setting `PROFILING=0` only omits the begin marker.

Inside the guest, the generated `/etc/default/mysql-benchbase` records
`MYSQL_BENCHBASE_CASE`, `WARMUP_SEC`, `ROI_SEC`, `SCALE`, `PROFILING`, and
`SEEDED`. `gen_benchbase_xml.py` is the single source of truth for all ten XML
templates and their per-case defaults.
