#!/bin/sh
# Run inside the /opt/debian chroot. Brings up loopback and optional TCP
# quickack tuning, restores or initializes PostgreSQL 17, runs BenchBase with
# the count-driven FactoryPgBenchBase state machine (warmup -> nemu-trap 257 ->
# ROI -> nemu-trap 0), and fails fast through nemu-trap 1 on any error.
set -eu

export LC_ALL=C
export TZ=UTC
export HOME=/work
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export TMPDIR=/work/tmp
export OPENSSL_riscvcap=RV64GC

bb=/usr/bin/busybox
pg=/usr/lib/postgresql/17/bin
java=/usr/lib/jvm/java-21-openjdk-riscv64/bin/java
PGDATA=/work/pgdata
export PGDATA TMPDIR

WORK_DIR=/work
MEMINFO_PATH=/proc/meminfo
CONSOLE_PATH=/dev/console
MEM_WATERMARK_FILE=/work/tmp/mem_watermark.env
MIN_MEM_AVAILABLE_KIB=4194304
pglog=/work/pgrun/postgres.log
pg_uid=""
pg_gid=""
case_name=""
workload_id=""

PG_OPTS="-h 127.0.0.1 -p 5432 -k /work/pgrun -c wal_level=minimal -c max_wal_senders=0 -c archive_mode=off -c shared_buffers=512MB -c synchronous_commit=off -c fsync=off -c autovacuum=off -c jit=off -c max_connections=64 -c shared_memory_type=mmap -c ssl=off -c timezone=UTC -c log_timezone=UTC"

LAST_MEM_AVAILABLE_KIB=""
LAST_WORK_USED_KIB=""
LAST_WORK_TOTAL_KIB=""
LAST_WORK_USED_PCT=""
LAST_PGDATA_WAL_KIB=""
LAST_PG_WAL_ONLY_KIB=""
MIN_MEM_AVAILABLE_KIB_SEEN=""
MAX_WORK_USED_PCT_SEEN=""
MAX_PGDATA_WAL_KIB_SEEN=""

write_console_line() {
    printf '%s\n' "$1" >>"$CONSOLE_PATH" 2>/dev/null || true
}

dump_logs() {
    for log in "$pglog" /work/benchbase_prepare.log /work/benchbase.log; do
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
        dump_logs || true
        _finish_case="${case_name:-UNKNOWN}"
        _finish_workload="${workload_id:-unknown}"
        write_console_line "PG_${_finish_case}_WORKLOAD_FAILED workload=${_finish_workload} rc=${rc}" || true
        if [ -n "${pg_uid:-}" ] && [ -e "$PGDATA/postmaster.pid" ]; then
            stop_db || true
        fi
        exec /usr/bin/nemu-trap 1
    fi
}
trap finish EXIT

scale_round() {
    "$bb" awk -v b="$1" -v s="$2" 'BEGIN { printf "%.0f\n", int((b+0) * (s+0) + 0.5) }'
}

is_nonneg_int() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

validate_scale_bounds() {
    _vs_case="$1"
    _vs_scale="$2"
    if ! "$bb" awk -v s="$_vs_scale" 'BEGIN { exit !(s ~ /^[0-9]+(\.[0-9]+)?$/ && (s+0) > 0) }'; then
        echo "POSTGRES_BENCHBASE_SCALE must be a positive decimal number: $_vs_scale" >&2
        exit 2
    fi
    case "$_vs_case" in
        SMALLBANK)
            _vs_n=$(scale_round 1000000 "$_vs_scale")
            if [ "$_vs_n" -lt 2 ]; then
                echo "smallbank scale=$_vs_scale yields only $_vs_n account(s); SendPayment and Amalgamate require at least 2 accounts" >&2
                exit 2
            fi
            ;;
        SIBENCH)
            _vs_n=$(scale_round 10 "$_vs_scale")
            if [ "$_vs_n" -lt 1 ]; then
                echo "sibench scale=$_vs_scale yields $_vs_n row(s); at least 1 row is required" >&2
                exit 2
            fi
            ;;
        TWITTER)
            _vs_users=$(scale_round 500 "$_vs_scale")
            _vs_tweets=$(scale_round 20000 "$_vs_scale")
            if [ "$_vs_users" -lt 2 ]; then
                echo "twitter scale=$_vs_scale yields only $_vs_users user(s); TwitterLoader requires at least 2 distinct users" >&2
                exit 2
            fi
            if [ "$_vs_tweets" -lt 1 ]; then
                echo "twitter scale=$_vs_scale yields $_vs_tweets tweet(s); at least 1 tweet is required" >&2
                exit 2
            fi
            ;;
        YCSB)
            _vs_n=$(scale_round 1000 "$_vs_scale")
            if [ "$_vs_n" -lt 1 ]; then
                echo "ycsb scale=$_vs_scale yields $_vs_n row(s); at least 1 row is required" >&2
                exit 2
            fi
            ;;
    esac
}

