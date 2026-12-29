#!/bin/sh
# Strictly validate the console markers emitted by FactoryPgBenchBase and
# run.sh for a postgres-benchbase NEMU/QEMU run:
#   PG_SHOW_CHECK, PG_TABLE_COUNTS, PG_MEM_CHECK,
#   PG_<CASE>_WARMUP_DONE, and PG_<CASE>_ROI_SUMMARY.
# Usage: validate_results.sh CASE LOG_FILE [EXPECTED_WARMUP_TXNS EXPECTED_ROI_TXNS [EXPECTED_SCALE]]
#          [--guest-only] [--expect-quickack 0|1] [--expect-profiling 0|1]
set -eu

usage() {
    printf 'usage: %s CASE LOG_FILE [EXPECTED_WARMUP_TXNS EXPECTED_ROI_TXNS [EXPECTED_SCALE]] [--guest-only] [--expect-quickack 0|1] [--expect-profiling 0|1]\n' "$0" >&2
    exit 2
}

guest_only=0
expect_quickack=""
expect_profiling=""
pos_count=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --guest-only)
            guest_only=1
            shift
            ;;
        --expect-quickack|--expect-profiling)
            [ "$#" -ge 2 ] || usage
            _opt="$1"
            _val="$2"
            shift 2
            case "$_val" in
                0|1) ;;
                *) printf 'invalid %s value: %s\n' "$_opt" "$_val" >&2; exit 2 ;;
            esac
            if [ "$_opt" = "--expect-quickack" ]; then
                expect_quickack="$_val"
            else
                expect_profiling="$_val"
            fi
            ;;
        --expect-quickack=*|--expect-profiling=*)
            _opt="${1%%=*}"
            _val="${1#*=}"
            case "$_val" in
                0|1) ;;
                *) printf 'invalid %s value: %s\n' "$_opt" "$_val" >&2; exit 2 ;;
            esac
            if [ "$_opt" = "--expect-quickack" ]; then
                expect_quickack="$_val"
            else
                expect_profiling="$_val"
            fi
            shift
            ;;
        --)
            shift
            while [ "$#" -gt 0 ]; do
                pos_count=$((pos_count + 1))
                case "$pos_count" in
                    1) pos1="$1" ;;
                    2) pos2="$1" ;;
                    3) pos3="$1" ;;
                    4) pos4="$1" ;;
                    5) pos5="$1" ;;
                    *) usage ;;
                esac
                shift
            done
            ;;
        --help|-h)
            usage
            ;;
        -*)
            printf 'unknown option: %s\n' "$1" >&2
            exit 2
            ;;
        *)
            pos_count=$((pos_count + 1))
            case "$pos_count" in
                1) pos1="$1" ;;
                2) pos2="$1" ;;
                3) pos3="$1" ;;
                4) pos4="$1" ;;
                5) pos5="$1" ;;
                *) usage ;;
            esac
            shift
            ;;
    esac
done
case "$pos_count" in
    2|3|4|5) ;;
    *) usage ;;
esac

case_input="$pos1"
log_file="$pos2"
expected_warmup="${pos3:-}"
expected_roi="${pos4:-}"
expected_scale="${pos5:-}"

fail() {
    printf 'POSTGRES_BENCHBASE_VALIDATION_FAILED case=%s: %s\n' "$case_input" "$*" >&2
    exit 1
}

case_lower=$(printf '%s' "$case_input" | tr '[:upper:]' '[:lower:]')
case "$case_lower" in
    smallbank|sibench|twitter|ycsb) ;;
    *) fail "unknown case" ;;
esac
if [ "$case_lower" = "smallbank" ]; then
    case_upper=SMALLBANK
elif [ "$case_lower" = "sibench" ]; then
    case_upper=SIBENCH
elif [ "$case_lower" = "twitter" ]; then
    case_upper=TWITTER
else
    case_upper=YCSB
fi
workload_id="ss-pg-${case_lower}"

if [ ! -s "$log_file" ]; then
    fail "log file is missing or empty: $log_file"
fi
for pair in "EXPECTED_WARMUP_TXNS:$expected_warmup" "EXPECTED_ROI_TXNS:$expected_roi"; do
    name="${pair%%:*}"
    value="${pair#*:}"
    if [ -n "$value" ]; then
        case "$value" in
            ''|*[!0-9]*|0) fail "$name must be a positive integer: $value" ;;
        esac
    fi
done
if [ -n "$expected_scale" ]; then
    case "$expected_scale" in
        ''|*[!0-9.]*|*.*.*|.*|*.) fail "EXPECTED_SCALE must be a positive decimal number: $expected_scale" ;;
    esac
fi

if [ -z "$expect_quickack" ]; then
    if [ "$case_lower" = "ycsb" ]; then
        expect_quickack=1
    else
        expect_quickack=0
    fi
fi

bb="${POSTGRES_BENCHBASE_BUSYBOX:-/usr/bin/busybox}"
if [ -x "$bb" ]; then
    awk_cmd="$bb awk"
else
    awk_cmd=awk
fi

