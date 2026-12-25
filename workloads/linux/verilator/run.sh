#!/bin/sh
set -eu
. /etc/default/verilator
log="/run/workload/verilator-${WORKLOAD_CPU:-0}.log"
status=0
/usr/bin/emu -i /verilator/workload.bin --no-diff \
    "--ram-size=$VERILATOR_RAM_SIZE" -C "$VERILATOR_MAX_CYCLES" >"$log" 2>&1 || status=$?
cat "$log"
echo "VERILATOR_TASK_DONE cpu=${WORKLOAD_CPU:-0} cycles=$VERILATOR_MAX_CYCLES status=$status"
exit "$status"
