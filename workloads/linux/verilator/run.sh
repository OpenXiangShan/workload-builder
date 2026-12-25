#!/bin/sh
set -eu
[ ! -r /etc/default/workload-policy ] || . /etc/default/workload-policy
. /etc/default/verilator
mkdir -p /run/workload
log="/run/workload/verilator-${WORKLOAD_CPU:-0}.log"
status=0
set --
if [ "${WORKLOAD_SCHEDULING:-0}" = 1 ]; then
    set -- /usr/bin/workload-exec "verilator_${WORKLOAD_CPU:-0}" "${WORKLOAD_CPU:-${WORKLOAD_CPUS:-}}"
fi
"$@" /usr/bin/emu -i /verilator/workload.bin --no-diff \
    "--ram-size=$VERILATOR_RAM_SIZE" -C "$VERILATOR_MAX_CYCLES" >"$log" 2>&1 || status=$?
cat "$log"
echo "VERILATOR_TASK_DONE cpu=${WORKLOAD_CPU:-0} cycles=$VERILATOR_MAX_CYCLES status=$status"
exit "$status"