cd /
. /etc/default/postgres-benchbase

case_name=${POSTGRES_BENCHBASE_CASE:?}
workload_id=${POSTGRES_BENCHBASE_WORKLOAD_ID:?}
bench_name=${POSTGRES_BENCHBASE_BENCH_NAME:?}
scale=${POSTGRES_BENCHBASE_SCALE:?}
warmup_txns=${POSTGRES_BENCHBASE_WARMUP_TXNS:?}
roi_txns=${POSTGRES_BENCHBASE_ROI_TXNS:?}
profiling=${POSTGRES_BENCHBASE_PROFILING:?}
seeded=${POSTGRES_BENCHBASE_SEEDED:?}
lo_quickack=${POSTGRES_BENCHBASE_LO_QUICKACK:-0}
random_seed=${POSTGRES_BENCHBASE_RANDOM_SEED:-20261226}
mem_gib=${POSTGRES_BENCHBASE_MEM_GIB:-16}

case "$case_name" in
    SMALLBANK|SIBENCH|TWITTER|YCSB) ;;
    *) echo "POSTGRES_BENCHBASE_CASE must be SMALLBANK, SIBENCH, TWITTER, or YCSB: $case_name" >&2; exit 2 ;;
esac
case "$bench_name" in
    smallbank|sibench|twitter|ycsb) ;;
    *) echo "POSTGRES_BENCHBASE_BENCH_NAME is invalid: $bench_name" >&2; exit 2 ;;
esac
case "$profiling" in
    0|1) ;;
    *) echo "POSTGRES_BENCHBASE_PROFILING must be 0 or 1: $profiling" >&2; exit 2 ;;
esac
case "$seeded" in
    0|1) ;;
    *) echo "POSTGRES_BENCHBASE_SEEDED must be 0 or 1: $seeded" >&2; exit 2 ;;
esac
case "$lo_quickack" in
    0|1) ;;
    *) echo "POSTGRES_BENCHBASE_LO_QUICKACK must be 0 or 1: $lo_quickack" >&2; exit 2 ;;
esac
case "$warmup_txns" in
    ''|*[!0-9]*|0) echo "POSTGRES_BENCHBASE_WARMUP_TXNS must be positive: $warmup_txns" >&2; exit 2 ;;
esac
case "$roi_txns" in
    ''|*[!0-9]*|0) echo "POSTGRES_BENCHBASE_ROI_TXNS must be positive: $roi_txns" >&2; exit 2 ;;
esac
if [ "$mem_gib" != "16" ]; then
    echo "postgres-benchbase requires POSTGRES_BENCHBASE_MEM_GIB=16, got $mem_gib" >&2
    exit 2
fi
if ! "$bb" awk -v s="$random_seed" 'BEGIN { exit !(s ~ /^[0-9]+$/ && (s+0) <= 2147483647) }'; then
    echo "POSTGRES_BENCHBASE_RANDOM_SEED must be an integer in the range 0..2147483647: $random_seed" >&2
    exit 2
fi
validate_scale_bounds "$case_name" "$scale"

umask 022

as_postgres() {
    /usr/bin/setpriv --reuid "$pg_uid" --regid "$pg_gid" --clear-groups "$@"
}

prepare_pgdata() {
    "$bb" chown -R "$pg_uid:$pg_gid" "$PGDATA" /work/pgrun
    "$bb" chmod 0700 "$PGDATA" /work/pgrun
}

assert_pg17_datadir() {
    test -f "$PGDATA/PG_VERSION"
    pg_ver=$("$bb" cat "$PGDATA/PG_VERSION" | "$bb" tr -d '\r\n')
    if [ "$pg_ver" != "17" ]; then
        write_console_line "PG_VERSION_ERROR expected=17 got=${pg_ver}"
        return 1
    fi
}

