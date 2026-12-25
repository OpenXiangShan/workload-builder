# start-stop-daemon execs in the foreground. Drop credentials only after
# workload-exec has set the postmaster's scheduling policy as root.
start_server() {
    mkdir -p /work/pg
    chown postgres:postgres /work/pg
    export PGDATA=/work/pg/data
    pg=/usr/lib/postgresql/17/bin
    "$bb" start-stop-daemon -S -c postgres -x "$pg/initdb" -- \
        --no-sync --locale=C --encoding=UTF8 --auth=trust >/work/init.log 2>&1
    server postgres "$bb" start-stop-daemon -S -c postgres -x "$pg/postgres" -- \
        -h 127.0.0.1 -k /work/pg -c jit=off -c shared_buffers=256MB \
        >/work/server.log 2>&1 &
}
sql() {
    psql -X -v ON_ERROR_STOP=1 -h /work/pg -U postgres -d postgres -c "$1"
}
create_database() {
    sql 'CREATE ROLE admin LOGIN'
    sql 'CREATE DATABASE benchbase OWNER admin'
}
stop_server() {
    kill -TERM "$pid"
}
shutdown_message='database system is shut down'
