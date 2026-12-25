#!/bin/sh
set -eu
[ ! -r /etc/default/workload-policy ] || . /etc/default/workload-policy

PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

if [ -r /etc/default/fleetbench ]; then
    # shellcheck disable=SC1091
    . /etc/default/fleetbench
fi

case_name=${FLEETBENCH_CASE:-proto}
warmup_iters=${FLEETBENCH_WARMUP_ITERS:-}
measure_iters=${FLEETBENCH_MEASURE_ITERS:-}
cold_batches=${FLEETBENCH_COLD_BATCHES:-}
profiling=${PROFILING:-${FLEETBENCH_PROFILING:-1}}

case "$profiling" in
    0|1) ;;
    *)
        echo "[fleetbench] FLEETBENCH_PROFILING/PROFILING must be 0 or 1: $profiling" >&2
        [ "${WORKLOAD_TASK:-0}" = 1 ] || nemu-trap 1
        exit 2
        ;;
esac

fail() {
    echo "[fleetbench] $*" >&2
    [ "${WORKLOAD_TASK:-0}" = 1 ] || nemu-trap 1
    exit 1
}

is_positive_int() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        *) [ "$1" -gt 0 ] ;;
    esac
}

verify_tcmalloc_ok() {
    line="$(grep "^FLEETBENCH_OK case=tcmalloc " "$log")"
    ops=
    allocations=
    bytes=
    for field in $line; do
        case "$field" in
            operations=*) ops=${field#operations=} ;;
            allocations=*) allocations=${field#allocations=} ;;
            bytes=*) bytes=${field#bytes=} ;;
        esac
    done
    is_positive_int "$ops" || fail "tcmalloc reported invalid operations: $ops"
    is_positive_int "$allocations" || fail "tcmalloc reported invalid allocations: $allocations"
    is_positive_int "$bytes" || fail "tcmalloc reported invalid bytes: $bytes"
    if [ "$ops" -ne $((2 * allocations)) ]; then
        fail "tcmalloc reported operations=$ops, expected 2 * allocations=$((2 * allocations))"
    fi
}

mkdir -p /proc /sys /tmp
if [ "${WORKLOAD_TASK:-0}" != 1 ]; then
    mount -t proc proc /proc 2>/dev/null || true
    mount -t sysfs sysfs /sys 2>/dev/null || true
    mount -t tmpfs tmpfs /tmp 2>/dev/null || true
fi
log="/tmp/fleetbench-$case_name.log"
if [ "${WORKLOAD_TASK:-0}" = 1 ]; then
    log="/run/workload/fleetbench-${WORKLOAD_CPU:?}-$case_name.log"
fi

case "$case_name" in
    proto)
        default_warmup=2
        default_measure=29
        ;;
    swissmap)
        default_warmup=1
        default_measure=42
        cold_batches=${cold_batches:-134000}
        ;;
    tcmalloc)
        default_warmup=2
        default_measure=176
        ;;
    stl-cord)
        default_warmup=32
        default_measure=100000
        ;;
    *)
        fail "unknown Fleetbench case: $case_name"
        ;;
esac

warmup_iters=${warmup_iters:-$default_warmup}
measure_iters=${measure_iters:-$default_measure}
is_positive_int "$warmup_iters" || fail "invalid warmup iterations: $warmup_iters"
is_positive_int "$measure_iters" || fail "invalid measurement iterations: $measure_iters"

export FLEETBENCH_PROFILING="$profiling"
echo "[fleetbench] running $case_name warmup=$warmup_iters measure=$measure_iters profiling=$profiling"

set --
if [ "${WORKLOAD_SCHEDULING:-0}" = 1 ]; then
    set -- /usr/bin/workload-exec "fleetbench_${WORKLOAD_CPU:-0}" "${WORKLOAD_CPU:-${WORKLOAD_CPUS:-}}"
fi
set +e
case "$case_name" in
    proto)
        "$@" /fleetbench/bin/fleetbench-proto "$warmup_iters" "$measure_iters" >"$log" 2>&1
        status=$?
        ;;
    swissmap)
        is_positive_int "$cold_batches" || fail "invalid cold batches: $cold_batches"
        "$@" /fleetbench/bin/fleetbench-swissmap "$warmup_iters" "$measure_iters" "$cold_batches" >"$log" 2>&1
        status=$?
        ;;
    tcmalloc)
        "$@" /fleetbench/bin/fleetbench-tcmalloc "$warmup_iters" "$measure_iters" /fleetbench/distributions >"$log" 2>&1
        status=$?
        ;;
    stl-cord)
        "$@" /fleetbench/bin/fleetbench-stl-cord "$warmup_iters" "$measure_iters" >"$log" 2>&1
        status=$?
        ;;
esac
set -e

if [ -s "$log" ]; then
    cat "$log"
fi
if [ "$status" -ne 0 ]; then
    fail "workload $case_name exited with status $status"
fi
if [ ! -s "$log" ]; then
    fail "workload $case_name produced no output"
fi
if ! grep -q "^FLEETBENCH_OK case=$case_name " "$log"; then
    fail "workload $case_name did not report success"
fi
if [ "$case_name" = tcmalloc ]; then
    verify_tcmalloc_ok
fi

echo "[fleetbench] $case_name completed"
[ "${WORKLOAD_TASK:-0}" = 1 ] || nemu-trap 0