start_db() {
    as_postgres "$pg/pg_ctl" -D "$PGDATA" -l "$pglog" -w -t 120 -o "$PG_OPTS" start
    "$pg/pg_isready" -h 127.0.0.1 -p 5432 -U postgres -d postgres
}

stop_db() {
    if [ -e "$PGDATA/postmaster.pid" ]; then
        as_postgres "$pg/pg_ctl" -D "$PGDATA" -w -t 120 -m fast stop
    fi
    test ! -e "$PGDATA/postmaster.pid"
}

psql_local() {
    "$pg/psql" -X -v ON_ERROR_STOP=1 -h /work/pgrun -U postgres "$@"
}

check_pg_show() {
    stage="$1"
    workload="$2"
    v_wal_level=$(psql_local -d postgres -At -c "SHOW wal_level;" | "$bb" tr -d '\r\n')
    v_max_wal_senders=$(psql_local -d postgres -At -c "SHOW max_wal_senders;" | "$bb" tr -d '\r\n')
    v_archive_mode=$(psql_local -d postgres -At -c "SHOW archive_mode;" | "$bb" tr -d '\r\n')
    v_shared_buffers=$(psql_local -d postgres -At -c "SHOW shared_buffers;" | "$bb" tr -d '\r\n')
    v_jit=$(psql_local -d postgres -At -c "SHOW jit;" | "$bb" tr -d '\r\n')

    write_console_line "PG_SHOW_CHECK {\"stage\":\"${stage}\",\"workload\":\"${workload}\",\"wal_level\":\"${v_wal_level}\",\"max_wal_senders\":\"${v_max_wal_senders}\",\"archive_mode\":\"${v_archive_mode}\",\"shared_buffers\":\"${v_shared_buffers}\",\"jit\":\"${v_jit}\"}"

    if [ "$v_wal_level" != "minimal" ] \
        || [ "$v_max_wal_senders" != "0" ] \
        || [ "$v_archive_mode" != "off" ] \
        || [ "$v_shared_buffers" != "512MB" ] \
        || [ "$v_jit" != "off" ]; then
        write_console_line "PG_SHOW_CHECK_FAILED stage=${stage} workload=${workload}"
        return 1
    fi
}

mem_available_kib() {
    while read -r field value rest; do
        if [ "$field" = "MemAvailable:" ]; then
            case "$value" in
                ''|*[!0-9]*) return 1 ;;
            esac
            printf '%s\n' "$value"
            return 0
        fi
    done <"$MEMINFO_PATH"
    return 1
}

load_mem_watermarks() {
    if [ -f "$MEM_WATERMARK_FILE" ]; then
        while IFS='=' read -r _wm_k _wm_v; do
            case "$_wm_k" in
                MIN_MEM_AVAILABLE_KIB_SEEN) MIN_MEM_AVAILABLE_KIB_SEEN="$_wm_v" ;;
                MAX_WORK_USED_PCT_SEEN) MAX_WORK_USED_PCT_SEEN="$_wm_v" ;;
                MAX_PGDATA_WAL_KIB_SEEN) MAX_PGDATA_WAL_KIB_SEEN="$_wm_v" ;;
            esac
        done <"$MEM_WATERMARK_FILE"
    fi
}

