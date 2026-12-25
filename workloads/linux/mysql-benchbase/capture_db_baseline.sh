#!/bin/sh
# Capture MariaDB progress counters at the warmup-to-ROI boundary (before
# nemu-trap 257). The measured JVM invokes this helper from
# MysqlBenchbaseHook.beforeMeasuredPhase(); validate_results.sh then checks
# purely the post-ROI minus pre-ROI deltas.
set -eu

case_name="${1:?case name is required}"
sql_socket=/work/mysqld.sock
out_file=/work/db_pre_roi.txt
tmp_file="${out_file}.tmp.$$"

bb=/usr/bin/busybox
if [ -x "$bb" ]; then
    awk_cmd="$bb awk"
else
    awk_cmd=awk
fi

mysql_root() {
    /usr/bin/mariadb --no-defaults --skip-ssl --socket="$sql_socket" -u root "$@"
}

if ! status_output=$(mysql_root -N -B -e "SHOW GLOBAL STATUS WHERE Variable_name IN ('Com_commit','Handler_commit','Rows_read','Innodb_rows_read')"); then
    echo "failed to query MariaDB status counters (Com_commit, Handler_commit, Rows_read/Innodb_rows_read)" >&2
    exit 1
fi

raw_value() {
    printf '%s\n' "$status_output" | $awk_cmd -v key="$1" '$1 == key {print $2; exit}'
}

optional_metric() {
    value=$(raw_value "$1")
    case "$value" in
        ''|*[!0-9]*) printf '0\n' ;;
        *) printf '%s\n' "$value" ;;
    esac
}

com_commit=$(optional_metric Com_commit)
handler_commit=$(optional_metric Handler_commit)
rows_read=$(raw_value Rows_read)
if [ -z "$rows_read" ]; then
    rows_read=$(raw_value Innodb_rows_read)
fi
if [ -z "$rows_read" ]; then
    echo "MariaDB status exposes neither Rows_read nor Innodb_rows_read" >&2
    exit 1
fi
case "$rows_read" in
    ''|*[!0-9]*) echo "invalid MariaDB Rows_read counter: $rows_read" >&2; exit 1 ;;
esac
votes_rows=-1
if [ "$case_name" = "voter" ]; then
    if ! votes_rows=$(mysql_root -N -B benchbase -e 'SELECT COUNT(*) FROM votes'); then
        echo "failed to query voter votes row count" >&2
        exit 1
    fi
    case "$votes_rows" in
        ''|*[!0-9]*) echo "invalid voter votes row count: $votes_rows" >&2; exit 1 ;;
    esac
fi

mkdir -p /work
{
    printf 'case=%s\n' "$case_name"
    printf 'com_commit=%s\n' "$com_commit"
    printf 'handler_commit=%s\n' "$handler_commit"
    printf 'rows_read=%s\n' "$rows_read"
    printf 'votes_rows=%s\n' "$votes_rows"
} > "$tmp_file"
mv -f "$tmp_file" "$out_file"
echo "MYSQL_BENCHBASE_DB_BASELINE case=$case_name com_commit=$com_commit handler_commit=$handler_commit rows_read=$rows_read votes_rows=$votes_rows"
