#!/bin/sh
# Strictly validate the BenchBase ROI summary JSON, client status counters,
# expected business aborts, and pure ROI MariaDB commit/Rows_read progress.
# Usage: validate_results.sh CASE SUMMARY_JSON LOG_FILE WARMUP_SEC ROI_SEC \
#                            ROI_DB_COMMIT_DELTA ROI_ROWS_READ_DELTA
set -eu

if [ "$#" -ne 7 ]; then
    echo "usage: $0 CASE SUMMARY_JSON LOG_FILE WARMUP_SEC ROI_SEC ROI_DB_COMMIT_DELTA ROI_ROWS_READ_DELTA" >&2
    exit 2
fi

case_name="$1"
summary_file="$2"
log_file="$3"
warmup_sec="$4"
roi_sec="$5"
db_commits_delta="$6"
roi_rows_read_delta="$7"

fail() {
    echo "MYSQL_BENCHBASE_VALIDATION_FAILED case=$case_name: $*" >&2
    exit 1
}

case "$case_name" in
    tpcc|ycsb|smallbank|sibench|tatp|twitter|voter|wikipedia|epinions|seats) ;;
    *) fail "unknown case" ;;
esac
case "$warmup_sec" in
    ''|*[!0-9]*) fail "non-numeric warmup duration: $warmup_sec" ;;
esac
case "$roi_sec" in
    ''|*[!0-9]*) fail "non-numeric ROI duration: $roi_sec" ;;
esac
if [ "$warmup_sec" -le 0 ] || [ "$roi_sec" -le 0 ]; then
    fail "durations must be positive"
fi
if [ ! -s "$summary_file" ]; then
    fail "summary JSON is missing or empty: $summary_file"
fi
if [ ! -s "$log_file" ]; then
    fail "BenchBase log is missing or empty: $log_file"
fi

bb="${MYSQL_BENCHBASE_BUSYBOX:-/usr/bin/busybox}"
if [ -x "$bb" ]; then
    awk_cmd="$bb awk"
else
    awk_cmd=awk
fi

counts=$($awk_cmd -v expected_case="$case_name" '
    /^MYSQL_BENCHBASE_CLIENT_COUNTS / {
        lines++
        for (i = 2; i <= NF; i++) {
            eq = index($i, "=")
            if (eq > 1) {
                key = substr($i, 1, eq - 1)
                value = substr($i, eq + 1)
                value_by_key[key] = value
                seen[key]++
            }
        }
    }
    END {
        if (lines != 1) exit 1
        required = "case measured ok user_aborts retries retry_different errors unknown warmup_ok elapsed_ns abort_types"
        n = split(required, keys, " ")
        for (i = 1; i <= n; i++) {
            if (seen[keys[i]] != 1) exit 1
        }
        if (value_by_key["case"] != expected_case) exit 1
        if (value_by_key["measured"] !~ /^[0-9]+$/) exit 1
        if (value_by_key["ok"] !~ /^[0-9]+$/) exit 1
        if (value_by_key["user_aborts"] !~ /^[0-9]+$/) exit 1
        if (value_by_key["retries"] !~ /^[0-9]+$/) exit 1
        if (value_by_key["retry_different"] !~ /^[0-9]+$/) exit 1
        if (value_by_key["errors"] !~ /^[0-9]+$/) exit 1
        if (value_by_key["unknown"] !~ /^[0-9]+$/) exit 1
        if (value_by_key["warmup_ok"] !~ /^[0-9]+$/) exit 1
        if (value_by_key["elapsed_ns"] !~ /^[0-9]+$/) exit 1
        print value_by_key["measured"], value_by_key["ok"], value_by_key["user_aborts"],
              value_by_key["retries"], value_by_key["retry_different"], value_by_key["errors"],
              value_by_key["unknown"], value_by_key["warmup_ok"], value_by_key["elapsed_ns"],
              value_by_key["abort_types"]
    }
' "$log_file") || fail "missing or malformed client status marker"

set -- $counts
if [ "$#" -ne 10 ]; then
    fail "malformed client status marker fields"
fi
measured="$1"
ok="$2"
user_aborts="$3"
retries="$4"
retry_different="$5"
errors="$6"
unknown="$7"
warmup_ok="$8"
elapsed_ns="$9"
abort_types="${10}"

if [ "$measured" -le 0 ] || [ "$ok" -le 0 ] || [ "$warmup_ok" -le 0 ] || [ "$elapsed_ns" -le 0 ]; then
    fail "measured=$measured ok=$ok warmup_ok=$warmup_ok elapsed_ns=$elapsed_ns must be positive"
fi
if [ "$retries" -ne 0 ] || [ "$errors" -ne 0 ] || [ "$unknown" -ne 0 ]; then
    fail "non-success outcomes in ROI: retries=$retries retry_different=$retry_different errors=$errors unknown=$unknown"
fi
if [ "$case_name" != "seats" ] && [ "$retry_different" -ne 0 ]; then
    fail "unexpected retry_different in ROI: retry_different=$retry_different"
fi
if [ "$measured" -ne $((ok + user_aborts + retries + retry_different + errors + unknown)) ]; then
    fail "measured requests disagree with status totals"
fi

abort_total=0
if [ "$abort_types" = "-" ]; then
    if [ "$user_aborts" -ne 0 ]; then
        fail "user aborts present without abort type breakdown"
    fi
else
    old_ifs=$IFS
    IFS=,
    for entry in $abort_types; do
        IFS=$old_ifs
        name=${entry%%:*}
        count=${entry##*:}
        case "$count" in
            ''|*[!0-9]*) fail "invalid abort type count: $entry" ;;
        esac
        if [ "$count" -le 0 ]; then
            fail "non-positive abort type count: $entry"
        fi
        case "$case_name:$name" in
            tatp:InsertCallForwarding|tatp:DeleteCallForwarding|tatp:UpdateSubscriberData) ;;
            wikipedia:AddWatchList) ;;
            tpcc:NewOrder|tpcc:Delivery) ;;
            smallbank:Amalgamate|smallbank:Balance|smallbank:DepositChecking|smallbank:SendPayment|smallbank:TransactSavings|smallbank:WriteCheck) ;;
            seats:NewReservation|seats:UpdateCustomer|seats:UpdateReservation) ;;
            *) fail "unexpected user abort type $name" ;;
        esac
        abort_total=$((abort_total + count))
        IFS=,
    done
    IFS=$old_ifs
