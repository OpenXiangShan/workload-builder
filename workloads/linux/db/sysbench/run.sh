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
# Run each worker continuously across warmup + ROI so begin-roi.sh fires while
# all clients are already connected and executing steady-state OLTP queries.
sysbench_oltp --rand-seed=1 prepare >/work/prepare.log 2>&1
echo "SYSBENCH_PREPARED tables=$tables rows=$rows"

start_ts=$("$bb" date +%s)
total=$((warmup + roi))
pids=
i=1
while [ "$i" -le "$clients" ]; do
    sysbench_oltp --time="$total" --rand-seed="$i" run >"/work/roi-$i.log" 2>&1 &
    pids="$pids $!"
    i=$((i + 1))
done

# Wait for live workers (and PostgreSQL backends) and verify policy before ROI.
pattern='^/usr/bin/sysbench'
[ "$engine" != pg ] || pattern='^postgres: admin benchbase '
count=0
for attempt in $("$bb" seq 1 100); do
    count=$(grep -als "$pattern" /proc/[0-9]*/cmdline | wc -l)
    [ "$count" -lt "$clients" ] || break
    "$bb" sleep 0.05
done
[ "$count" -eq "$clients" ] || exit 1
if [ -x /db/check-policy.sh ]; then
    /db/check-policy.sh
fi

now_ts=$("$bb" date +%s)
rem=$((warmup - (now_ts - start_ts)))
if [ "$rem" -gt 0 ]; then
    "$bb" sleep "$rem"
fi
for worker in $pids; do
    kill -0 "$worker"
done
echo "SYSBENCH_WARMUP_OK clients=$clients warmup=$warmup"
/db/begin-roi.sh

status=0
for worker in $pids; do
    wait "$worker" || status=1
done
[ "$status" = 0 ] || exit 1
"$bb" awk -v clients="$clients" '
    $1 == "transactions:" && $2 ~ /^[1-9][0-9]*$/ { tx += $2; t[FILENAME]++ }
    $1 == "queries:" && $2 ~ /^[1-9][0-9]*$/ { queries += $2; q[FILENAME]++ }
    END {
        for (file in t) if (t[file] == 1 && q[file] == 1) valid++
        if (valid != clients) exit 1
        print "SYSBENCH_ROI_OK transactions=" tx " queries=" queries
    }' /work/roi-*.log
