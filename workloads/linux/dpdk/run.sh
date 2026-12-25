#!/bin/sh

/usr/bin/dpdk-test -l "${WORKLOAD_CPU:-0}" -m 16 --no-pci --no-huge --no-shconf --no-telemetry \
    -- ring_autotest
status=$?
[ "${WORKLOAD_TASK:-0}" = 1 ] && exit "$status"
nemu-trap "$status"
