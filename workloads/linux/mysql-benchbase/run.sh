#!/bin/sh
# Run inside the /opt/debian chroot. Creates or restores the BenchBase schema,
# runs a single measured JVM with two <work> phases (warmup work -> ThreadBench
# hook emits nemu-trap 257 -> measured work), validates strict transaction and
# database progress, and shuts MariaDB down cleanly before the final GOOD TRAP.
set -eu

export LC_ALL=C
export TZ=UTC
export HOME=/work
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export TMPDIR=/work/tmp

bb=/usr/bin/busybox
sql_socket=/work/mysqld.sock
db_pid=""

dump_logs() {
    for log in /work/mariadbd.log /work/mdb_probe.log \
        /work/benchbase_prepare.log /work/benchbase.log; do
        if [ -f "$log" ]; then
            echo "----- $log -----"
            "$bb" tail -n 80 "$log" || true
        fi
    done
}

finish() {
    rc=$?
    trap - EXIT
    if [ "$rc" -ne 0 ]; then
        echo "MYSQL_BENCHBASE_WORKLOAD_FAILED rc=$rc" >&2
        dump_logs
        if [ -n "$db_pid" ]; then
            kill -TERM "$db_pid" 2>/dev/null || true
            wait "$db_pid" 2>/dev/null || true
        fi
        [ "${WORKLOAD_TASK:-0}" = 1 ] && exit "$rc"
        exec /usr/bin/nemu-trap 1
    fi
}
trap finish EXIT

cd /
. /etc/default/mysql-benchbase
[ ! -r /etc/default/workload-policy ] || . /etc/default/workload-policy
[ ! -r /etc/default/mysql-benchbase-scheduling ] || . /etc/default/mysql-benchbase-scheduling

case_name=${MYSQL_BENCHBASE_CASE:?}
warmup_sec=${MYSQL_BENCHBASE_WARMUP_SEC:?}
roi_sec=${MYSQL_BENCHBASE_ROI_SEC:?}
scale=${MYSQL_BENCHBASE_SCALE:?}
profiling=${MYSQL_BENCHBASE_PROFILING:?}
seeded=${MYSQL_BENCHBASE_SEEDED:?}

client_count=${MYSQL_BENCHBASE_CLIENT_CPU_COUNT:-${WORKLOAD_CPU_COUNT:-${WORKLOAD_HARTS:-1}}}
if [ "${WORKLOAD_HARTS:-1}" -gt 1 ] || [ -n "${MYSQL_BENCHBASE_TERMINALS:-}" ]; then
    "$bb" sed -i "s|<terminals>[^<]*</terminals>|<terminals>${MYSQL_BENCHBASE_TERMINALS:-$client_count}</terminals>|" /mysql-benchbase/xml/benchbase.xml
fi

if [ "${WORKLOAD_POLICY_DEBUG:-0}" = 1 ]; then
    echo "MYSQL_BENCHBASE_CONCURRENCY client_cpus=${MYSQL_BENCHBASE_CLIENT_CPUS:-${WORKLOAD_CPUS:-}} active_processors=$client_count terminals=${MYSQL_BENCHBASE_TERMINALS:-$client_count}"
fi

case "$profiling" in
    0|1) ;;
    *) echo "MYSQL_BENCHBASE_PROFILING must be 0 or 1: $profiling" >&2; exit 2 ;;
esac
case "$seeded" in
    0|1) ;;
    *) echo "MYSQL_BENCHBASE_SEEDED must be 0 or 1: $seeded" >&2; exit 2 ;;
esac

mysql_root() {
    /usr/bin/mariadb --no-defaults --skip-ssl --socket="$sql_socket" -u root "$@"
}

query_db_status() {
    if ! status_output=$(mysql_root -N -B -e "SHOW GLOBAL STATUS WHERE Variable_name IN ('Com_commit','Handler_commit','Rows_read','Innodb_rows_read')"); then
        echo "failed to query MariaDB status counters (Com_commit, Handler_commit, Rows_read/Innodb_rows_read)" >&2
        exit 1
    fi
}

db_status_raw() {
    printf '%s\n' "$status_output" | "$bb" awk -v key="$1" '$1 == key {print $2; exit}'
}

db_status_optional() {
    numeric=$(db_status_raw "$1")
    case "$numeric" in
        ''|*[!0-9]*) printf '0\n' ;;
        *) printf '%s\n' "$numeric" ;;
    esac
}

check_uint() {
    case "$2" in
        ''|*[!0-9]*) echo "invalid $1 counter: $2" >&2; exit 1 ;;
    esac
}

"$bb" ip link set lo up
"$bb" ip addr replace 127.0.0.1/8 dev lo
"$bb" ip addr show dev lo | "$bb" grep '127\.0\.0\.1' >/dev/null