sample_mem_metrics() {
    _mc_avail=$(mem_available_kib)
    _mc_df=$("$bb" df -k -P "$WORK_DIR" | "$bb" awk 'NR==2 { total=$2+0; used=$3+0; pct=(total>0)?(used*100.0/total):0.0; if (pct<0) pct=0.0; if (pct>100) pct=100.0; printf "%d %d %.2f\n", used, total, pct }')
    read -r _mc_used _mc_total _mc_pct <<EOF_DF
$_mc_df
EOF_DF
    if [ -d "$PGDATA" ]; then
        _mc_pgdata=$("$bb" du -sk "$PGDATA" | "$bb" awk '{print $1+0}')
    else
        _mc_pgdata=0
    fi
    if [ -d "$PGDATA/pg_wal" ]; then
        _mc_wal_only=$("$bb" du -sk "$PGDATA/pg_wal" | "$bb" awk '{print $1+0}')
    else
        _mc_wal_only=0
    fi

    load_mem_watermarks
    _mc_merged=$("$bb" awk \
        -v a="$_mc_avail" -v p="$_mc_pct" -v d="$_mc_pgdata" \
        -v pa="${MIN_MEM_AVAILABLE_KIB_SEEN:-}" -v pp="${MAX_WORK_USED_PCT_SEEN:-}" -v pd="${MAX_PGDATA_WAL_KIB_SEEN:-}" \
        'BEGIN {
            min_a = (pa == "" || (a+0) < (pa+0)) ? (a+0) : (pa+0);
            max_p = (pp == "" || (p+0) > (pp+0)) ? (p+0) : (pp+0);
            max_d = (pd == "" || (d+0) > (pd+0)) ? (d+0) : (pd+0);
            printf "%d %.2f %d\n", min_a, max_p, max_d;
        }')
    read -r MIN_MEM_AVAILABLE_KIB_SEEN MAX_WORK_USED_PCT_SEEN MAX_PGDATA_WAL_KIB_SEEN <<EOF_WM
$_mc_merged
EOF_WM

    LAST_MEM_AVAILABLE_KIB="$_mc_avail"
    LAST_WORK_USED_KIB="$_mc_used"
    LAST_WORK_TOTAL_KIB="$_mc_total"
    LAST_WORK_USED_PCT="$_mc_pct"
    LAST_PGDATA_WAL_KIB="$_mc_pgdata"
    LAST_PG_WAL_ONLY_KIB="$_mc_wal_only"

    _wm_dir=$("$bb" dirname "$MEM_WATERMARK_FILE")
    "$bb" mkdir -p "$_wm_dir"
    _wm_tmp="${MEM_WATERMARK_FILE}.tmp.$$"
    printf 'MIN_MEM_AVAILABLE_KIB_SEEN=%s\nMAX_WORK_USED_PCT_SEEN=%s\nMAX_PGDATA_WAL_KIB_SEEN=%s\n' \
        "$MIN_MEM_AVAILABLE_KIB_SEEN" "$MAX_WORK_USED_PCT_SEEN" "$MAX_PGDATA_WAL_KIB_SEEN" >"$_wm_tmp"
    "$bb" mv -f "$_wm_tmp" "$MEM_WATERMARK_FILE"
}

emit_mem_check() {
    stage="$1"
    workload="$2"
    sample_mem_metrics
    write_console_line "PG_MEM_CHECK {\"stage\":\"${stage}\",\"workload\":\"${workload}\",\"mem_available_kib\":${LAST_MEM_AVAILABLE_KIB},\"min_mem_available_kib\":${MIN_MEM_AVAILABLE_KIB_SEEN},\"work_used_kib\":${LAST_WORK_USED_KIB},\"work_total_kib\":${LAST_WORK_TOTAL_KIB},\"work_used_pct\":${LAST_WORK_USED_PCT},\"max_work_used_pct\":${MAX_WORK_USED_PCT_SEEN},\"pgdata_wal_kib\":${LAST_PGDATA_WAL_KIB},\"pg_wal_only_kib\":${LAST_PG_WAL_ONLY_KIB},\"max_pgdata_wal_kib\":${MAX_PGDATA_WAL_KIB_SEEN}}"
}

assert_mem_floor() {
    stage="$1"
    workload="$2"
    if ! is_nonneg_int "${LAST_MEM_AVAILABLE_KIB:-}" || ! is_nonneg_int "${MIN_MEM_AVAILABLE_KIB_SEEN:-}"; then
        write_console_line "PG_MEM_FLOOR_FAILED stage=${stage} workload=${workload} reason=missing_mem_sample"
        return 1
    fi
    if [ "$LAST_MEM_AVAILABLE_KIB" -lt "$MIN_MEM_AVAILABLE_KIB" ] || [ "$MIN_MEM_AVAILABLE_KIB_SEEN" -lt "$MIN_MEM_AVAILABLE_KIB" ]; then
        write_console_line "PG_MEM_FLOOR_FAILED stage=${stage} workload=${workload} mem_available_kib=${LAST_MEM_AVAILABLE_KIB} min_mem_available_kib=${MIN_MEM_AVAILABLE_KIB_SEEN} required_min_kib=${MIN_MEM_AVAILABLE_KIB}"
        return 1
    fi
}