$awk_cmd \
    -v case_lower="$case_lower" \
    -v case_upper="$case_upper" \
    -v workload_id="$workload_id" \
    -v expected_warmup="$expected_warmup" \
    -v expected_roi="$expected_roi" \
    -v expected_scale="$expected_scale" \
    -v guest_only="$guest_only" \
    -v expect_quickack="$expect_quickack" \
    -v expect_profiling="$expect_profiling" \
    -v warmup_prefix="PG_${case_upper}_WARMUP_DONE " \
    -v roi_prefix="PG_${case_upper}_ROI_SUMMARY " \
    -v failed_prefix="PG_${case_upper}_WORKLOAD_FAILED " \
    -v fatal_prefix="PG_${case_upper}_FATAL " \
    -v unexpected_prefix="PG_${case_upper}_UNEXPECTED_RETURN " \
    -v trap_error_prefix="PG_${case_upper}_TRAP_ERROR " \
    -v profiling_skipped_prefix="PG_${case_upper}_PROFILING_SKIPPED " '
BEGIN {
    show_count = 0
    warm_count = 0
    roi_count = 0
    table_count = 0
    mem_check_count = 0
    quickack_ok_count = 0
    profiling_skipped_count = 0
    trap_101_count = 0
    trap_0_count = 0
    start_profiling_count = 0
    good_trap_count = 0
    good_trap_line_no = 0
    warm_line_no = 0
    roi_line_no = 0
    line_no = 0
    bad = 0
    min_mem_required = 4194304
}

function die(msg) {
    print "VALIDATION_ERROR: " msg > "/dev/stderr"
    bad = 1
}

