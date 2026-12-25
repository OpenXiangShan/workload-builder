#!/bin/sh
set -eu
. /etc/default/db
if [ "$driver" = benchbase ] && [ -x /db/check-policy.sh ]; then
    /db/check-policy.sh >/dev/console
fi
if [ "$profiling" = 1 ]; then
    echo "DB_ROI case=$name trap=257" >/dev/console
    /usr/bin/nemu-trap 257
fi