check_tables() {
    case_name_arg="$1"
    scale_val="${2:-${scale:-}}"
    if [ -z "$scale_val" ]; then
        write_console_line "PG_TABLE_CHECK_FAILED case=${case_name_arg} reason=missing_scale"
        return 1
    fi
    case "$case_name_arg" in
        SMALLBANK)
            exp_acc=$(scale_round 1000000 "$scale_val")
            rows=$(psql_local -d benchbase -At -F ' ' -c "SELECT (SELECT count(*) FROM accounts), (SELECT count(*) FROM savings), (SELECT count(*) FROM checking);")
            read -r c_acc c_sav c_chk <<EOF_SB
$rows
EOF_SB
            if ! is_nonneg_int "${c_acc:-}" || ! is_nonneg_int "${c_sav:-}" || ! is_nonneg_int "${c_chk:-}" \
                || [ "$c_acc" -ne "$exp_acc" ] || [ "$c_sav" -ne "$exp_acc" ] || [ "$c_chk" -ne "$exp_acc" ]; then
                write_console_line "PG_TABLE_CHECK_FAILED case=SMALLBANK scale=${scale_val} expected=${exp_acc} accounts=${c_acc:-?} savings=${c_sav:-?} checking=${c_chk:-?}"
                return 1
            fi
            write_console_line "PG_TABLE_COUNTS {\"case\":\"SMALLBANK\",\"scale\":\"${scale_val}\",\"accounts\":${c_acc},\"savings\":${c_sav},\"checking\":${c_chk}}"
            echo "PG_SMALLBANK_ROWS accounts=$c_acc savings=$c_sav checking=$c_chk"
            ;;
        SIBENCH)
            exp_si=$(scale_round 10 "$scale_val")
            rows=$(psql_local -d benchbase -At -F ' ' -c "SELECT count(*), COALESCE(MIN(id), -1), COALESCE(MAX(id), -1) FROM sitest;")
            read -r c_si min_id max_id <<EOF_SI
$rows
EOF_SI
            if ! is_nonneg_int "${c_si:-}" || ! is_nonneg_int "${min_id:-}" || ! is_nonneg_int "${max_id:-}" \
                || [ "$c_si" -ne "$exp_si" ] || [ "$min_id" -ne 1 ] || [ "$max_id" -ne "$exp_si" ]; then
                write_console_line "PG_TABLE_CHECK_FAILED case=SIBENCH scale=${scale_val} expected_rows=${exp_si} expected_min=1 expected_max=${exp_si} sitest=${c_si:-?} min_id=${min_id:-?} max_id=${max_id:-?}"
                return 1
            fi
            write_console_line "PG_TABLE_COUNTS {\"case\":\"SIBENCH\",\"scale\":\"${scale_val}\",\"sitest\":${c_si},\"sitest_min_id\":${min_id},\"sitest_max_id\":${max_id}}"
            echo "PG_SIBENCH_ROWS sitest=$c_si min_id=$min_id max_id=$max_id"
            ;;
        TWITTER)
            exp_u=$(scale_round 500 "$scale_val")
            exp_t=$(scale_round 20000 "$scale_val")
            rows=$(psql_local -d benchbase -At -F ' ' -c "SELECT (SELECT count(*) FROM user_profiles), (SELECT count(*) FROM tweets), (SELECT count(*) FROM followers), (SELECT count(*) FROM follows);")
            read -r c_u c_t c_fr c_fg <<EOF_TW
$rows
EOF_TW
            if ! is_nonneg_int "${c_u:-}" || ! is_nonneg_int "${c_t:-}" || ! is_nonneg_int "${c_fr:-}" || ! is_nonneg_int "${c_fg:-}" \
                || [ "$c_u" -ne "$exp_u" ] || [ "$c_t" -ne "$exp_t" ] || [ "$c_fr" -le 0 ] || [ "$c_fg" -le 0 ]; then
                write_console_line "PG_TABLE_CHECK_FAILED case=TWITTER scale=${scale_val} expected_users=${exp_u} expected_tweets=${exp_t} user_profiles=${c_u:-?} tweets=${c_t:-?} followers=${c_fr:-?} follows=${c_fg:-?}"
                return 1
            fi
            write_console_line "PG_TABLE_COUNTS {\"case\":\"TWITTER\",\"scale\":\"${scale_val}\",\"user_profiles\":${c_u},\"tweets\":${c_t},\"followers\":${c_fr},\"follows\":${c_fg}}"
            echo "PG_TWITTER_ROWS user_profiles=$c_u tweets=$c_t followers=$c_fr follows=$c_fg"
            ;;
        YCSB)
            exp_y=$(scale_round 1000 "$scale_val")
            exp_max=$((exp_y - 1))
            rows=$(psql_local -d benchbase -At -F ' ' -c "SELECT count(*), COALESCE(MIN(ycsb_key), -1), COALESCE(MAX(ycsb_key), -1) FROM usertable;")
            read -r c_y min_k max_k <<EOF_YC
