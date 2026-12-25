#!/bin/sh
# Sample the live processes after exec, including forked PostgreSQL backends.
set -eu
servers=0
clients=0
for proc in /proc/[0-9]*; do
    read -r comm < "$proc/comm" || continue
    case "$comm" in
        postgres|mariadbd) servers=$((servers + 1)) ;;
        java|sysbench) clients=$((clients + 1)) ;;
        *) continue ;;
    esac
    # Field numbers below exclude the PID and parenthesized comm in stat.
    /usr/bin/busybox awk -v name="$comm" -v pid="${proc##*/}" '
        /^Cpus_allowed_list:/ { cpus=$2 }
        /^Uid:/ { uid=$2 }
        /^[0-9]+ \(/ {
            sub(/^.*\) /, "")
            policy=($39==1 ? "SCHED_FIFO" : ($39==2 ? "SCHED_RR" : $39))
            print "DB_POLICY name=" name " pid=" pid " uid=" uid " cpus=" cpus \
                " cpu=" $37 " policy=" policy " priority=" $38
        }' "$proc/status" "$proc/stat"
    if [ "$comm" = postgres ]; then
        printf 'PG_PROCESS pid=%s ' "${proc##*/}"
        /usr/bin/busybox tr '\000' ' ' < "$proc/cmdline"
        echo
    fi
done
if [ -r /proc/sys/kernel/sched_rt_runtime_us ]; then
    echo "DB_RT_RUNTIME sched_rt_runtime_us=$(cat /proc/sys/kernel/sched_rt_runtime_us)"
fi
[ "$clients" -gt 0 ] && [ "$servers" -gt 0 ]