fi
if [ "$abort_total" -ne "$user_aborts" ]; then
    fail "abort-type total $abort_total differs from user_aborts $user_aborts"
fi
case "$case_name" in
    smallbank)
        if [ $((user_aborts * 20)) -gt "$ok" ]; then
            fail "user aborts exceed 5% of successful requests: $user_aborts/$ok"
        fi
        ;;
    tatp|wikipedia|tpcc|seats) ;;
    *)
        if [ "$user_aborts" -ne 0 ]; then
            fail "unexpected user aborts: $user_aborts"
        fi
        ;;
esac
if [ "$case_name" = "smallbank" ] && [ "$user_aborts" -ne 0 ] && [ "$abort_types" = "-" ]; then
    fail "SmallBank user aborts require abort type breakdown"
fi

summary_fields=$($awk_cmd '
    { text = text $0 "\n" }
    END {
        if (!match(text, /"Measured Requests"[[:space:]]*:/)) exit 1
        rest = substr(text, RSTART + RLENGTH)
        if (rest ~ /"Measured Requests"[[:space:]]*:/) exit 1
        if (!match(rest, /^[[:space:]]*[0-9]+/)) exit 1
        measured = substr(rest, RSTART, RLENGTH)
        gsub(/[[:space:]]/, "", measured)

        if (!match(text, /"Elapsed Time \(nanoseconds\)"[[:space:]]*:/)) exit 1
        rest = substr(text, RSTART + RLENGTH)
        if (rest ~ /"Elapsed Time \(nanoseconds\)"[[:space:]]*:/) exit 1
        if (!match(rest, /^[[:space:]]*[0-9]+/)) exit 1
        elapsed = substr(rest, RSTART, RLENGTH)
        gsub(/[[:space:]]/, "", elapsed)

        if (!match(text, /"Throughput \(requests\/second\)"[[:space:]]*:/)) exit 1
        rest = substr(text, RSTART + RLENGTH)
        if (rest ~ /"Throughput \(requests\/second\)"[[:space:]]*:/) exit 1
        if (!match(rest, /^[[:space:]]*[-+]?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?/)) exit 1
        throughput = substr(rest, RSTART, RLENGTH)
        gsub(/[[:space:]]/, "", throughput)

        if (!match(text, /"Goodput \(requests\/second\)"[[:space:]]*:/)) exit 1
        rest = substr(text, RSTART + RLENGTH)
        if (rest ~ /"Goodput \(requests\/second\)"[[:space:]]*:/) exit 1
        if (!match(rest, /^[[:space:]]*[-+]?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?/)) exit 1
        goodput = substr(rest, RSTART, RLENGTH)
        gsub(/[[:space:]]/, "", goodput)

        if (!match(text, /"Benchmark Type"[[:space:]]*:/)) exit 1
        rest = substr(text, RSTART + RLENGTH)
        if (rest ~ /"Benchmark Type"[[:space:]]*:/) exit 1
        if (!match(rest, /^[[:space:]]*"[^"]*"/)) exit 1
        bench = substr(rest, RSTART, RLENGTH)
        gsub(/["[:space:]]/, "", bench)

        if (!match(text, /"DBMS Type"[[:space:]]*:/)) exit 1
        rest = substr(text, RSTART + RLENGTH)
        if (rest ~ /"DBMS Type"[[:space:]]*:/) exit 1
        if (!match(rest, /^[[:space:]]*"[^"]*"/)) exit 1
        dbms = substr(rest, RSTART, RLENGTH)
        gsub(/["[:space:]]/, "", dbms)

        print measured, elapsed, throughput, goodput, bench, dbms
    }
' "$summary_file") || fail "summary JSON is missing required fields"

set -- $summary_fields
if [ "$#" -ne 6 ]; then
    fail "malformed summary JSON fields"
fi
json_measured="$1"
json_elapsed="$2"
json_throughput="$3"
json_goodput="$4"
json_bench="$5"
json_dbms="$6"

json_bench_upper=$(printf '%s' "$json_bench" | tr '[:lower:]' '[:upper:]')
case_name_upper=$(printf '%s' "$case_name" | tr '[:lower:]' '[:upper:]')
if [ "$json_bench_upper" != "$case_name_upper" ]; then
    fail "summary benchmark type $json_bench differs from $case_name"
fi
if [ "$(printf '%s' "$json_dbms" | tr '[:lower:]' '[:upper:]')" != "MYSQL" ]; then
    fail "summary DBMS type is not MYSQL: $json_dbms"
fi
case "$json_measured" in
    ''|*[!0-9]*) fail "non-integer Measured Requests: $json_measured" ;;
esac
case "$json_elapsed" in
    ''|*[!0-9]*) fail "non-integer Elapsed Time: $json_elapsed" ;;
esac
if [ "$json_measured" -ne "$measured" ]; then
    fail "summary Measured Requests=$json_measured differs from client measured=$measured"
fi
if [ "$json_elapsed" -ne "$elapsed_ns" ]; then
    fail "summary Elapsed Time=$json_elapsed differs from client elapsed_ns=$elapsed_ns"
fi
if [ "$json_elapsed" -le 0 ]; then
    fail "summary elapsed time must be positive"
fi

$awk_cmd -v measured="$measured" -v ok="$ok" -v elapsed="$elapsed_ns" \
    -v throughput="$json_throughput" -v goodput="$json_goodput" '
    function valid_number(v) {
        return v ~ /^[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?$/
    }
    function abs(x) { return x < 0 ? -x : x }
    BEGIN {
        if (!valid_number(throughput) || throughput + 0 <= 0) exit 1
        if (!valid_number(goodput) || goodput + 0 <= 0) exit 1
        expected_throughput = measured * 1e9 / elapsed
        expected_goodput = ok * 1e9 / elapsed
        if (abs(throughput - expected_throughput) > 1e-6 * expected_throughput + 1e-6) exit 1
        if (abs(goodput - expected_goodput) > 1e-6 * expected_goodput + 1e-6) exit 1
    }
' || fail "summary throughput/goodput invalid or inconsistent with measured counters"

case "$db_commits_delta" in
    ''|*[!0-9]*) fail "non-numeric DB commit delta: $db_commits_delta" ;;
esac
case "$roi_rows_read_delta" in
    ''|*[!0-9]*) fail "non-numeric ROI Rows_read delta: $roi_rows_read_delta" ;;
esac
if [ "$db_commits_delta" -lt "$ok" ]; then
    fail "ROI database commit delta $db_commits_delta is smaller than successful requests $ok"
fi
if [ "$roi_rows_read_delta" -le 0 ]; then
    fail "ROI Rows_read delta is not positive: $roi_rows_read_delta"
fi

histograms=$($awk_cmd -v case_name="$case_name" -v ok="$ok" -v warmup_ok="$warmup_ok" -v retry_different="$retry_different" '
    BEGIN {
        split("completed aborted retry retrydiff error unknown", names, " ")
        for (i = 1; i <= 6; i++) total[names[i]] = 0
    }
    /Workload Histograms:/ { section = ""; next }
    /Completed Transactions:/ { section = "completed"; seen[section]++; next }
    /Aborted Transactions:/ { section = "aborted"; seen[section]++; next }
    /Rejected Transactions \(Server Retry\):/ { section = "retry"; seen[section]++; next }
    /Rejected Transactions \(Retry Different\):/ { section = "retrydiff"; seen[section]++; next }
    /Unexpected SQL Errors:/ { section = "error"; seen[section]++; next }
    /Unknown Status Transactions:/ { section = "unknown"; seen[section]++; next }
    section != "" && /^[[:space:]]*com\.oltpbenchmark\./ {
        if (match($0, /\[[[:space:]]*[0-9]+\]/)) {
            n = substr($0, RSTART + 1, RLENGTH - 2) + 0
            total[section] += n
            if (section == "aborted" && n > 0) {
                line = $0
                sub(/^[[:space:]]*/, "", line)
                split(line, fields, /[[:space:]]+/)
                name = fields[1]
                sub(/\/[0-9]+$/, "", name)
                sub(/^.*\./, "", name)
                abort_name[name] += n
            }
        }
    }
    END {
        split("completed aborted retry retrydiff error unknown", names, " ")
        for (i = 1; i <= 6; i++) {
            if (seen[names[i]] != 1) exit 1
        }
        if (total["retry"] != 0 || total["error"] != 0 || total["unknown"] != 0) exit 1
        if (case_name == "seats") {
            if (total["retrydiff"] < retry_different) exit 1
        } else {
            if (retry_different != 0 || total["retrydiff"] != 0) exit 1
        }
        if (total["completed"] < warmup_ok + ok) exit 1
        allowed = " "
        if (case_name == "tatp") allowed = " InsertCallForwarding DeleteCallForwarding UpdateSubscriberData "
        else if (case_name == "wikipedia") allowed = " AddWatchList "
        else if (case_name == "tpcc") allowed = " NewOrder Delivery "
        else if (case_name == "smallbank") allowed = " Amalgamate Balance DepositChecking SendPayment TransactSavings WriteCheck "
        else if (case_name == "seats") allowed = " NewReservation UpdateCustomer UpdateReservation "
        abort_total = 0
        abort_text = "-"
        for (name in abort_name) {
            if (index(allowed, " " name " ") == 0) exit 1
            abort_total += abort_name[name]
            if (abort_text == "-") abort_text = ""
            else abort_text = abort_text ","
            abort_text = abort_text name ":" abort_name[name]
        }
        if (abort_total != total["aborted"]) exit 1
        if (case_name == "smallbank") {
            if (total["aborted"] * 20 > total["completed"]) exit 1
        }
        print total["completed"], total["aborted"], abort_text
    }
' "$log_file") || fail "BenchBase histogram verification failed (errors/retries/aborts/success counts)"

set -- $histograms
if [ "$#" -ne 3 ]; then
    fail "malformed histogram verification output"
fi
hist_completed="$1"
hist_aborted="$2"
hist_abort_types="$3"

echo "MYSQL_BENCHBASE_VALIDATED case=$case_name measured=$measured ok=$ok user_aborts=$user_aborts retries=0 retry_different=$retry_different errors=0 unknown=0 warmup_ok=$warmup_ok elapsed_ns=$elapsed_ns throughput_rps=$json_throughput goodput_rps=$json_goodput abort_types=$abort_types roi_db_commit_delta=$db_commits_delta roi_rows_read_delta=$roi_rows_read_delta hist_completed=$hist_completed hist_aborted=$hist_aborted hist_abort_types=$hist_abort_types"
