#!/bin/sh
set -eu

PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH LC_ALL=C LANG=C TZ=UTC HOME=/root

if [ "${1:-}" = "--inside" ]; then
    shift
    [ ! -r /etc/default/workload-policy ] || . /etc/default/workload-policy
    case_name=${RENAISSANCE_CASE:?}
    profiling=${RENAISSANCE_PROFILING:-1}
    reps=${RENAISSANCE_REPS:?}
    warmup_reps=${RENAISSANCE_WARMUP_REPS:?}
    requests=${RENAISSANCE_REQUESTS:-0}
    configuration=${RENAISSANCE_CONFIGURATION:-test}
    neo4j_long=${RENAISSANCE_NEO4J_LONG_QUERY_THREADS:-1}
    neo4j_short=${RENAISSANCE_NEO4J_SHORT_QUERY_REPEATS:-1}
    neo4j_mutator=${RENAISSANCE_NEO4J_MUTATOR_QUERY_REPEATS:-1}
    jvm_xms=${RENAISSANCE_JVM_XMS:-256m}
    jvm_xmx=${RENAISSANCE_JVM_XMX:-3072m}

    case "$profiling" in
        0|1) ;;
        *) echo "RENAISSANCE_PROFILING must be 0 or 1: $profiling" >&2; exit 2 ;;
    esac
    if [ "$reps" -lt 1 ] || [ "$warmup_reps" -ge "$reps" ]; then
        echo "invalid repetition counts: warmup_reps=$warmup_reps reps=$reps" >&2
        exit 2
    fi

    java=/usr/lib/jvm/java-21-openjdk-riscv64/bin/java
    if [ ! -x "$java" ]; then
        echo "OpenJDK 21 is missing: $java" >&2
        exit 1
    fi
    export JAVA_HOME=/usr/lib/jvm/java-21-openjdk-riscv64
    export SPARK_LOCAL_IP=127.0.0.1
    export HADOOP_USER_NAME=root

    /bin/mkdir -p /work/scratch /work/tmp
    /bin/rm -rf /work/scratch/* /work/tmp/* 2>/dev/null || true
    /bin/rm -f /work/renaissance_result.json
    cd /renaissance

    set -- "$java" -XX:-UsePerfData "-Xms$jvm_xms" "-Xmx$jvm_xmx" \
        "-XX:ActiveProcessorCount=${WORKLOAD_CPU_COUNT:-${WORKLOAD_HARTS:-1}}" -XX:+UseSerialGC -XX:TieredStopAtLevel=1

    case "$case_name" in
        dotty)
            set -- "$@" -Djava.net.preferIPv4Stack=true -Xlog:library=info \
                "-Dxiangshan.renaissance.warmup_reps=$warmup_reps" \
                "-Dxiangshan.renaissance.benchmark=dotty" \
                "-Dxiangshan.renaissance.profiling=$profiling" \
                -jar /renaissance/renaissance-dotty.jar \
                --plugin "/renaissance/plugin.jar!XiangShanPlugin" \
                --scratch-base /work/scratch --json /work/renaissance_result.json \
                -r "$reps" dotty
            ;;
        finagle-http)
            set -- "$@" -Xbatch -XX:CICompilerCount=1 \
                -Djava.net.preferIPv4Stack=true -Djava.io.tmpdir=/work/tmp \
                -Xlog:library=info \
                --add-opens=java.base/java.lang=ALL-UNNAMED \
                --add-opens=java.base/java.lang.invoke=ALL-UNNAMED \
                --add-opens=java.base/java.lang.reflect=ALL-UNNAMED \
                --add-opens=java.base/java.nio=ALL-UNNAMED \
                --add-opens=java.base/sun.nio.ch=ALL-UNNAMED \
                --add-opens=java.base/sun.nio.cs=ALL-UNNAMED \
                --add-opens=java.base/java.util=ALL-UNNAMED \
                --add-opens=java.base/java.util.concurrent=ALL-UNNAMED \
                -Dcom.twitter.finagle.netty4.useNativeEpoll=false \
                -Dio.netty.transport.noNative=true \
                -Dio.netty.handler.ssl.noOpenSsl=true \
                -Dorg.xerial.snappy.disable.bundled.libs=true \
                "-Dcom.twitter.finagle.netty4.numWorkers=${WORKLOAD_CPU_COUNT:-${WORKLOAD_HARTS:-1}}" \
                -Dio.netty.machineId=02:00:00:00:00:01 -Dio.netty.processId=1 \
                "-Dxiangshan.renaissance.warmup_reps=$warmup_reps" \
                "-Dxiangshan.renaissance.benchmark=finagle-http" \
                "-Dxiangshan.renaissance.profiling=$profiling" \
                -showversion -jar /renaissance/renaissance-finagle-http.jar \
                --plugin "/renaissance/plugin.jar!XiangShanPlugin" \
                --scratch-base /work/scratch --json /work/renaissance_result.json \
                --override "client_count=${WORKLOAD_CPU_COUNT:-${WORKLOAD_HARTS:-1}}" --override "request_count=$requests" \
                -r "$reps" finagle-http
            ;;
        finagle-chirper)
            set -- "$@" -Xbatch -XX:CICompilerCount=1 \
                -Djava.net.preferIPv4Stack=true -Djava.io.tmpdir=/work/tmp \
                -Xlog:library=info \
                --add-opens=java.base/java.lang=ALL-UNNAMED \
                --add-opens=java.base/java.lang.invoke=ALL-UNNAMED \
                --add-opens=java.base/java.lang.reflect=ALL-UNNAMED \
                --add-opens=java.base/java.nio=ALL-UNNAMED \
                --add-opens=java.base/sun.nio.ch=ALL-UNNAMED \
                --add-opens=java.base/sun.nio.cs=ALL-UNNAMED \
                --add-opens=java.base/java.util=ALL-UNNAMED \
                --add-opens=java.base/java.util.concurrent=ALL-UNNAMED \
                -Dcom.twitter.finagle.netty4.useNativeEpoll=false \
                -Dio.netty.transport.noNative=true \
                -Dio.netty.handler.ssl.noOpenSsl=true \
                -Dorg.xerial.snappy.disable.bundled.libs=true \
                -Dio.netty.machineId=02:00:00:00:00:01 -Dio.netty.processId=1 \
                "-Dxiangshan.renaissance.warmup_reps=$warmup_reps" \
                "-Dxiangshan.renaissance.benchmark=finagle-chirper" \
                "-Dxiangshan.renaissance.profiling=$profiling" \
                -showversion -jar /renaissance/renaissance-finagle-chirper.jar \
                --plugin "/renaissance/plugin.jar!XiangShanPlugin" \
                --scratch-base /work/scratch --json /work/renaissance_result.json \
                --override "request_count=$requests" \
                -r "$reps" finagle-chirper
            ;;
        neo4j-analytics)
            set -- "$@" -Xbatch -XX:CICompilerCount=1 \
                -Djava.net.preferIPv4Stack=true -Djava.io.tmpdir=/work/tmp \
                -Xlog:library=info \
                --add-opens=java.base/java.lang=ALL-UNNAMED \
                --add-opens=java.base/java.lang.invoke=ALL-UNNAMED \
                --add-opens=java.base/java.lang.reflect=ALL-UNNAMED \
                --add-opens=java.base/java.io=ALL-UNNAMED \
                --add-opens=java.base/java.net=ALL-UNNAMED \
                --add-opens=java.base/java.nio=ALL-UNNAMED \
                --add-opens=java.base/java.util=ALL-UNNAMED \
                --add-opens=java.base/java.util.concurrent=ALL-UNNAMED \
                --add-opens=java.base/sun.nio.ch=ALL-UNNAMED \
                --add-opens=java.base/sun.nio.cs=ALL-UNNAMED \
                -Dorg.neo4j.internal.nativeimpl.NativeAccessProvider.disableNativeAccess=true \
                -Djna.nosys=true -Djna.nounpack=true \
                -Djna.boot.library.path=/usr/lib/neo4j-jna \
                -Dio.netty.transport.noNative=true \
                -Dorg.xerial.snappy.disable.bundled.libs=true \
                "-Dxiangshan.renaissance.warmup_reps=$warmup_reps" \
                "-Dxiangshan.renaissance.benchmark=neo4j-analytics" \
                "-Dxiangshan.renaissance.profiling=$profiling" \
                -jar /renaissance/neo4j/single/neo4j-analytics.jar \
                --plugin "/renaissance/plugin.jar!XiangShanPlugin" \
                --scratch-base /work/scratch --json /work/renaissance_result.json \
                -r "$reps" -o long_query_threads="$neo4j_long" \
                -o short_query_repeats="$neo4j_short" \
                -o mutator_query_repeats="$neo4j_mutator" neo4j-analytics
            ;;
        movie-lens)
            set -- "$@" -Xbatch -XX:CICompilerCount=1 \
                -Djava.net.preferIPv4Stack=true -Djava.io.tmpdir=/work/tmp \
                -Xlog:library=info \
                --add-opens=java.base/java.lang=ALL-UNNAMED \
                --add-opens=java.base/java.lang.invoke=ALL-UNNAMED \
                --add-opens=java.base/java.lang.reflect=ALL-UNNAMED \
                --add-opens=java.base/java.io=ALL-UNNAMED \
                --add-opens=java.base/java.net=ALL-UNNAMED \
                --add-opens=java.base/java.nio=ALL-UNNAMED \
                --add-opens=java.base/java.util=ALL-UNNAMED \
                --add-opens=java.base/java.util.concurrent=ALL-UNNAMED \
                --add-opens=java.base/java.util.concurrent.atomic=ALL-UNNAMED \
                --add-opens=java.base/sun.nio.ch=ALL-UNNAMED \
                --add-opens=java.base/sun.nio.cs=ALL-UNNAMED \
                --add-opens=java.base/sun.security.action=ALL-UNNAMED \
                --add-opens=java.base/sun.util.calendar=ALL-UNNAMED \
                --add-opens=java.security.jgss/sun.security.krb5=ALL-UNNAMED \
                -Dspark.ui.enabled=false \
                -Dspark.shuffle.io.preferDirectBufs=false \
                -Dspark.shuffle.compress=true -Dspark.io.compression.codec=lzf \
                -Dspark.hadoop.io.native.lib.available=false \
                -Dspark.hadoop.io.native.lib=false \
                -Dspark.shuffle.io.enableEpoll=false \
                -Dio.netty.transport.noNative=true \
                -Dio.netty.machineId=02:00:00:00:00:01 -Dio.netty.processId=1 \
                -Dorg.xerial.snappy.disable.bundled.libs=true \
                "-Dxiangshan.renaissance.warmup_reps=$warmup_reps" \
                "-Dxiangshan.renaissance.benchmark=movie-lens" \
                "-Dxiangshan.renaissance.profiling=$profiling" \
                -jar /renaissance/renaissance-movie-lens.jar \
                --plugin "/renaissance/plugin.jar!XiangShanPlugin" \
                --scratch-base /work/scratch --json /work/renaissance_result.json \
                --configuration "$configuration" -r "$reps" movie-lens
            ;;
        *)
            echo "unknown Renaissance case: $case_name" >&2
            exit 2
            ;;
    esac

    java_log=/work/renaissance_java.log
    java_rc=/work/renaissance_java.rc
    /bin/rm -f "$java_log" "$java_rc"
    rc=0
    if [ "${WORKLOAD_SCHEDULING:-0}" = 1 ]; then
        set -- /usr/bin/workload-exec renaissance_java "${WORKLOAD_CPUS:-}" "$@"
    fi
    { "$@" || rc=$?; echo "$rc" > "$java_rc"; } 2>&1 | /bin/tee "$java_log"
    rc=$(/bin/cat "$java_rc" 2>/dev/null || echo 1)
    if [ "$rc" -ne 0 ]; then
        echo "RENAISSANCE_BENCHMARK_FAILED case=$case_name rc=$rc" >&2
        exit "$rc"
    fi
    if [ ! -s /work/renaissance_result.json ]; then
        echo "RENAISSANCE_RESULT_MISSING case=$case_name" >&2
        exit 1
    fi
    /usr/bin/busybox awk \
        -v case_name="$case_name" \
        -v jdk_lib="/usr/lib/jvm/java-21-openjdk-riscv64/lib/" \
        -v jna_path="/usr/lib/neo4j-jna/libjnidispatch.so" \
        -f /renaissance/verify-jvm-log.awk "$java_log" || {
        echo "RENAISSANCE_JNI_LOG_INVALID case=$case_name" >&2
        exit 1
    }
    /usr/bin/busybox awk \
        -v target="$case_name" \
        -v warmups="$warmup_reps" \
        -v repetitions="$reps" \
        -v requests="$requests" \
        -v short_repeats="$neo4j_short" \
        -v mutator_repeats="$neo4j_mutator" \
        -f /renaissance/verify-result.awk /work/renaissance_result.json || {
        echo "RENAISSANCE_RESULT_INVALID case=$case_name" >&2
        exit 1
    }
    exit 0
fi

[ -r /etc/default/renaissance ] || {
    echo "missing /etc/default/renaissance" >&2
    exit 1
}
. /etc/default/renaissance

case_name=${RENAISSANCE_CASE:?}
profiling=${RENAISSANCE_PROFILING:-1}
reps=${RENAISSANCE_REPS:?}
warmup_reps=${RENAISSANCE_WARMUP_REPS:?}
requests=${RENAISSANCE_REQUESTS:-0}
configuration=${RENAISSANCE_CONFIGURATION:-test}
neo4j_long=${RENAISSANCE_NEO4J_LONG_QUERY_THREADS:-1}
neo4j_short=${RENAISSANCE_NEO4J_SHORT_QUERY_REPEATS:-1}
neo4j_mutator=${RENAISSANCE_NEO4J_MUTATOR_QUERY_REPEATS:-1}
jvm_xms=${RENAISSANCE_JVM_XMS:-256m}
jvm_xmx=${RENAISSANCE_JVM_XMX:-3072m}

bb=/bin/busybox
debian_root=/opt/debian
trap_bin="$debian_root/usr/bin/nemu-trap"

fail() {
    echo "RENAISSANCE_WORKLOAD_FAILED: $*" >&2
    if [ "${WORKLOAD_TASK:-0}" != 1 ] && [ -x "$trap_bin" ]; then
        exec "$trap_bin" 1
    fi
    exit 1
}

[ -x "$bb" ] || fail "busybox is missing"
[ -x "$trap_bin" ] || fail "nemu-trap is missing"

case "$profiling" in
    0|1) ;;
    *) fail "RENAISSANCE_PROFILING must be 0 or 1: $profiling" ;;
esac

"$bb" mkdir -p /proc /sys /dev /tmp
"$bb" mount -t proc proc /proc 2>/dev/null || true
"$bb" mount -t sysfs sysfs /sys 2>/dev/null || true
"$bb" mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
"$bb" mount -t tmpfs -o size=256m,mode=1777 tmpfs /tmp 2>/dev/null || true

for directory in proc sys dev tmp; do
    "$bb" mkdir -p "$debian_root/$directory"
done
mount_into_chroot() {
    source=$1
    destination=$2
    filesystem=$3
    "$bb" mount --bind "$source" "$destination" 2>/dev/null ||
        "$bb" mount -t "$filesystem" "$filesystem" "$destination" 2>/dev/null || true
}
mount_into_chroot /proc "$debian_root/proc" proc
mount_into_chroot /sys "$debian_root/sys" sysfs
mount_into_chroot /dev "$debian_root/dev" devtmpfs
"$bb" mount -t tmpfs -o size=512m,mode=1777 tmpfs "$debian_root/tmp" 2>/dev/null || true
[ -e "$debian_root/proc/self" ] || fail "cannot mount /proc for the chroot"
[ -e "$debian_root/dev/null" ] || fail "cannot mount /dev for the chroot"

"$bb" hostname localhost 2>/dev/null || true
"$bb" ip link set lo up || fail "cannot bring up loopback interface"
"$bb" ip addr replace 127.0.0.1/8 dev lo || fail "cannot assign 127.0.0.1 to lo"
"$bb" ip addr show dev lo | "$bb" grep -q 'inet 127\.0\.0\.1/' ||
    fail "loopback address 127.0.0.1 is missing"

case "$case_name" in
    dotty) work_size=4g ;;
    *) work_size=6g ;;
esac
"$bb" mkdir -p "$debian_root/work"
"$bb" mount -t tmpfs -o "size=$work_size,mode=0755" tmpfs "$debian_root/work" ||
    fail "cannot mount /work tmpfs ($work_size)"
"$bb" mkdir -p "$debian_root/work/scratch" "$debian_root/work/tmp"
"$bb" rm -f "$debian_root/work/renaissance_result.json" \
    "$debian_root/work/renaissance_java.log" "$debian_root/work/renaissance_java.rc"

export RENAISSANCE_CASE="$case_name"
export RENAISSANCE_PROFILING="$profiling"
export RENAISSANCE_REPS="$reps"
export RENAISSANCE_WARMUP_REPS="$warmup_reps"
export RENAISSANCE_REQUESTS="$requests"
export RENAISSANCE_CONFIGURATION="$configuration"
export RENAISSANCE_NEO4J_LONG_QUERY_THREADS="$neo4j_long"
export RENAISSANCE_NEO4J_SHORT_QUERY_REPEATS="$neo4j_short"
export RENAISSANCE_NEO4J_MUTATOR_QUERY_REPEATS="$neo4j_mutator"
export RENAISSANCE_JVM_XMS="$jvm_xms"
export RENAISSANCE_JVM_XMX="$jvm_xmx"

rc=0
"$bb" chroot "$debian_root" /bin/sh /renaissance/run.sh --inside || rc=$?
if [ "$rc" -ne 0 ]; then
    fail "benchmark exited with status $rc"
fi
if [ ! -s "$debian_root/work/renaissance_result.json" ]; then
    fail "benchmark result JSON is missing"
fi
echo "[renaissance] $case_name completed successfully"
[ "${WORKLOAD_TASK:-0}" = 1 ] && exit 0
exec "$trap_bin" 0