$rows
EOF_YC
            if ! is_nonneg_int "${c_y:-}" || ! is_nonneg_int "${min_k:-}" || ! is_nonneg_int "${max_k:-}" \
                || [ "$c_y" -ne "$exp_y" ] || [ "$min_k" -ne 0 ] || [ "$max_k" -ne "$exp_max" ]; then
                write_console_line "PG_TABLE_CHECK_FAILED case=YCSB scale=${scale_val} expected_rows=${exp_y} expected_min=0 expected_max=${exp_max} usertable=${c_y:-?} min_ycsb_key=${min_k:-?} max_ycsb_key=${max_k:-?}"
                return 1
            fi
            write_console_line "PG_TABLE_COUNTS {\"case\":\"YCSB\",\"scale\":\"${scale_val}\",\"usertable\":${c_y},\"usertable_min_ycsb_key\":${min_k},\"usertable_max_ycsb_key\":${max_k}}"
            echo "PG_YCSB_ROWS usertable=$c_y min_ycsb_key=$min_k max_ycsb_key=$max_k"
            ;;
        *)
            write_console_line "UNKNOWN_CASE_ERROR case=${case_name_arg}"
            return 1
            ;;
    esac
}

extract_tgz_and_rm() {
    "$bb" gzip -dc "$1" | "$bb" tar -xf - -C "$2"
    "$bb" rm -f "$1"
}

benchbase_java() {
    "$java" \
        -XX:-UsePerfData \
        -Xms256m \
        -Xmx1536m \
        -XX:ActiveProcessorCount=1 \
        -XX:+UseSerialGC \
        -XX:TieredStopAtLevel=1 \
        -XX:+UnlockExperimentalVMOptions \
        -XX:-UseRVV \
        -Djava.net.preferIPv4Stack=true \
        -Djava.io.tmpdir=/tmp \
        -Duser.timezone=UTC \
        "$@"
}

read_sysctl() {
    _sv=$("$bb" cat "$1" 2>/dev/null || true)
    if [ -z "$_sv" ]; then
        printf 'na\n'
    else
        printf '%s\n' "$_sv" | "$bb" tr -d '\r\n'
    fi
}