function is_uint(v) { return v != "" && v ~ /^[0-9]+$/ }
function is_num(v) { return v != "" && v ~ /^[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?$/ }

function first_token(s,   i, c) {
    i = 1
    while (i <= length(s) && substr(s, i, 1) <= " ") i++
    s = substr(s, i)
    i = 1
    while (i <= length(s)) {
        c = substr(s, i, 1)
        if (c == " " || c == "\t" || c == "\r" || c == "\n") break
        i++
    }
    return substr(s, 1, i - 1)
}

# Strict recursive JSON parser: full object, balanced delimiters, strings,
# numbers and literals, with no trailing garbage.
function jv_skip_ws(   c) {
    while (jv_pos <= jv_len) {
        c = substr(jv_s, jv_pos, 1)
        if (c == " " || c == "\t" || c == "\r" || c == "\n") jv_pos++
        else break
    }
}
function jv_peek() {
    if (jv_pos > jv_len) return ""
    return substr(jv_s, jv_pos, 1)
}
function jv_parse_string(   c, esc, start) {
    if (jv_peek() != "\"") return 0
    jv_pos++
    esc = 0
    while (jv_pos <= jv_len) {
        c = substr(jv_s, jv_pos, 1)
        jv_pos++
        if (esc) { esc = 0; continue }
        if (c == "\\") { esc = 1; continue }
        if (c == "\"") return 1
    }
    return 0
}
function jv_parse_number(   c, digits) {
    c = jv_peek()
    if (c == "-") { jv_pos++; c = jv_peek() }
    digits = 0
    while (jv_pos <= jv_len) {
        c = substr(jv_s, jv_pos, 1)
        if (c >= "0" && c <= "9") { jv_pos++; digits++ }
        else break
    }
    if (digits == 0) return 0
    if (jv_peek() == ".") {
        jv_pos++
        digits = 0
        while (jv_pos <= jv_len) {
            c = substr(jv_s, jv_pos, 1)
            if (c >= "0" && c <= "9") { jv_pos++; digits++ }
            else break
        }
        if (digits == 0) return 0
    }
    c = jv_peek()
    if (c == "e" || c == "E") {
        jv_pos++
        c = jv_peek()
        if (c == "+" || c == "-") jv_pos++
        digits = 0
        while (jv_pos <= jv_len) {
            c = substr(jv_s, jv_pos, 1)
            if (c >= "0" && c <= "9") { jv_pos++; digits++ }
            else break
        }
        if (digits == 0) return 0
    }
    return 1
}
function jv_parse_array(   c) {
    jv_pos++
    jv_skip_ws()
    if (jv_peek() == "]") { jv_pos++; return 1 }
    while (1) {
        if (!jv_parse_value()) return 0
        jv_skip_ws()
        c = jv_peek()
        if (c == ",") { jv_pos++; jv_skip_ws(); continue }
        if (c == "]") { jv_pos++; return 1 }
        return 0
    }
}
function jv_parse_object(   c) {
    jv_pos++
    jv_skip_ws()
    if (jv_peek() == "}") { jv_pos++; return 1 }
    while (1) {
        if (!jv_parse_string()) return 0
        jv_skip_ws()
        if (jv_peek() != ":") return 0
        jv_pos++
        jv_skip_ws()
        if (!jv_parse_value()) return 0
        jv_skip_ws()
        c = jv_peek()
        if (c == ",") { jv_pos++; jv_skip_ws(); continue }
        if (c == "}") { jv_pos++; return 1 }
        return 0
    }
}
function jv_parse_value(   c) {
    jv_skip_ws()
    c = jv_peek()
    if (c == "{") return jv_parse_object()
    if (c == "[") return jv_parse_array()
    if (c == "\"") return jv_parse_string()
    if (c == "-" || (c >= "0" && c <= "9")) return jv_parse_number()
    if (substr(jv_s, jv_pos, 4) == "true") { jv_pos += 4; return 1 }
    if (substr(jv_s, jv_pos, 4) == "null") { jv_pos += 4; return 1 }
    if (substr(jv_s, jv_pos, 5) == "false") { jv_pos += 5; return 1 }
    return 0
}
function is_valid_json(s,   ok) {
    jv_s = s
    jv_len = length(s)
    jv_pos = 1
    jv_skip_ws()
    if (jv_peek() != "{") return 0
    ok = jv_parse_value()
    if (!ok) return 0
    jv_skip_ws()
    return jv_pos == jv_len + 1
}

# Locate the value start of a top-level (depth-1) object key.
function json_top_level_value_start(obj, key,   len, i, ch, depth, instr, esc, p, s, q, c2, esc2, v) {
    len = length(obj)
    depth = 0
    instr = 0
    esc = 0
    for (i = 1; i <= len; i++) {
        ch = substr(obj, i, 1)
        if (instr) {
            if (esc) { esc = 0; continue }
            if (ch == "\\") { esc = 1; continue }
            if (ch == "\"") instr = 0
            continue
        }
        if (ch == "\"") {
            if (depth == 1) {
                p = i + 1
                s = ""
                esc2 = 0
                while (p <= len) {
                    c2 = substr(obj, p, 1)
                    if (esc2) { s = s c2; esc2 = 0; p++; continue }
                    if (c2 == "\\") { esc2 = 1; p++; continue }
                    if (c2 == "\"") break
                    s = s c2
                    p++
                }
                q = p + 1
                while (q <= len) {
                    c2 = substr(obj, q, 1)
                    if (c2 == " " || c2 == "\t" || c2 == "\r" || c2 == "\n") q++
                    else break
                }
                if (p <= len && s == key && substr(obj, q, 1) == ":") {
                    v = q + 1
                    while (v <= len) {
                        c2 = substr(obj, v, 1)
                        if (c2 == " " || c2 == "\t" || c2 == "\r" || c2 == "\n") v++
                        else break
                    }
                    return v
                }
                i = p
                continue
            }
            instr = 1
            continue
        }
        if (ch == "{" || ch == "[") depth++
        else if (ch == "}" || ch == "]") depth--
    }
    return 0
}

function json_string(line, key,   st, len, ch, out, esc, i) {
    st = json_top_level_value_start(line, key)
    if (st == 0) return ""
    if (substr(line, st, 1) != "\"") return ""
    len = length(line)
    out = ""
    esc = 0
    for (i = st + 1; i <= len; i++) {
        ch = substr(line, i, 1)
        if (esc) { out = out ch; esc = 0; continue }
        if (ch == "\\") { esc = 1; continue }
        if (ch == "\"") return out
        out = out ch
    }
    return ""
}

function json_number(line, key,   st, rest, tok, nxt) {
    st = json_top_level_value_start(line, key)
    if (st == 0) return ""
    rest = substr(line, st)
    if (!match(rest, /^-?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?/)) return ""
    if (RSTART != 1) return ""
    tok = substr(rest, RSTART, RLENGTH)
    nxt = substr(rest, RLENGTH + 1, 1)
    if (nxt != "" && nxt != "," && nxt != "}" && nxt != "]" &&
        nxt != " " && nxt != "\t" && nxt != "\r" && nxt != "\n") return ""
    return tok
}

function json_has_key(line, key) {
    return json_top_level_value_start(line, key) > 0
}

function extract_object(line, key,   st, len, i, ch, depth, out) {
    st = json_top_level_value_start(line, key)
    if (st == 0) return ""
    if (substr(line, st, 1) != "{") return ""
    len = length(line)
    depth = 0
    out = ""
    for (i = st; i <= len; i++) {
        ch = substr(line, i, 1)
        out = out ch
        if (ch == "{") depth++
        else if (ch == "}") {
            depth--
            if (depth == 0) return out
        }
    }
    return ""
}

function sum_object_key(obj, key,   pat, rest, total, tok) {
    total = 0
    pat = "\"" key "\"[[:space:]]*:[[:space:]]*"
    while (match(obj, pat)) {
        rest = substr(obj, RSTART + RLENGTH)
        if (!match(rest, /^[0-9]+/)) return -1
        tok = substr(rest, RSTART, RLENGTH)
        total += tok + 0
        obj = substr(rest, RLENGTH + 1)
    }
    return total
}

function require_uint(line, key, label,   v) {
    if (!json_has_key(line, key)) {
        die(label " missing required key: " key)
        return -1
    }
    v = json_number(line, key)
    if (!is_uint(v)) {
        die(label " invalid unsigned integer for " key)
        return -1
    }
    return v + 0
}

function require_num(line, key, label,   v) {
    if (!json_has_key(line, key)) {
        die(label " missing required key: " key)
        return -1
    }
    v = json_number(line, key)
    if (!is_num(v)) {
        die(label " invalid number for " key)
        return -1
    }
    return v + 0
}

function check_required_keys(line, label, keys, n,   i, k, missing) {
    missing = ""
    for (i = 1; i <= n; i++) {
        k = keys[i]
        if (k == "") continue
        if (!json_has_key(line, k)) {
            if (missing == "") missing = k
            else missing = missing "," k
        }
    }
    if (missing != "") die(label " missing required keys: " missing)
}

function check_half(half_obj, label, expected_txns,   txns, ok, aborted, rows_total, empty_count, hr, er, elapsed, by_txn, sum_c, sum_ok, sum_ab) {
    if (half_obj == "") {
        die(label " object is missing")
        return
    }
    if (!is_valid_json(half_obj)) {
        die(label " object is not valid JSON")
        return
    }
    txns = require_uint(half_obj, "txns", label)
    ok = require_uint(half_obj, "ok", label)
    aborted = require_uint(half_obj, "user_aborts", label)
    rows_total = require_uint(half_obj, "rows_total", label)
    empty_count = require_uint(half_obj, "empty_count", label)
    hr = require_num(half_obj, "hit_ratio", label)
    er = require_num(half_obj, "empty_ratio", label)
    elapsed = require_uint(half_obj, "elapsed_ms", label)
    if (bad) return
    if (hr < 0 || hr > 1 || er < 0 || er > 1) die(label " ratios outside [0,1]")
    if (ok + aborted != txns) die(label " ok+user_aborts != txns")
    if (txns != expected_txns) die(label " txns=" txns " expected=" expected_txns)
    if (empty_count > ok) die(label " empty_count exceeds ok")
    if (label == "first_half") {
        half1_txns = txns
        half1_ok = ok
        half1_ab = aborted
    } else {
        half2_txns = txns
        half2_ok = ok
        half2_ab = aborted
    }
    by_txn = extract_object(half_obj, "by_txn")
    if (by_txn == "") {
        die(label " by_txn object is missing")
    } else if (!is_valid_json(by_txn)) {
        die(label " by_txn object is not valid JSON")
    } else {
        sum_c = sum_object_key(by_txn, "count")
        sum_ok = sum_object_key(by_txn, "ok")
        sum_ab = sum_object_key(by_txn, "user_aborts")
        if (sum_c < 0 || sum_ok < 0 || sum_ab < 0) {
            die(label " by_txn contains malformed counts")
        } else {
            if (sum_c != txns) die(label " by_txn count sum=" sum_c " differs from txns=" txns)
            if (sum_ok != ok) die(label " by_txn ok sum=" sum_ok " differs from ok=" ok)
            if (sum_ab != aborted) die(label " by_txn abort sum=" sum_ab " differs from user_aborts=" aborted)
        }
    }
}

function check_txn_stats(txn_obj, expected_txns, expected_ok, expected_aborts,   sum_c, sum_ok, sum_ab, req) {
    if (txn_obj == "") {
        die("ROI_SUMMARY txn_stats object is missing")
        return
    }
    if (!is_valid_json(txn_obj)) {
        die("ROI_SUMMARY txn_stats object is not valid JSON")
        return
    }
    sum_c = sum_object_key(txn_obj, "count")
    sum_ok = sum_object_key(txn_obj, "ok")
    sum_ab = sum_object_key(txn_obj, "user_aborts")
    if (sum_c < 0 || sum_ok < 0 || sum_ab < 0) {
        die("ROI_SUMMARY txn_stats contains malformed counters")
        return
    }
    if (sum_c != expected_txns) die("txn_stats count sum=" sum_c " differs from roi_txns=" expected_txns)
    if (sum_ok != expected_ok) die("txn_stats ok sum=" sum_ok " differs from measure_ok=" expected_ok)
    if (sum_ab != expected_aborts) die("txn_stats abort sum=" sum_ab " differs from measure_user_aborts=" expected_aborts)
    req = "txn_stats missing one of count/ok/user_aborts/rows_total/empty_count/hit_count/hit_ratio/empty_ratio"
    if (!match(txn_obj, /"count"[[:space:]]*:[[:space:]]*[0-9]+/) ||
        !match(txn_obj, /"ok"[[:space:]]*:[[:space:]]*[0-9]+/) ||
        !match(txn_obj, /"user_aborts"[[:space:]]*:[[:space:]]*[0-9]+/) ||
        !match(txn_obj, /"rows_total"[[:space:]]*:[[:space:]]*[0-9]+/) ||
        !match(txn_obj, /"empty_count"[[:space:]]*:[[:space:]]*[0-9]+/) ||
        !match(txn_obj, /"hit_count"[[:space:]]*:[[:space:]]*[0-9]+/) ||
        !match(txn_obj, /"hit_ratio"[[:space:]]*:[[:space:]]*[0-9]+/) ||
        !match(txn_obj, /"empty_ratio"[[:space:]]*:[[:space:]]*[0-9]+/)) {
        die(req)
    }
}

function validate_mem_check(payload, lineno,   wl, stage, avail, minavail, used, total, pct, maxpct, wal, walonly, maxwal) {
    if (!is_valid_json(payload)) {
        die("PG_MEM_CHECK line " lineno " is not valid/closed JSON")
        return
    }
    wl = json_string(payload, "workload")
    if (wl != workload_id) die("PG_MEM_CHECK workload=" wl " expected=" workload_id)
    stage = json_string(payload, "stage")
    if (stage == "") die("PG_MEM_CHECK stage is missing")
    avail = require_uint(payload, "mem_available_kib", "PG_MEM_CHECK")
    minavail = require_uint(payload, "min_mem_available_kib", "PG_MEM_CHECK")
    used = require_uint(payload, "work_used_kib", "PG_MEM_CHECK")
    total = require_uint(payload, "work_total_kib", "PG_MEM_CHECK")
    pct = require_num(payload, "work_used_pct", "PG_MEM_CHECK")
    maxpct = require_num(payload, "max_work_used_pct", "PG_MEM_CHECK")
    wal = require_uint(payload, "pgdata_wal_kib", "PG_MEM_CHECK")
    walonly = require_uint(payload, "pg_wal_only_kib", "PG_MEM_CHECK")
    maxwal = require_uint(payload, "max_pgdata_wal_kib", "PG_MEM_CHECK")
    if (bad) return
    if (avail < min_mem_required) die("PG_MEM_CHECK mem_available_kib=" avail " below 4 GiB floor")
    if (minavail < min_mem_required) die("PG_MEM_CHECK min_mem_available_kib=" minavail " below 4 GiB floor")
    if (minavail > avail) die("PG_MEM_CHECK min_mem_available_kib exceeds mem_available_kib")
    if (total <= 0 || used > total) die("PG_MEM_CHECK work usage counters inconsistent")
    if (pct < 0 || pct > 100 || maxpct < 0 || maxpct > 100 || maxpct < pct) die("PG_MEM_CHECK work_used_pct inconsistent")
    if (maxwal < wal) die("PG_MEM_CHECK max_pgdata_wal_kib < pgdata_wal_kib")
    if (walonly > wal) die("PG_MEM_CHECK pg_wal_only_kib > pgdata_wal_kib")
}

function line_has_token(line, token,   n, toks, i) {
    n = split(line, toks, " ")
    for (i = 2; i <= n; i++) {
        if (toks[i] == token) return 1
    }
    return 0
}

function validate_quickack_line(line) {
    if (!line_has_token(line, "autocork=0") ||
        !line_has_token(line, "lowlat=1") ||
        !line_has_token(line, "modrcv=0") ||
        !line_has_token(line, "rmem=4096,8388608,16777216") ||
        !line_has_token(line, "wmem=4096,8388608,16777216") ||
        !line_has_token(line, "rmem_default=8388608") ||
        !line_has_token(line, "wmem_default=8388608") ||
        !line_has_token(line, "slowstart=0") ||
        !line_has_token(line, "route_127_0_0_1=1") ||
        !line_has_token(line, "route_127_0_0_0_8=1") ||
        !line_has_token(line, "initcwnd=64") ||
        !line_has_token(line, "initrwnd=64")) {
        die("PG_LO_QUICKACK_OK payload is missing or has mismatched required fields")
    }
}

function validate_table_counts(line,   c_case, c_scale, scale_num, expected, expected_u, expected_t, accounts, savings, checking, sitest, min_id, max_id, users, tweets, followers, follows, usertable, min_k, max_k) {
    if (!is_valid_json(line)) {
        die("PG_TABLE_COUNTS is not valid/closed JSON")
        return
    }
    c_case = json_string(line, "case")
    if (c_case != case_upper) die("PG_TABLE_COUNTS case=" c_case " expected=" case_upper)
    c_scale = json_string(line, "scale")
    scale_num = expected_scale
    if (!is_num(scale_num) || (scale_num + 0) <= 0) {
        die("invalid EXPECTED_SCALE: " expected_scale)
        return
    }
    if (c_scale == "") {
        die("PG_TABLE_COUNTS scale is missing")
        return
    }
    if (!is_num(c_scale) || (c_scale + 0) != (scale_num + 0)) {
        die("PG_TABLE_COUNTS scale=" c_scale " expected=" scale_num)
        return
    }
    if (case_lower == "smallbank") {
        expected = int(1000000 * (scale_num + 0) + 0.5)
        accounts = require_uint(line, "accounts", "PG_TABLE_COUNTS")
        savings = require_uint(line, "savings", "PG_TABLE_COUNTS")
        checking = require_uint(line, "checking", "PG_TABLE_COUNTS")
        if (bad) return
        if (accounts != expected || savings != expected || checking != expected) {
            die("SMALLBANK table counts mismatch (expected " expected " each)")
        }
    } else if (case_lower == "sibench") {
        expected = int(10 * (scale_num + 0) + 0.5)
        sitest = require_uint(line, "sitest", "PG_TABLE_COUNTS")
        min_id = require_uint(line, "sitest_min_id", "PG_TABLE_COUNTS")
        max_id = require_uint(line, "sitest_max_id", "PG_TABLE_COUNTS")
        if (bad) return
        if (sitest != expected || min_id != 1 || max_id != expected) {
            die("SIBENCH table counts mismatch (expected " expected " rows, ids 1.." expected ")")
        }
    } else if (case_lower == "twitter") {
        expected_u = int(500 * (scale_num + 0) + 0.5)
        expected_t = int(20000 * (scale_num + 0) + 0.5)
        users = require_uint(line, "user_profiles", "PG_TABLE_COUNTS")
        tweets = require_uint(line, "tweets", "PG_TABLE_COUNTS")
        followers = require_uint(line, "followers", "PG_TABLE_COUNTS")
        follows = require_uint(line, "follows", "PG_TABLE_COUNTS")
        if (bad) return
        if (users != expected_u || tweets != expected_t || followers <= 0 || follows <= 0) {
            die("TWITTER table counts mismatch")
        }
    } else if (case_lower == "ycsb") {
        expected = int(1000 * (scale_num + 0) + 0.5)
        usertable = require_uint(line, "usertable", "PG_TABLE_COUNTS")
        min_k = require_uint(line, "usertable_min_ycsb_key", "PG_TABLE_COUNTS")
        max_k = require_uint(line, "usertable_max_ycsb_key", "PG_TABLE_COUNTS")
        if (bad) return
        if (usertable != expected || min_k != 0 || max_k != expected - 1) {
            die("YCSB table counts mismatch (expected " expected " rows, keys 0.." expected - 1 ")")
        }
    }
}

{
    line_no++
    line = $0
    gsub(/\033\[[0-9;]*m/, "", line)
    gsub(/\r/, "", line)

    # NEMU trap/exit integrity: reject BAD TRAP, non-zero trap code/halt,
    # unexpected trap cases and bad exit state in both validation modes.
    if (index(line, "BAD TRAP") > 0 || index(line, "HIT CRITICAL ERROR") > 0 || index(line, "NEMU exit with bad state") > 0) {
        die("log contains NEMU failure marker: " substr(line, 1, 160))
    }
    if (index(line, "trap code:") > 0) {
        p = index(line, "trap code:")
        tok = first_token(substr(line, p + length("trap code:")))
        if (tok != "0") die("log contains non-zero trap code: " substr(line, 1, 160))
    }
    if (index(line, "nemu_trap case ") > 0) {
        p = index(line, "nemu_trap case ")
        tok = first_token(substr(line, p + length("nemu_trap case ")))
        if (tok == "101") trap_101_count++
        else if (tok == "0") trap_0_count++
        else die("log contains unexpected nemu_trap case: " tok)
    }
    if (index(line, "Start profiling") > 0) start_profiling_count++
    if (index(line, "HIT GOOD TRAP") > 0) {
        good_trap_count++
        good_trap_line_no = line_no
    }
    if (index(line, "halt ret:") > 0) {
        p = index(line, "halt ret:")
        tok = first_token(substr(line, p + length("halt ret:")))
        if (tok != "0") die("log contains non-zero halt ret: " tok)
    }

    if (index(line, "PG_LO_QUICKACK_FAILED ") == 1) {
        die("log contains PG_LO_QUICKACK_FAILED")
    }
    if (index(line, "PG_SHOW_CHECK_FAILED") == 1 || index(line, "PG_TABLE_CHECK_FAILED") == 1 || index(line, "PG_MEM_FLOOR_FAILED") == 1 || index(line, "PG_VERSION_ERROR") == 1) {
        die("log contains failure marker: " line)
    }
    if (index(line, failed_prefix) == 1 || index(line, fatal_prefix) == 1 || index(line, unexpected_prefix) == 1 || index(line, trap_error_prefix) == 1) {
        die("log contains failure marker: " substr(line, 1, 120))
    }
    if (index(line, "FATAL") > 0) {
        die("log contains FATAL marker: " substr(line, 1, 120))
    }
    if (index(line, "PG_MEM_LOW_WATERMARK ") == 1) {
        die("log contains PG_MEM_LOW_WATERMARK")
    }

    if (index(line, "PG_SHOW_CHECK ") == 1) {
        show_count++
        show_line = substr(line, length("PG_SHOW_CHECK ") + 1)
        if (!is_valid_json(show_line)) die("PG_SHOW_CHECK payload is not valid/closed JSON")
    }
    if (index(line, "PG_MEM_CHECK ") == 1) {
        mem_check_count++
        validate_mem_check(substr(line, length("PG_MEM_CHECK ") + 1), line_no)
    }
    if (index(line, "PG_TABLE_COUNTS ") == 1) {
        table_count++
        table_line = substr(line, length("PG_TABLE_COUNTS ") + 1)
        if (!is_valid_json(table_line)) die("PG_TABLE_COUNTS payload is not valid/closed JSON")
    }
    if (index(line, warmup_prefix) == 1) {
        warm_count++
        warm_line_no = line_no
        warm_line = substr(line, length(warmup_prefix) + 1)
        if (!is_valid_json(warm_line)) die("WARMUP_DONE payload is not valid/closed JSON")
    }
    if (index(line, roi_prefix) == 1) {
        roi_count++
        roi_line_no = line_no
        roi_line = substr(line, length(roi_prefix) + 1)
        if (!is_valid_json(roi_line)) die("ROI_SUMMARY payload is not valid/closed JSON")
    }
    if (index(line, profiling_skipped_prefix) == 1) {
        profiling_skipped_count++
        if (line != profiling_skipped_prefix "workload=" workload_id) {
            die("PROFILING_SKIPPED marker mismatch: " substr(line, 1, 120))
        }
    }
    if (index(line, "PG_LO_QUICKACK_OK ") == 1) {
        quickack_ok_count++
        validate_quickack_line(line)
    }
}

END {
    if (bad) exit 1
    if (show_count != 1) {
        die("expected exactly 1 PG_SHOW_CHECK line, got " show_count)
    }
    if (warm_count != 1) {
        die("expected exactly 1 " case_upper "_WARMUP_DONE line, got " warm_count)
    }
    if (roi_count != 1) {
        die("expected exactly 1 " case_upper "_ROI_SUMMARY line, got " roi_count)
    }
    if (guest_only != 1) {
        if (good_trap_count != 1) {
            die("expected exactly 1 HIT GOOD TRAP line in complete NEMU log, got " good_trap_count)
        } else if (roi_line_no == 0 || good_trap_line_no <= roi_line_no) {
            die("HIT GOOD TRAP must follow ROI_SUMMARY (truncated log)")
        }
    }
    if (bad) exit 1

    # PG_SHOW_CHECK strict verification
    if (json_string(show_line, "stage") != "run") die("PG_SHOW_CHECK stage != run")
    if (json_string(show_line, "workload") != workload_id) die("PG_SHOW_CHECK workload mismatch")
    if (json_string(show_line, "wal_level") != "minimal") die("PG_SHOW_CHECK wal_level != minimal")
    if (json_string(show_line, "max_wal_senders") != "0") die("PG_SHOW_CHECK max_wal_senders != 0")
    if (json_string(show_line, "archive_mode") != "off") die("PG_SHOW_CHECK archive_mode != off")
    if (json_string(show_line, "shared_buffers") != "512MB") die("PG_SHOW_CHECK shared_buffers != 512MB")
    if (json_string(show_line, "jit") != "off") die("PG_SHOW_CHECK jit != off")

    if (mem_check_count < 1) die("expected at least 1 PG_MEM_CHECK line, got 0")

    # WARMUP_DONE strict verification
    split("workload case warmup_txns warmup_ok warmup_user_aborts failed_requests internal_retries pg_blks_hit pg_blks_read pg_cache_hit_ratio gc_count gc_time_ms mem_available_kib min_mem_available_kib work_used_pct max_work_used_pct pgdata_wal_kib max_pgdata_wal_kib warmup_first_half_ms warmup_second_half_ms", warm_keys, " ")
    check_required_keys(warm_line, "WARMUP_DONE", warm_keys, 20)
    if (json_string(warm_line, "workload") != workload_id) die("WARMUP_DONE workload mismatch")
    if (json_string(warm_line, "case") != case_upper) die("WARMUP_DONE case mismatch")
    w_target = require_uint(warm_line, "warmup_txns", "WARMUP_DONE")
    w_ok = require_uint(warm_line, "warmup_ok", "WARMUP_DONE")
    w_ab = require_uint(warm_line, "warmup_user_aborts", "WARMUP_DONE")
    w_failed = require_uint(warm_line, "failed_requests", "WARMUP_DONE")
    w_retries = require_uint(warm_line, "internal_retries", "WARMUP_DONE")
    w_hit = require_uint(warm_line, "pg_blks_hit", "WARMUP_DONE")
    w_read = require_uint(warm_line, "pg_blks_read", "WARMUP_DONE")
    w_ratio = require_num(warm_line, "pg_cache_hit_ratio", "WARMUP_DONE")
    w_gc_count = require_uint(warm_line, "gc_count", "WARMUP_DONE")
    w_gc_ms = require_uint(warm_line, "gc_time_ms", "WARMUP_DONE")
    w_memavail = require_uint(warm_line, "mem_available_kib", "WARMUP_DONE")
    w_minmem = require_uint(warm_line, "min_mem_available_kib", "WARMUP_DONE")
    w_used = require_num(warm_line, "work_used_pct", "WARMUP_DONE")
    w_maxused = require_num(warm_line, "max_work_used_pct", "WARMUP_DONE")
    w_wal = require_uint(warm_line, "pgdata_wal_kib", "WARMUP_DONE")
    w_maxwal = require_uint(warm_line, "max_pgdata_wal_kib", "WARMUP_DONE")
    w_first = require_uint(warm_line, "warmup_first_half_ms", "WARMUP_DONE")
    w_second = require_uint(warm_line, "warmup_second_half_ms", "WARMUP_DONE")
    if (bad) exit 1
    if (w_target <= 0) die("WARMUP_DONE warmup_txns invalid")
    if (w_ok <= 0) die("WARMUP_DONE warmup_ok must be positive")
    if (w_failed != 0) die("WARMUP_DONE failed_requests must be 0")
    if (w_ok + w_ab != w_target) die("WARMUP_DONE warmup_ok+warmup_user_aborts != warmup_txns")
    if (case_lower != "smallbank" && w_ab != 0) die("WARMUP_DONE unexpected user aborts for " case_lower)
    if (w_minmem < min_mem_required) die("WARMUP_DONE min_mem_available_kib below 4 GiB floor")
    if (w_memavail < w_minmem) die("WARMUP_DONE mem_available_kib below min_mem_available_kib")
    if (w_ratio < 0 || w_ratio > 1) die("WARMUP_DONE pg_cache_hit_ratio outside [0,1]")
    if (w_used < 0 || w_used > 100 || w_maxused < w_used || w_maxused > 100) die("WARMUP_DONE work_used_pct inconsistent")
    if (w_maxwal < w_wal) die("WARMUP_DONE max_pgdata_wal_kib < pgdata_wal_kib")
    if (expected_warmup != "" && w_target != (expected_warmup + 0)) die("WARMUP_DONE warmup_txns=" w_target " expected=" expected_warmup)

    # ROI_SUMMARY strict verification
    split("workload case roi_txns measure_ok measure_user_aborts failed_requests internal_retries pg_blks_hit pg_blks_read pg_cache_hit_ratio gc_count gc_time_ms mem_available_kib min_mem_available_kib work_used_pct max_work_used_pct pgdata_wal_kib max_pgdata_wal_kib half_stats txn_stats", roi_keys, " ")
    check_required_keys(roi_line, "ROI_SUMMARY", roi_keys, 20)
    if (json_string(roi_line, "workload") != workload_id) die("ROI_SUMMARY workload mismatch")
    if (json_string(roi_line, "case") != case_upper) die("ROI_SUMMARY case mismatch")
    r_target = require_uint(roi_line, "roi_txns", "ROI_SUMMARY")
    r_ok = require_uint(roi_line, "measure_ok", "ROI_SUMMARY")
    r_ab = require_uint(roi_line, "measure_user_aborts", "ROI_SUMMARY")
    r_failed = require_uint(roi_line, "failed_requests", "ROI_SUMMARY")
    r_retries = require_uint(roi_line, "internal_retries", "ROI_SUMMARY")
    r_hit = require_uint(roi_line, "pg_blks_hit", "ROI_SUMMARY")
    r_read = require_uint(roi_line, "pg_blks_read", "ROI_SUMMARY")
    r_ratio = require_num(roi_line, "pg_cache_hit_ratio", "ROI_SUMMARY")
    r_gc_count = require_uint(roi_line, "gc_count", "ROI_SUMMARY")
    r_gc_ms = require_uint(roi_line, "gc_time_ms", "ROI_SUMMARY")
    r_memavail = require_uint(roi_line, "mem_available_kib", "ROI_SUMMARY")
    r_minmem = require_uint(roi_line, "min_mem_available_kib", "ROI_SUMMARY")
    r_used = require_num(roi_line, "work_used_pct", "ROI_SUMMARY")
    r_maxused = require_num(roi_line, "max_work_used_pct", "ROI_SUMMARY")
    r_wal = require_uint(roi_line, "pgdata_wal_kib", "ROI_SUMMARY")
    r_maxwal = require_uint(roi_line, "max_pgdata_wal_kib", "ROI_SUMMARY")
    if (bad) exit 1
    if (r_target <= 0) die("ROI_SUMMARY roi_txns invalid")
    if (r_ok <= 0) die("ROI_SUMMARY measure_ok must be positive")
    if (r_failed != 0) die("ROI_SUMMARY failed_requests must be 0")
    if (r_ok + r_ab != r_target) die("ROI_SUMMARY measure_ok+measure_user_aborts != roi_txns")
    if (case_lower != "smallbank") {
        if (r_ab != 0) die("ROI_SUMMARY unexpected user aborts for " case_lower)
    } else {
        if (r_ab * 20 > r_ok) die("ROI_SUMMARY SmallBank user aborts exceed 5% of successful requests")
    }
    if (r_minmem < min_mem_required) die("ROI_SUMMARY min_mem_available_kib below 4 GiB floor")
    if (r_memavail < r_minmem) die("ROI_SUMMARY mem_available_kib below min_mem_available_kib")
    if (r_ratio < 0 || r_ratio > 1) die("ROI_SUMMARY pg_cache_hit_ratio outside [0,1]")
    if (r_used < 0 || r_used > 100 || r_maxused < r_used || r_maxused > 100) die("ROI_SUMMARY work_used_pct inconsistent")
    if (r_maxwal < r_wal) die("ROI_SUMMARY max_pgdata_wal_kib < pgdata_wal_kib")
    if (expected_roi != "" && r_target != (expected_roi + 0)) die("ROI_SUMMARY roi_txns=" r_target " expected=" expected_roi)

    half_obj = extract_object(roi_line, "half_stats")
    if (half_obj == "") die("ROI_SUMMARY half_stats object is missing")
    else if (!is_valid_json(half_obj)) die("ROI_SUMMARY half_stats object is not valid JSON")
    else {
        first_obj = extract_object(half_obj, "first_half")
        second_obj = extract_object(half_obj, "second_half")
        exp_first = int(r_target / 2)
        check_half(first_obj, "first_half", exp_first)
        check_half(second_obj, "second_half", r_target - exp_first)
        if (bad) exit 1
        if (half1_ok + half2_ok != r_ok) die("half_stats ok sum differs from measure_ok")
        if (half1_ab + half2_ab != r_ab) die("half_stats user_aborts sum differs from measure_user_aborts")
        if (half1_txns + half2_txns != r_target) die("half_stats txns sum differs from roi_txns")
    }

    txn_obj = extract_object(roi_line, "txn_stats")
    check_txn_stats(txn_obj, r_target, r_ok, r_ab)
    if (bad) exit 1

    if (trap_101_count > 1 || start_profiling_count > 1) die("log contains multiple profiling start events")
    if (expect_profiling != "") {
        if (expect_profiling == "1") {
            if (profiling_skipped_count != 0) die("expected profiling=1 but found PROFILING_SKIPPED marker")
            if (guest_only != 1 && (trap_101_count != 1 || start_profiling_count != 1)) {
                die("expected exactly 1 profiling start event for profiling=1, got trap101=" trap_101_count " start=" start_profiling_count)
            }
        } else {
            if (profiling_skipped_count != 1) die("expected profiling=0 with exactly 1 PROFILING_SKIPPED marker, got " profiling_skipped_count)
            if (guest_only != 1 && (trap_101_count != 0 || start_profiling_count != 0)) {
                die("profiling=0 log contains profiling start event(s)")
            }
        }
    } else {
        if (profiling_skipped_count > 1) die("duplicate PROFILING_SKIPPED markers")
        if (profiling_skipped_count == 1) {
            if (guest_only != 1 && (trap_101_count != 0 || start_profiling_count != 0)) {
                die("PROFILING_SKIPPED marker inconsistent with NEMU profiling start events")
            }
        } else {
            if (guest_only != 1 && (trap_101_count != 1 || start_profiling_count != 1)) {
                die("missing profiling start event(s): trap101=" trap_101_count " start=" start_profiling_count)
            }
        }
    }

    if (expect_quickack == "1") {
        if (quickack_ok_count != 1) die("expected exactly 1 valid PG_LO_QUICKACK_OK line, got " quickack_ok_count)
    } else {
        if (quickack_ok_count != 0) die("unexpected PG_LO_QUICKACK_OK line for quickack=0")
    }

    if (expected_scale != "") {
        if (table_count != 1) {
            die("expected exactly 1 PG_TABLE_COUNTS line for scale validation, got " table_count)
        } else {
            validate_table_counts(table_line)
        }
    }

    if (bad) exit 1
    printf "POSTGRES_BENCHBASE_VALIDATED case=%s warmup_txns=%s warmup_ok=%s roi_txns=%s measure_ok=%s measure_user_aborts=%s failed_requests=0 min_mem_available_kib=%s\n", case_lower, w_target, w_ok, r_target, r_ok, r_ab, r_minmem
}
' "$log_file" || fail "console log marker verification failed"