"$bb" mkdir -p /work/mysql_data /work/tmp /work/results_roi

if [ "$seeded" = 1 ]; then
    test -f /mysql-benchbase/seeded_mysql_data.tar.gz
    "$bb" gzip -dc /mysql-benchbase/seeded_mysql_data.tar.gz | \
        "$bb" tar -xf - -C /work/mysql_data
    "$bb" rm -f /mysql-benchbase/seeded_mysql_data.tar.gz
    "$bb" chmod -R 0755 /work/mysql_data
    echo "MYSQL_BENCHBASE_SEED_RESTORED case=$case_name"
else
    /usr/bin/mariadb-install-db --no-defaults --basedir=/usr \
        --datadir=/work/mysql_data --user=root --skip-test-db \
        --skip-name-resolve --innodb-use-native-aio=0
fi

set --
if [ "${WORKLOAD_SCHEDULING:-0}" = 1 ]; then
    set -- /usr/bin/workload-exec mariadbd "${MYSQL_BENCHBASE_SERVER_CPUS:-${WORKLOAD_CPUS:-}}"
fi
"$@" /usr/sbin/mariadbd --no-defaults --user=root --basedir=/usr \
    --datadir=/work/mysql_data --tmpdir=/work/tmp --socket="$sql_socket" \
    --pid-file=/work/mysqld.pid --bind-address=127.0.0.1 --port=3306 \
    --innodb-buffer-pool-size=256M --innodb-flush-log-at-trx-commit=2 \
    --innodb-use-native-aio=0 --performance-schema=OFF --skip-name-resolve \
    --skip-ssl --max-connections=64 --lc-messages-dir=/usr/share/mariadb \
    --character-sets-dir=/usr/share/mariadb/charsets \
    >/work/mariadbd.log 2>&1 &
db_pid=$!

ready=0
for _ in $("$bb" seq 1 240); do
    if mysql_root -e 'SELECT 1' >/work/mdb_probe.log 2>&1; then
        ready=1
        break
    fi
    kill -0 "$db_pid"
    "$bb" sleep 0.5
done
test "$ready" -eq 1
echo "MARIADB_READY socket=$sql_socket"

mysql_root <<'SQL'
CREATE DATABASE IF NOT EXISTS benchbase;
CREATE USER IF NOT EXISTS 'admin'@'127.0.0.1' IDENTIFIED BY 'password';
GRANT ALL PRIVILEGES ON benchbase.* TO 'admin'@'127.0.0.1';
FLUSH PRIVILEGES;
SQL

java=$("$bb" readlink -f /usr/bin/java)
test -x "$java"
"$java" -XX:-UsePerfData -version

benchbase_java() {
    set -- "$java" -XX:-UsePerfData -Xms128m -Xmx1024m "-XX:ActiveProcessorCount=$client_count" \
        -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -XX:-BackgroundCompilation \
        -Djava.net.preferIPv4Stack=true -Djava.io.tmpdir=/work/tmp \
        -Duser.timezone=UTC \
        -Dmysql.benchbase.case="$case_name" \
        -Dmysql.benchbase.profiling="$profiling" \
        -cp "/mysql-benchbase/classes:/mysql-benchbase/benchbase-mysql/benchbase.jar:/mysql-benchbase/benchbase-mysql/lib/*" \
        com.oltpbenchmark.DBWorkload "$@"
    if [ "${WORKLOAD_SCHEDULING:-0}" = 1 ]; then
        set -- /usr/bin/workload-exec benchbase_java "${MYSQL_BENCHBASE_CLIENT_CPUS:-${WORKLOAD_CPUS:-}}" "$@"
    fi
    "$@"
}

cd /mysql-benchbase/benchbase-mysql
if [ "$seeded" = 0 ]; then
    benchbase_java -b "$case_name" -c /mysql-benchbase/xml/benchbase.xml \
        --create=true --load=true >/work/benchbase_prepare.log 2>&1
fi

rm -rf /work/results_roi
"$bb" mkdir -p /work/results_roi
benchbase_java -b "$case_name" -c /mysql-benchbase/xml/benchbase.xml \
    --execute=true -d /work/results_roi >/work/benchbase.log 2>&1

pre_file=/work/db_pre_roi.txt
if [ ! -s "$pre_file" ]; then
    echo "missing pre-ROI database baseline: $pre_file" >&2
    exit 1
fi
pre_case=$("$bb" awk -F= '$1 == "case" {print $2; found=1; exit} END {if (!found) exit 1}' "$pre_file")
if [ "$pre_case" != "$case_name" ]; then
    echo "pre-ROI baseline case mismatch: $pre_case != $case_name" >&2
    exit 1
