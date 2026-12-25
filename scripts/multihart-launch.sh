#!/bin/sh
# Shared launcher for a single process tree or one process tree per hart.
set -eu
if [ "${1:-}" = --task ]; then
    export WORKLOAD_CPU=$2
    rc=0
    taskset -c "$WORKLOAD_CPU" /bin/sh "$MULTIHART_ENTRY" || rc=$?
    done_file="$MULTIHART_STATE/done-$WORKLOAD_CPU"
    echo "$rc" > "$done_file.tmp"
    mv "$done_file.tmp" "$done_file"
    exit "$rc"
fi
if [ -n "${MULTIHART_ROI_HELPER:-}" ]; then
    mv "$MULTIHART_TRAP_PATH" "$MULTIHART_TRAP_PATH-raw"
    cp "$MULTIHART_ROI_HELPER" "$MULTIHART_TRAP_PATH"
    chmod 755 "$MULTIHART_TRAP_PATH"
fi
mkdir -p /proc /sys
mount -t proc proc /proc 2>/dev/null || true
mount -t sysfs sysfs /sys 2>/dev/null || true
online=$(grep -c '^processor' /proc/cpuinfo)
if [ "$online" -ne "$WORKLOAD_HARTS" ]; then
    echo "MULTIHART_FAILED expected=$WORKLOAD_HARTS online=$online"
    /bin/nemu-trap 1
    exit 1
fi
echo "MULTIHART_START workload=$MULTIHART_NAME harts=$WORKLOAD_HARTS online=$(cat /sys/devices/system/cpu/online)"
status=0
if [ "$MULTIHART_MODE" = shared ]; then
    taskset -c "0-$((WORKLOAD_HARTS - 1))" /bin/sh "$MULTIHART_ENTRY" || status=$?
else
    mkdir -p "$MULTIHART_STATE"
    mount -t tmpfs -o mode=0755 tmpfs "$MULTIHART_STATE"
    pids=
    cleanup() {
        for pid in $pids; do
            kill -TERM "-$pid" 2>/dev/null || true
        done
        for pid in $pids; do
            kill -KILL "-$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        done
    }
    trap cleanup EXIT
    trap 'exit 143' TERM
    trap 'exit 130' INT
    if [ "$MULTIHART_ROI_MODE" = pre-launch ]; then
        cpu=0
        while [ "$cpu" -lt "$WORKLOAD_HARTS" ]; do
            taskset -c "$cpu" /bin/nemu-trap 257
            cpu=$((cpu + 1))
        done
    fi
    cpu=0
    while [ "$cpu" -lt "$WORKLOAD_HARTS" ]; do
        setsid /bin/sh "$0" --task "$cpu" &
        pids="$pids $!"
        cpu=$((cpu + 1))
    done
    deadline=$(($(date +%s) + MULTIHART_ROI_TIMEOUT_SEC))
    while :; do
        done_count=0
        cpu=0
        # PIDs are in hart order. Check liveness before the file so a normal
        # exit between the two checks cannot look like a missing result.
        for pid in $pids; do
            if ! kill -0 "$pid" 2>/dev/null && [ ! -f "$MULTIHART_STATE/done-$cpu" ]; then
                status=1
                wait "$pid" || status=$?
                echo "MULTIHART_TASK_LOST cpu=$cpu pid=$pid status=$status" >&2
                break
            fi
            if [ -f "$MULTIHART_STATE/done-$cpu" ]; then
                rc=$(cat "$MULTIHART_STATE/done-$cpu")
                if [ "$rc" -ne 0 ]; then status=$rc; break; fi
                done_count=$((done_count + 1))
            fi
            cpu=$((cpu + 1))
        done
        [ "$status" -eq 0 ] || break
        if [ "$MULTIHART_ROI_MODE" = barrier ] && [ ! -f "$MULTIHART_STATE/roi-0" ]; then
            if [ "$(date +%s)" -ge "$deadline" ] || [ "$done_count" -eq "$WORKLOAD_HARTS" ]; then
                echo "MULTIHART_ROI_TIMEOUT timeout=$MULTIHART_ROI_TIMEOUT_SEC" >&2
                status=124
                break
            fi
        fi
        [ "$done_count" -lt "$WORKLOAD_HARTS" ] || break
        sleep 0.05
    done
    if [ "$status" -eq 0 ]; then
        for pid in $pids; do wait "$pid" || status=$?; done
    fi
    if [ "$status" -ne 0 ]; then
        echo "$status" > "$MULTIHART_STATE/failed"
        cleanup
    fi
    pids=
    cpu=0
    while [ "$cpu" -lt "$WORKLOAD_HARTS" ]; do
        rc=$(cat "$MULTIHART_STATE/done-$cpu" 2>/dev/null || echo "$status")
        echo "MULTIHART_TASK_DONE cpu=$cpu status=$rc"
        cpu=$((cpu + 1))
    done
fi
echo "MULTIHART_DONE workload=$MULTIHART_NAME harts=$WORKLOAD_HARTS status=$status"
if [ "$MULTIHART_PROFILING" = 1 ]; then
    cpu=0
    while [ "$cpu" -lt "$WORKLOAD_HARTS" ]; do
        taskset -c "$cpu" /bin/nemu-trap 258 || status=1
        cpu=$((cpu + 1))
    done
fi
/bin/nemu-trap "$status"
exit "$status"
