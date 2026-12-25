#!/bin/sh
# Set policy before exec so application threads inherit it.
set -eu
role=$1
cpus=$2
shift 2
# No files, external commands, logging or RT-priority validation on this path.
if [ -z "$cpus" ] && [ "${WORKLOAD_RT_POLICY:-off}" = off ]; then
    exec "$@"
fi
workload_bb=/usr/bin/busybox
[ -x "$workload_bb" ] || workload_bb=/bin/busybox
. /usr/lib/workload-policy.sh
if [ -n "$cpus" ]; then
    workload_cpu_count "$cpus" >/dev/null || { echo "invalid CPU list: $cpus" >&2; exit 2; }
    "$workload_bb" taskset -pc "$cpus" "$$" >/dev/null
fi
sched_chrt() {
    if [ -x /usr/lib/workload/busybox ]; then
        /usr/lib/workload/busybox chrt "$@"
    else
        "$workload_bb" chrt "$@"
    fi
}
case "${WORKLOAD_RT_POLICY:-off}" in
    off) ;;
    fifo|rr)
        priority=${WORKLOAD_RT_PRIORITY:-50}
        case "$priority" in
            ''|*[!0-9]*) echo "RT priority must be in 1..99" >&2; exit 2 ;;
        esac
        [ "$priority" -ge 1 ] && [ "$priority" -le 99 ] || exit 2
        case "$WORKLOAD_RT_POLICY" in fifo) option=-f ;; rr) option=-r ;; esac
        if [ -w /proc/sys/kernel/sched_rt_runtime_us ]; then
            printf '%s\n' -1 > /proc/sys/kernel/sched_rt_runtime_us
        fi
        sched_chrt "$option" -p "$priority" "$$" >/dev/null
        ;;
    *) echo "RT policy must be off, fifo or rr" >&2; exit 2 ;;
esac
if [ "${WORKLOAD_POLICY_DEBUG:-0}" = 1 ]; then
    {
        echo "WORKLOAD_POLICY role=$role pid=$$ cpus=$cpus policy=${WORKLOAD_RT_POLICY:-off}"
        "$workload_bb" taskset -pc "$$"
        if [ "${WORKLOAD_RT_POLICY:-off}" != off ]; then
            sched_chrt -p "$$"
            if [ -r /proc/sys/kernel/sched_rt_runtime_us ]; then
                echo "sched_rt_runtime_us=$(cat /proc/sys/kernel/sched_rt_runtime_us)"
            fi
        fi
    } >/dev/console
fi
exec "$@"
