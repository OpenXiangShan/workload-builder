#!/bin/sh
set -eu
export LC_ALL=C TZ=UTC HOME=/work TMPDIR=/work/tmp
export PATH=/usr/lib/postgresql/17/bin:/usr/sbin:/usr/bin:/sbin:/bin
bb=/usr/bin/busybox
pid=
finish() {
    rc=$?
    trap - EXIT
    if [ "$rc" != 0 ]; then
        echo "DB_FAILED rc=$rc" >&2
        for log in /work/*.log; do
            [ -f "$log" ] || continue
            echo "----- $log -----"
            "$bb" tail -60 "$log"
        done
        if [ -n "$pid" ]; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" || true
        fi
    fi
    [ "${WORKLOAD_TASK:-0}" = 1 ] && exit "$rc"
    exec /usr/bin/nemu-trap "$rc"
}
trap finish EXIT
. /etc/default/db
[ ! -f /etc/default/workload-policy ] || . /etc/default/workload-policy
[ ! -f /etc/default/db-scheduling ] || . /etc/default/db-scheduling
clients=${DB_CLIENT_COUNT:-${WORKLOAD_CPU_COUNT:-${WORKLOAD_HARTS:-1}}}
echo "DB_START case=$name clients=$clients warmup=$warmup roi=$roi"
"$bb" ip link set lo up
"$bb" ip addr replace 127.0.0.1/8 dev lo
mkdir -p /work/tmp /work/results

# Keep the shell out of the server process tree so wait observes the real exit.
server() {
    role=$1
    shift
    if [ "${WORKLOAD_SCHEDULING:-0}" = 1 ]; then
        set -- /usr/bin/workload-exec "$role" "${DB_SERVER_CPUS:-${WORKLOAD_CPUS:-}}" "$@"
    fi
    exec "$@"
}

client() {
    if [ "${WORKLOAD_SCHEDULING:-0}" = 1 ]; then
        set -- /usr/bin/workload-exec "$driver" "${DB_CLIENT_CPUS:-${WORKLOAD_CPUS:-}}" "$@"
    fi
    "$@"
}

. "/db/$engine.sh"
start_server
pid=$!
for attempt in $("$bb" seq 1 240); do
    if sql 'SELECT 1' >/work/probe.log 2>&1; then break; fi
    kill -0 "$pid"
    "$bb" sleep 0.5
done
sql 'SELECT 1' >/work/probe.log 2>&1
create_database
echo "DB_READY engine=$engine pid=$pid"
. "/db/$driver.sh"
if [ "$profiling" = 1 ]; then
    echo "DB_ROI_DONE case=$name"
    exit 0
fi
stop_server
wait "$pid"
pid=
grep -Fq "$shutdown_message" /work/server.log
echo "DB_SHUTDOWN_OK case=$name"
