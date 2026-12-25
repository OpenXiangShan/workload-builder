#!/bin/sh
set -eu

[ ! -r /etc/default/dacapo ] || . /etc/default/dacapo

case_name=${DACAPO_CASE:?DACAPO_CASE is required}
size=${DACAPO_SIZE:-small}
iters=${DACAPO_ITERS:-2}
warmup=${DACAPO_WARMUP_ITERS:-0}
profiling=${DACAPO_PROFILING:-1}
xms=${DACAPO_JVM_XMS:-128m}
xmx=${DACAPO_JVM_XMX:-2048m}

case "$case_name" in
    tomcat|cassandra|kafka|spring|h2|h2o|xalan|lusearch|luindex) ;;
    *) echo "[dacapo] unknown case: $case_name" >&2; exit 2 ;;
esac
case "$size" in
    small|default) ;;
    *) echo "[dacapo] unsupported DACAPO_SIZE: $size" >&2; exit 2 ;;
esac
case "$profiling" in
    0|1) ;;
    *) echo "[dacapo] DACAPO_PROFILING/PROFILING must be 0 or 1: $profiling" >&2; exit 2 ;;
esac
[ -n "$xms" ] || { echo "[dacapo] DACAPO_JVM_XMS must not be empty" >&2; exit 2; }
[ -n "$xmx" ] || { echo "[dacapo] DACAPO_JVM_XMX must not be empty" >&2; exit 2; }
case "$iters" in
    ''|*[!0-9]*) echo "[dacapo] invalid DACAPO_ITERS: $iters" >&2; exit 2 ;;
esac
[ "$iters" -ge 1 ] || { echo "[dacapo] DACAPO_ITERS must be >= 1" >&2; exit 2; }
case "$warmup" in
    ''|*[!0-9]*) echo "[dacapo] invalid DACAPO_WARMUP_ITERS: $warmup" >&2; exit 2 ;;
esac
if [ "$iters" -le 1 ]; then
    warmup=0
elif [ "$warmup" -ge "$iters" ]; then
    warmup=$((iters - 1))
fi

export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export HOME=/root LANG=C LC_ALL=C TZ=UTC

mkdir -p /proc /sys /dev /tmp /opt/debian/proc /opt/debian/sys /opt/debian/dev /opt/debian/tmp
mount -t proc proc /proc 2>/dev/null || true
mount -t sysfs sysfs /sys 2>/dev/null || true
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
mount -t proc proc /opt/debian/proc 2>/dev/null || true
mount -t sysfs sysfs /opt/debian/sys 2>/dev/null || true
mount -t devtmpfs devtmpfs /opt/debian/dev 2>/dev/null || mount -o bind /dev /opt/debian/dev 2>/dev/null || true
mount -t tmpfs -o size=512m,mode=1777 tmpfs /tmp 2>/dev/null || true
mount -t tmpfs -o size=8g,mode=1777 tmpfs /opt/debian/tmp 2>/dev/null || true
mkdir -p /opt/debian/tmp/scratch /opt/debian/tmp/no-native-lib
chmod 1777 /opt/debian/tmp
if [ ! -e /opt/debian/dev/null ]; then
    echo "[dacapo] could not prepare /dev inside the chroot" >&2
    [ "${WORKLOAD_TASK:-0}" = 1 ] || /bin/nemu-trap 1
    exit 1
fi

ip link set lo up 2>/dev/null || true
ip addr replace 127.0.0.1/8 dev lo 2>/dev/null || ip addr add 127.0.0.1/8 dev lo 2>/dev/null || true
if ! ip addr show dev lo | grep -q '127\.0\.0\.1'; then
    echo "[dacapo] loopback 127.0.0.1 configuration failed" >&2
    [ "${WORKLOAD_TASK:-0}" = 1 ] || /bin/nemu-trap 1
    exit 1
fi

java_home=$(cat /opt/debian/etc/dacapo-java-home)
if [ -z "$java_home" ] || [ ! -x "/opt/debian$java_home/bin/java" ]; then
    echo "[dacapo] Java runtime not found: /opt/debian$java_home/bin/java" >&2
    [ "${WORKLOAD_TASK:-0}" = 1 ] || /bin/nemu-trap 1
    exit 1
fi

if [ "$case_name" = cassandra ]; then
    date -u -s @1796500000 2>/dev/null || true
fi

log=/tmp/dacapo.log
scratch_root=/opt/debian/tmp/scratch
rm -f "$log"
rc=0
LD_LIBRARY_PATH="$java_home/lib:$java_home/lib/server:/usr/lib/riscv64-linux-gnu" \
DACAPO_CASE="$case_name" \
DACAPO_SIZE="$size" \
DACAPO_ITERS="$iters" \
DACAPO_WARMUP_ITERS="$warmup" \
DACAPO_PROFILING="$profiling" \
DACAPO_JVM_XMS="$xms" \
DACAPO_JVM_XMX="$xmx" \
DACAPO_JAVA_HOME="$java_home" \
DACAPO_SCRATCH=/tmp/scratch \
chroot /opt/debian /bin/sh /dacapo/run-jvm.sh >"$log" 2>&1 || rc=$?
cat "$log"

validate_loaded_libraries() {
    awk -v prefix="$java_home/lib/" '
        {
            line = $0
            sub(/\r$/, "", line)
            idx = index(line, "Loaded library ")
            if (idx == 0) next
            path = substr(line, idx + length("Loaded library "))
            comma = index(path, ",")
            if (comma > 0) path = substr(path, 1, comma - 1)
            gsub(/^[ \t]+/, "", path)
            gsub(/[ \t]+$/, "", path)
            count++
            if (substr(path, 1, length(prefix)) != prefix) bad = 1
        }
        END { if (count == 0 || bad) exit 1 }
    ' "$log"
}

