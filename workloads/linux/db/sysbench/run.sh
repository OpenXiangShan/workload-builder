sysbench_oltp() {
    case "$engine" in
        pg) set -- --db-driver=pgsql --pgsql-host=127.0.0.1 --pgsql-db=benchbase \
                --pgsql-user=admin --pgsql-password=password "$@" ;;
        mysql) set -- --db-driver=mysql --mysql-host=127.0.0.1 --mysql-db=benchbase \
                --mysql-user=admin --mysql-password=password "$@" ;;
    esac
    client /usr/bin/sysbench /usr/share/sysbench/oltp_read_write.lua \
        --tables="$tables" --table-size="$rows" --threads=1 "$@"
}

# Give each client its own LuaJIT process. Concurrent initialization of Lua
# states in a single RV64 sysbench process can fail before the first query.
run_clients() {
    phase=$1
    seconds=$2
    pids=
    i=1
    while [ "$i" -le "$clients" ]; do
        sysbench_oltp --time="$seconds" --rand-seed="$i" run >"/work/$phase-$i.log" 2>&1 &
        pids="$pids $!"
        i=$((i + 1))
    done
    if [ "$phase" = ROI ] && [ -x /db/check-policy.sh ]; then
        # The profiling plugin can delay connections. Wait for the live
        # workers (and their postmaster children) before sampling procfs.
        pattern='^/usr/bin/sysbench'
        [ "$engine" != pg ] || pattern='^postgres: admin benchbase '
        for attempt in $("$bb" seq 1 100); do
            count=$(grep -als "$pattern" /proc/[0-9]*/cmdline | wc -l)
            [ "$count" -lt "$clients" ] || break
            "$bb" sleep 0.05
        done
        [ "$count" -eq "$clients" ] || return 1
        /db/check-policy.sh
    fi
    status=0
    for worker in $pids; do
        wait "$worker" || status=1
    done
    [ "$status" = 0 ] || return 1
    "$bb" awk -v phase="$phase" -v clients="$clients" '
        $1 == "transactions:" && $2 ~ /^[1-9][0-9]*$/ { tx += $2; t[FILENAME]++ }
        $1 == "queries:" && $2 ~ /^[1-9][0-9]*$/ { queries += $2; q[FILENAME]++ }
        END {
            for (file in t) if (t[file] == 1 && q[file] == 1) valid++
            if (valid != clients) exit 1
            print "SYSBENCH_" phase "_OK transactions=" tx " queries=" queries
        }' /work/"$phase"-*.log
}

sysbench_oltp --rand-seed=1 prepare >/work/prepare.log 2>&1
echo "SYSBENCH_PREPARED tables=$tables rows=$rows"
run_clients WARMUP "$warmup"
/db/begin-roi.sh
run_clients ROI "$roi"
