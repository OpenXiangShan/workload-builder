#!/bin/sh
set -eu
[ ! -r /etc/default/workload-policy ] || . /etc/default/workload-policy

case_name=${DACAPO_CASE:?DACAPO_CASE is required}
size=${DACAPO_SIZE:-small}
iters=${DACAPO_ITERS:-2}
warmup=${DACAPO_WARMUP_ITERS:-0}
profiling=${DACAPO_PROFILING:-1}
xms=${DACAPO_JVM_XMS:-128m}
xmx=${DACAPO_JVM_XMX:-2048m}
java_home=${DACAPO_JAVA_HOME:?DACAPO_JAVA_HOME is required}
scratch=${DACAPO_SCRATCH:-/tmp/scratch}

case "$profiling" in 0|1) ;; *) echo "[dacapo] invalid profiling flag: $profiling" >&2; exit 2 ;; esac
case "$iters" in ''|*[!0-9]*) echo "[dacapo] invalid iteration count: $iters" >&2; exit 2 ;; esac
[ "$iters" -ge 1 ] || { echo "[dacapo] iteration count must be >= 1" >&2; exit 2; }
[ -n "$xms" ] || { echo "[dacapo] DACAPO_JVM_XMS must not be empty" >&2; exit 2; }
[ -n "$xmx" ] || { echo "[dacapo] DACAPO_JVM_XMX must not be empty" >&2; exit 2; }
case "$warmup" in ''|*[!0-9]*) echo "[dacapo] invalid warmup count: $warmup" >&2; exit 2 ;; esac
if [ "$iters" -le 1 ]; then
    warmup=0
elif [ "$warmup" -ge "$iters" ]; then
    warmup=$((iters - 1))
fi
case "$size" in small|default) ;; *) echo "[dacapo] unsupported size: $size" >&2; exit 2 ;; esac

mkdir -p "$scratch" /tmp/no-native-lib
if [ "$case_name" = kafka ]; then
    rm -f "$scratch/kafka-acks.log"
fi
cd /dacapo

set -- \
    -XX:-UsePerfData \
    "-Xms$xms" "-Xmx$xmx" \
    "-XX:ActiveProcessorCount=${WORKLOAD_CPU_COUNT:-${WORKLOAD_HARTS:-1}}" \
    -XX:+UseSerialGC \
    -XX:TieredStopAtLevel=1 \
    -Djava.net.preferIPv4Stack=true \
    -Xlog:library=info \
    "-Ddacapo.profiling=$profiling" \
    "-Ddacapo.warmup_iters=$warmup" \
    "-Ddacapo.iters=$iters"

case "$case_name" in
    tomcat) ;;
    cassandra)
        set -- "$@" \
            -Djava.security.manager=allow \
            -Dio.netty.transport.noNative=true \
            -Dio.netty.handler.ssl.noOpenSsl=true \
            -Dcom.datastax.shaded.netty.transport.noNative=true \
            -Dcom.datastax.driver.FORCE_NIO=true \
            -Drelocated.shaded.io.netty.transport.noNative=true \
            -Dcassandra.native.epoll.enabled=false \
            -Dcassandra.require_native_file_hints=true \
            -Dcassandra.unsafesystem=true \
            "-Dcassandra.available_processors=${WORKLOAD_CPU_COUNT:-${WORKLOAD_HARTS:-1}}" \
            -Djna.nosys=true -Djna.noclasspath=true \
            -Dorg.xerial.snappy.purejava=true \
            "-Ddacapo.cassandra.scratch=$scratch"
        ;;
    kafka)
        kafka_zk_nio="org.apache.zookeeper.server.NIOServerCnxnFac""tory"
        kafka_zk_key="zookeeper.serverCnxnFac""tory"
        set -- "$@" \
            "-D${kafka_zk_key}=${kafka_zk_nio}" \
            -Dio.netty.transport.noNative=true \
            "-Ddacapo.kafka.evidence=$scratch/kafka-acks.log"
        ;;
    spring)
        case "$size" in
            small) spring_requests=32 ;;
            default) spring_requests=8192 ;;
        esac
        set -- "$@" \
            -Dserver.address=127.0.0.1 \
            -Dserver.port=8080 \
            -Dserver.ssl.enabled=false \
            -Djava.library.path=/tmp/no-native-lib \
            -Dlogging.level.org.apache.coyote=INFO \
            -Dlogging.level.com.zaxxer.hikari=INFO \
            -Dlogging.level.org.apache.catalina.core.StandardService=INFO \
            "-Ddacapo.spring.requests=$spring_requests"
        ;;
    h2) ;;
    h2o)
        set -- "$@" \
            -Dsys.ai.h2o.debug.allowJavaVersions=21 \
            -Dsys.ai.h2o.ext.core.toggle.XGBoost=false \
            -Dcom.github.fommil.netlib.BLAS=com.github.fommil.netlib.F2jBLAS \
            -Dcom.github.fommil.netlib.LAPACK=com.github.fommil.netlib.F2jLAPACK \
            -Dcom.github.fommil.netlib.ARPACK=com.github.fommil.netlib.F2jARPACK \
            -Dorg.xerial.snappy.purejava=true
        ;;
    xalan) ;;
    lusearch) set -- "$@" -Xbatch ;;
    luindex) ;;
    *) echo "[dacapo] unknown case: $case_name" >&2; exit 2 ;;
esac

set -- "$@" -jar dacapo-23.11-MR2-chopin.jar
case "$case_name" in
    tomcat)
        set -- "$@" tomcat -s "$size" -n "$iters" --scratch-directory "$scratch" --preserve --callback XiangShanCallback ;;
    cassandra)
        set -- "$@" cassandra -s "$size" -t "${WORKLOAD_CPU_COUNT:-${WORKLOAD_HARTS:-1}}" -n "$iters" --scratch-directory "$scratch" --preserve --callback XiangShanCallback ;;
    kafka)
        set -- "$@" kafka -s "$size" -n "$iters" --scratch-directory "$scratch/dacapo" --callback XiangShanCallback ;;
    spring)
        set -- "$@" spring -s "$size" -n "$iters" -t "${WORKLOAD_CPU_COUNT:-${WORKLOAD_HARTS:-1}}" -f 120 --scratch-directory "$scratch" --preserve --callback XiangShanCallback ;;
    h2)
        set -- "$@" h2 -s "$size" -t "${WORKLOAD_CPU_COUNT:-${WORKLOAD_HARTS:-1}}" -n "$iters" --scratch-directory "$scratch" --callback XiangShanCallback ;;
    h2o)
        set -- "$@" h2o -s "$size" -n "$iters" -f 120 --scratch-directory "$scratch" --preserve --callback XiangShanCallback ;;
    xalan)
        set -- "$@" xalan -s "$size" -t "${WORKLOAD_CPU_COUNT:-${WORKLOAD_HARTS:-1}}" -n "$iters" --scratch-directory "$scratch" --callback XiangShanCallback ;;
    lusearch)
        set -- "$@" lusearch -s "$size" -t "${WORKLOAD_CPU_COUNT:-${WORKLOAD_HARTS:-1}}" -n "$iters" --scratch-directory "$scratch" --preserve --callback XiangShanCallback ;;
    luindex)
        set -- "$@" luindex -s "$size" -n "$iters" --scratch-directory "$scratch" --callback XiangShanCallback ;;
esac

if [ "${WORKLOAD_SCHEDULING:-0}" = 1 ]; then
    exec /usr/bin/workload-exec dacapo_java "${WORKLOAD_CPUS:-}" "$java_home/bin/java" "$@"
fi
exec "$java_home/bin/java" "$@"
