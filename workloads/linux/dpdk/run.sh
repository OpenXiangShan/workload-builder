#!/bin/sh

set --
if [ -r /etc/default/workload-policy ]; then
    . /etc/default/workload-policy
    set -- /usr/bin/workload-exec dpdk "${WORKLOAD_CPU:-${WORKLOAD_CPUS:-}}"
fi
"$@" /usr/bin/dpdk-test -l "${WORKLOAD_CPU:-0}" -m 16 --no-pci --no-huge --no-shconf --no-telemetry \
    -- ring_autotest
status=$?
[ "${WORKLOAD_TASK:-0}" = 1 ] && exit "$status"
nemu-trap "$status"