setup_loopback() {
    "$bb" ip link set lo up
    "$bb" ip addr replace 127.0.0.1/8 dev lo
    "$bb" ip addr show dev lo | "$bb" grep 'inet 127\.0\.0\.1/8' >/dev/null

    if [ "$lo_quickack" = "1" ]; then
        for _kv in \
            "net/core/rmem_max=16777216" \
            "net/core/wmem_max=16777216" \
            "net/core/rmem_default=8388608" \
            "net/core/wmem_default=8388608" \
            "net/ipv4/tcp_window_scaling=1" \
            "net/ipv4/tcp_moderate_rcvbuf=0" \
            "net/ipv4/tcp_autocorking=0" \
            "net/ipv4/tcp_low_latency=1" \
            "net/ipv4/tcp_slow_start_after_idle=0"; do
            _k="${_kv%%=*}"
            _v="${_kv#*=}"
            if [ -w "/proc/sys/${_k}" ]; then
                printf '%s\n' "$_v" >"/proc/sys/${_k}"
            fi
        done
        if [ -w /proc/sys/net/ipv4/tcp_rmem ]; then
            printf '4096 8388608 16777216\n' >/proc/sys/net/ipv4/tcp_rmem
        fi
        if [ -w /proc/sys/net/ipv4/tcp_wmem ]; then
            printf '4096 8388608 16777216\n' >/proc/sys/net/ipv4/tcp_wmem
        fi
        /usr/bin/ip route replace table local local 127.0.0.1 dev lo proto kernel scope host src 127.0.0.1 quickack 1 initcwnd 64 initrwnd 64
        /usr/bin/ip route replace table local local 127.0.0.0/8 dev lo proto kernel scope host src 127.0.0.1 quickack 1 initcwnd 64 initrwnd 64

        rmem_norm=$("$bb" awk '{$1=$1; print}' /proc/sys/net/ipv4/tcp_rmem 2>/dev/null || echo na)
        wmem_norm=$("$bb" awk '{$1=$1; print}' /proc/sys/net/ipv4/tcp_wmem 2>/dev/null || echo na)
        rmem_val=$("$bb" tr '\t ' ',' </proc/sys/net/ipv4/tcp_rmem 2>/dev/null || echo na)
        wmem_val=$("$bb" tr '\t ' ',' </proc/sys/net/ipv4/tcp_wmem 2>/dev/null || echo na)
        rmem_default=$("$bb" tr -d '\r\n' </proc/sys/net/core/rmem_default 2>/dev/null || echo na)
        wmem_default=$("$bb" tr -d '\r\n' </proc/sys/net/core/wmem_default 2>/dev/null || echo na)
        mod_val=$(read_sysctl /proc/sys/net/ipv4/tcp_moderate_rcvbuf)
        ac_val=$(read_sysctl /proc/sys/net/ipv4/tcp_autocorking)
        ll_val=$(read_sysctl /proc/sys/net/ipv4/tcp_low_latency)
        ss_val=$(read_sysctl /proc/sys/net/ipv4/tcp_slow_start_after_idle)

        expected_triple="4096 8388608 16777216"
        if [ "$rmem_norm" != "$expected_triple" ] || [ "$wmem_norm" != "$expected_triple" ]; then
            write_console_line "PG_LO_QUICKACK_FAILED reason=tcp_rmem_wmem_triple_mismatch rmem=${rmem_val} wmem=${wmem_val}"
            return 1
        fi
        if [ "$rmem_default" != "8388608" ] || [ "$wmem_default" != "8388608" ]; then
            write_console_line "PG_LO_QUICKACK_FAILED reason=tcp_defaults_not_applied rmem_default=${rmem_default} wmem_default=${wmem_default}"
            return 1
        fi
        if [ "$mod_val" != "0" ] || [ "$ac_val" != "0" ] || [ "$ss_val" != "0" ]; then
            write_console_line "PG_LO_QUICKACK_FAILED reason=tcp_scalar_sysctls_not_applied modrcv=${mod_val} autocork=${ac_val} slowstart=${ss_val}"
            return 1
        fi
        if [ -e /proc/sys/net/ipv4/tcp_low_latency ] && [ "$ll_val" != "1" ]; then
            write_console_line "PG_LO_QUICKACK_FAILED reason=tcp_low_latency_not_applied lowlat=${ll_val}"
            return 1
        fi

        route_table=$(/usr/bin/ip route show table local)
        route_127=0
        route_8=0
        if printf '%s\n' "$route_table" | "$bb" awk '
            $1 == "local" && ($2 == "127.0.0.1" || $2 == "127.0.0.1/32") &&
            /quickack 1/ && /initcwnd 64/ && /initrwnd 64/ { found = 1 }
            END { exit !found }'; then
            route_127=1
        fi
        if printf '%s\n' "$route_table" | "$bb" awk '
            $1 == "local" && $2 == "127.0.0.0/8" &&
            /quickack 1/ && /initcwnd 64/ && /initrwnd 64/ { found = 1 }
            END { exit !found }'; then
            route_8=1
        fi
        if [ "$route_127" != "1" ] || [ "$route_8" != "1" ]; then
            write_console_line "PG_LO_QUICKACK_FAILED reason=route_metrics_missing route_127_0_0_1=${route_127} route_127_0_0_0_8=${route_8} routes=$(printf '%s' "$route_table" | "$bb" tr '\n' ';')"
            return 1
        fi
        /usr/bin/ip route get 127.0.0.1 || true
        write_console_line "PG_LO_QUICKACK_OK autocork=${ac_val} lowlat=${ll_val} modrcv=${mod_val} rmem=${rmem_val} wmem=${wmem_val} rmem_default=${rmem_default} wmem_default=${wmem_default} slowstart=${ss_val} route_127_0_0_1=${route_127} route_127_0_0_0_8=${route_8} initcwnd=64 initrwnd=64"
    fi
}