fi
pre_commits=$("$bb" awk -F= '$1 == "com_commit" {print $2; found=1; exit} END {if (!found) exit 1}' "$pre_file")
pre_handler_commits=$("$bb" awk -F= '$1 == "handler_commit" {print $2; found=1; exit} END {if (!found) exit 1}' "$pre_file")
pre_rows_read=$("$bb" awk -F= '$1 == "rows_read" {print $2; found=1; exit} END {if (!found) exit 1}' "$pre_file")
pre_votes=$("$bb" awk -F= '$1 == "votes_rows" {print $2; found=1; exit} END {if (!found) exit 1}' "$pre_file")

query_db_status
after_commits=$(db_status_optional Com_commit)
after_handler_commits=$(db_status_optional Handler_commit)
after_rows_read=$(db_status_raw Rows_read)
if [ -z "$after_rows_read" ]; then
    after_rows_read=$(db_status_raw Innodb_rows_read)
fi
if [ -z "$after_rows_read" ]; then
    echo "MariaDB status exposes neither Rows_read nor Innodb_rows_read" >&2
    exit 1
fi
check_uint pre_commits "$pre_commits"
check_uint pre_handler_commits "$pre_handler_commits"
check_uint pre_rows_read "$pre_rows_read"
check_uint after_commits "$after_commits"
check_uint after_handler_commits "$after_handler_commits"
check_uint after_rows_read "$after_rows_read"
roi_commits_delta=$((after_commits - pre_commits))
roi_handler_commits_delta=$((after_handler_commits - pre_handler_commits))
roi_rows_read_delta=$((after_rows_read - pre_rows_read))
if [ "$roi_commits_delta" -lt 0 ] || [ "$roi_handler_commits_delta" -lt 0 ] || [ "$roi_rows_read_delta" -lt 0 ]; then
    echo "MariaDB status counters regressed across the ROI boundary" >&2
    exit 1
fi
roi_db_commit_delta=$roi_commits_delta
if [ "$roi_handler_commits_delta" -gt "$roi_db_commit_delta" ]; then
    roi_db_commit_delta=$roi_handler_commits_delta
fi

set -- /work/results_roi/*.summary.json
if [ "$#" -ne 1 ] || [ ! -s "$1" ]; then
    echo "expected exactly one non-empty summary JSON under /work/results_roi" >&2
    exit 1
fi
summary_json=$1

validation=$(/mysql-benchbase/validate_results.sh "$case_name" "$summary_json" \
    /work/benchbase.log "$warmup_sec" "$roi_sec" "$roi_db_commit_delta" "$roi_rows_read_delta")
echo "$validation"

if [ "$case_name" = "voter" ]; then
    check_uint pre_votes "$pre_votes"
    after_votes=$(mysql_root -N -B benchbase -e 'SELECT COUNT(*) FROM votes')
    check_uint after_votes "$after_votes"
    roi_votes_delta=$((after_votes - pre_votes))
    if [ "$roi_votes_delta" -lt 0 ]; then
        echo "voter votes count regressed across the ROI boundary" >&2
        exit 1
    fi
    ok_requests=$(printf '%s\n' "$validation" | \
        "$bb" awk '{for (i = 1; i <= NF; i++) if ($i ~ /^ok=/) {sub(/^ok=/, "", $i); print $i}}')
    check_uint ok_requests "$ok_requests"
    if [ "$roi_votes_delta" -lt "$ok_requests" ]; then
        echo "voter ROI DB progress mismatch: roi_votes_delta=$roi_votes_delta ok_requests=$ok_requests" >&2
        exit 1
    fi
    echo "MYSQL_BENCHBASE_DB_PROGRESS case=$case_name roi_votes_delta=$roi_votes_delta ok_requests=$ok_requests"
fi
echo "MYSQL_BENCHBASE_DB_PROGRESS case=$case_name roi_commits_delta=$roi_commits_delta roi_handler_commits_delta=$roi_handler_commits_delta roi_rows_read_delta=$roi_rows_read_delta"

/usr/bin/mariadb-admin --no-defaults --skip-ssl --socket="$sql_socket" \
    -u root shutdown
wait "$db_pid"
db_pid=""
"$bb" grep 'Shutdown complete' /work/mariadbd.log >/dev/null
echo "MARIADB_SHUTDOWN_OK"

echo "MYSQL_BENCHBASE_SUMMARY case=$case_name warmup_sec=$warmup_sec roi_sec=$roi_sec scale=$scale profiling=$profiling seeded=$seeded roi_db_commit_delta=$roi_db_commit_delta roi_rows_read_delta=$roi_rows_read_delta"
echo "MYSQL_BENCHBASE_WORKLOAD_DONE case=$case_name"
[ "${WORKLOAD_TASK:-0}" = 1 ] && exit 0
exec /usr/bin/nemu-trap 0
