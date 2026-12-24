# The packager prepends a POSIX shell header and the declared configuration.
set -eu
if [ "${1:-0}" != 257 ]; then
    exec "$MULTIHART_RAW_TRAP" "$@"
fi
case "$MULTIHART_ROI_MODE" in
    broadcast)
        # Hart zero starts the QEMU BBV and checkpoint interval counters.
        cpu=1
        while [ "$cpu" -lt "$WORKLOAD_HARTS" ]; do
            taskset -c "$cpu" "$MULTIHART_RAW_TRAP" 257
            cpu=$((cpu + 1))
        done
        taskset -c 0 "$MULTIHART_RAW_TRAP" 257
        ;;
    barrier)
        deadline=$(($(date +%s) + MULTIHART_ROI_TIMEOUT_SEC))
        wait_for_roi() {
            while [ ! -f "$MULTIHART_STATE/roi-$1" ]; do
                [ ! -f "$MULTIHART_STATE/failed" ] || exit 1
                if [ "$(date +%s)" -ge "$deadline" ]; then
                    echo "MULTIHART_ROI_TIMEOUT cpu=$WORKLOAD_CPU timeout=$MULTIHART_ROI_TIMEOUT_SEC" >&2
                    exit 124
                fi
                sleep 0.05
            done
        }
        # Hart zero emits the last marker, after the other harts are parked.
        if [ "${WORKLOAD_CPU:?}" = 0 ]; then
            cpu=1
            while [ "$cpu" -lt "$WORKLOAD_HARTS" ]; do
                wait_for_roi "$cpu"
                cpu=$((cpu + 1))
            done
        fi
        "$MULTIHART_RAW_TRAP" 257
        : > "$MULTIHART_STATE/roi-$WORKLOAD_CPU"
        cpu=0
        while [ "$cpu" -lt "$WORKLOAD_HARTS" ]; do
            wait_for_roi "$cpu"
            cpu=$((cpu + 1))
        done
        echo "MULTIHART_ROI_ENTER cpu=$WORKLOAD_CPU"
        ;;
esac