validate_cassandra() {
    if grep -Eq '^ERROR \[|UnsatisfiedLinkError|NoClassDefFoundError|Exception in thread|OutOfMemoryError|cassandra FAILED' "$log"; then
        return 1
    fi
    grep -Fxq 'DACAPO_CASSANDRA_SERVER_STOPPED' "$log" || return 1
    case "$size" in
        small) expected_ops=2000; expected_load=100 ;;
        default) expected_ops=200000; expected_load=10000 ;;
        *) return 1 ;;
    esac
    set --
    i=1
    while [ "$i" -le "$((2 * iters))" ]; do
        csv="$scratch_root/ycsb-$i.csv"
        [ -f "$csv" ] || return 1
        set -- "$@" "$csv"
        i=$((i + 1))
    done
    awk -v rounds="$iters" -v expected_load="$expected_load" -v expected_run="$expected_ops" -F ", " '
        FNR == 1 { file++ }
        /^\[OVERALL\], RunTime\(ms\), / { if ($3 <= 0) bad = 1 }
        /, Return=OK, / {
            if (file % 2 == 0) run_ok[file] += $3
            else insert_ok[file] += $3
        }
        /, Return=/ && $0 !~ /, Return=OK,/ { failures += $3 }
        END {
            if (file != 2 * rounds) bad = 1
            for (i = 1; i <= file; i += 2) {
                if (insert_ok[i] != expected_load) bad = 1
                if (run_ok[i + 1] != expected_run) bad = 1
            }
            if (bad || failures != 0) exit 1
        }' "$@"
}

validate_h2o() {
    if grep -Fq 'DACAPO_H2O_SHUTDOWN_FAILED' "$log"; then
        return 1
    fi
    [ "$(grep -Fxc 'DACAPO_H2O_SERVICE_CLOSED' "$log" || true)" -eq 1 ]
}

validate_kafka() {
    if grep -Eiq 'KAFKA_WORKLOAD_FAILED|createWorker failed|Unable to parse the supplied task spec|Exception in thread|NoClassDefFoundError|OutOfMemoryError' "$log"; then
        return 1
    fi
    case "$size" in
        small) expected=10000 ;;
        default) expected=1000000 ;;
        *) return 1 ;;
    esac
    trogdor_count=$(grep -Fxc 'Trogdor is running the workload....' "$log" || true)
    [ "$trogdor_count" -eq "$iters" ] || return 1
    awk -v rounds="$iters" -v expected="$expected" '
        /^Starting [0-9]+ requests\.\.\.$/ {
            starts++
            if ($2 != expected) bad = 1
        }
        /^===== DaCapo processed [0-9]+ requests in [0-9]+ msec, [0-9]+ requests per second =====$/ {
            processed++
            if ($4 != expected || $7 <= 0) bad = 1
        }
        END { if (starts != rounds || processed != rounds || bad) exit 1 }
    ' "$log" || return 1
    evidence="$scratch_root/kafka-acks.log"
    [ -f "$evidence" ] || return 1
    awk -v rounds="$iters" -v expected="$expected" '
        /^KAFKA_ACKS sent=[0-9]+ ok=[0-9]+ failed=[0-9]+$/ {
            count++
            split($2, s, "=")
            split($3, o, "=")
            split($4, f, "=")
            if (s[2] != expected || o[2] != expected || f[2] != 0) bad = 1
        }
        END { if (count != rounds || bad) exit 1 }
    ' "$evidence" || return 1
}

validate_spring() {
    if grep -Eiq 'Unexpected response|Unexpected digest|IOException:|Exception in thread|Could not complete|Failed validation' "$log"; then
        return 1
    fi
    grep -Fq 'Shutdown completed' "$log" || return 1
    [ -r /proc/net/tcp ] || return 1
    if ! awk '$2 ~ /:1F90$/ && $4 == "0A" { bad = 1 } END { if (bad) exit 1 }' /proc/net/tcp; then
        return 1
    fi
    return 0
}

failed=0
[ "$rc" -eq 0 ] || failed=1
if ! grep -Eq "^===== DaCapo 23\.11-MR2-chopin ${case_name} PASSED in [0-9]+ msec =====$" "$log"; then
    failed=1
fi
if ! validate_loaded_libraries; then
    failed=1
fi
if grep -Eiq "(UnsatisfiedLinkError|Failed to load native library|Failed to load (a |the )?(native )?library|Can't load library|cannot open shared object|wrong ELF class|OutOfMemoryError|NoClassDefFoundError|Exception in thread|a fatal error has been detected|DaCapo 23\.11-MR2-chopin ${case_name} FAILED)" "$log"; then
    failed=1
fi
case "$case_name" in
    cassandra) validate_cassandra || failed=1 ;;
    h2o) validate_h2o || failed=1 ;;
    kafka) validate_kafka || failed=1 ;;
    spring) validate_spring || failed=1 ;;
esac

if [ "$failed" -ne 0 ]; then
    echo "[dacapo] ${case_name} run failed (rc=$rc)"
    [ "${WORKLOAD_TASK:-0}" = 1 ] || /bin/nemu-trap 1
    exit 1
fi
echo "[dacapo] ${case_name} PASSED"
[ "${WORKLOAD_TASK:-0}" = 1 ] || /bin/nemu-trap 0
exit 0
