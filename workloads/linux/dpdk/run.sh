#!/bin/sh

/usr/bin/dpdk-test -l 0 -m 16 --no-pci --no-huge --no-shconf --no-telemetry \
    -- ring_autotest
nemu-trap "$?"