"$bb" mkdir -p /work/pgdata /work/pgrun /work/tmp /work/results_roi /dev/shm
"$bb" chmod 1777 /work/tmp
setup_loopback

pg_uid=$("$bb" id -u postgres)
pg_gid=$("$bb" id -g postgres)
test -n "$pg_uid" && test "$pg_uid" -gt 0

"$pg/postgres" --version
benchbase_java -version

if [ "$seeded" = 1 ]; then
    test -f /postgres-benchbase/seeded_pg_data.tar.gz
    extract_tgz_and_rm /postgres-benchbase/seeded_pg_data.tar.gz "$PGDATA"
    emit_mem_check post_extract "$workload_id"
    assert_pg17_datadir
    prepare_pgdata
    start_db
    check_pg_show run "$workload_id"
    check_tables "$case_name" "$scale"
    emit_mem_check pre_warmup "$workload_id"
    assert_mem_floor pre_warmup "$workload_id"
else
    prepare_pgdata
    as_postgres "$pg/initdb" -D "$PGDATA" --auth=trust --encoding=UTF8 --locale=C
    emit_mem_check post_extract "$workload_id"
    assert_pg17_datadir
    prepare_pgdata
    start_db
    check_pg_show run "$workload_id"
    psql_local -d postgres <<'SQL'
CREATE ROLE admin LOGIN SUPERUSER PASSWORD 'password';
CREATE DATABASE benchbase OWNER admin;
SQL
    cd /postgres-benchbase/benchbase-postgres
    benchbase_java \
        -Dss.pg.count_mode=false \
        -Dss.pg.workload="$workload_id" \
        -Dss.pg.case="$case_name" \
        -Dss.pg.profiling="$profiling" \
        -Dss.pg.console_path="$CONSOLE_PATH" \
        -cp '/postgres-benchbase/classes:/postgres-benchbase/benchbase-postgres/benchbase.jar:/postgres-benchbase/benchbase-postgres/lib/*' \
        com.oltpbenchmark.DBWorkload \
        -b "$bench_name" -c /postgres-benchbase/xml/seed.xml --create=true --load=true \
        >/work/benchbase_prepare.log 2>&1
    psql_local -d benchbase -c 'ANALYZE;' -c 'CHECKPOINT;' >/dev/null
    check_tables "$case_name" "$scale"
    emit_mem_check pre_warmup "$workload_id"
    assert_mem_floor pre_warmup "$workload_id"
fi

cd /postgres-benchbase/benchbase-postgres
rm -rf /work/results_roi
"$bb" mkdir -p /work/results_roi

# Run directly without an asynchronous tee pipe so console markers written by
# FactoryPgBenchBase directly to /dev/console are flushed before 0x101 / 0x0.
benchbase_java \
    -Dss.pg.count_mode=true \
    -Dss.pg.workload="$workload_id" \
    -Dss.pg.case="$case_name" \
    -Dss.pg.warmup_txns="$warmup_txns" \
    -Dss.pg.roi_txns="$roi_txns" \
    -Dss.pg.profiling="$profiling" \
    -Dss.pg.console_path="$CONSOLE_PATH" \
    -Dss.pg.trap_bin=/usr/bin/nemu-trap \
    -Dss.pg.trap_must_halt=true \
    -Dss.pg.work_dir="$WORK_DIR" \
    -Dss.pg.mem_watermark_file="$MEM_WATERMARK_FILE" \
    -Dss.pg.mem_sample_stride=250 \
    -cp '/postgres-benchbase/classes:/postgres-benchbase/benchbase-postgres/benchbase.jar:/postgres-benchbase/benchbase-postgres/lib/*' \
    com.oltpbenchmark.DBWorkload \
    -b "$bench_name" -c /postgres-benchbase/xml/run.xml --execute=true -d /work/results_roi

# Under NEMU, FactoryPgBenchBase invokes /usr/bin/nemu-trap 0 before returning.
# Reaching this line means the exit trap did not halt simulation.
write_console_line "PG_${case_name}_UNEXPECTED_RETURN workload=${workload_id}"
exit 1
