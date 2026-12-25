# Verify a single-benchmark Renaissance format 6 JSON report, including strict
# bracket/string completeness so truncated JSON cannot pass.
# Required variables: target, warmups, repetitions, requests, short_repeats,
# mutator_repeats.
BEGIN {
    version = 0
    benchmark_blocks = 0
    active = 0
    seen = 0
    normal = 0
    bad = 0
    elapsed = 0
    depth = 0
    in_string = 0
    escaped = 0
    started = 0
    root_object = 0
    root_closed = 0
    root_count = 0
    syntax_bad = 0
    trailing_garbage = 0
    if (target == "" || warmups < 0 || repetitions <= warmups) {
        exit 2
    }
}
{
    count = length($0)
    for (i = 1; i <= count; i++) {
        c = substr($0, i, 1)
        if (in_string) {
            if (escaped) {
                escaped = 0
            } else if (c == "\\") {
                escaped = 1
            } else if (c == "\"") {
                in_string = 0
            }
            continue
        }
        if (c == "\"") {
            in_string = 1
            if (depth == 0) {
                trailing_garbage = 1
            }
            continue
        }
        if (c == "{" || c == "[") {
            if (depth == 0) {
                if (started || root_closed) {
                    trailing_garbage = 1
                }
                started = 1
                root_object = (c == "{")
                if (c != "{") {
                    syntax_bad = 1
                }
            }
            depth++
            stack[depth] = c
        } else if (c == "}" || c == "]") {
            expected = (c == "}") ? "{" : "["
            if (depth == 0 || stack[depth] != expected) {
                syntax_bad = 1
            } else {
                depth--
            }
            if (depth == 0) {
                if (!started || root_closed) {
                    syntax_bad = 1
                }
                root_closed = 1
                root_count++
            }
        } else if (c == " " || c == "\t" || c == "\r" || c == "\n") {
            # Whitespace outside strings is allowed.
        } else if (depth == 0) {
            if (!started || root_closed) {
                trailing_garbage = 1
            } else {
                syntax_bad = 1
            }
        }
    }
}
$0 ~ /^  "format_version": 6[, ]*$/ { version++; next }
$0 == "    \"" target "\": {" { benchmark_blocks++; active = 1; next }
active && $0 ~ /^    \}[, ]*$/ { active = 0; next }
active && $0 ~ /^[ ]*"duration_ns": [0-9]+[, ]*$/ {
    value = $2
    sub(/,$/, "", value)
    if (value <= 0) {
        bad++
    }
    durations[++seen] = value
    if (seen > warmups) {
        elapsed += value
    }
    next
}
active && $0 ~ /^[ ]*"termination": "normal"[, ]*$/ { normal++; next }
END {
    measured = repetitions - warmups
    if (version != 1 || benchmark_blocks != 1 || normal != 1 ||
            seen != repetitions || measured < 1 || bad || elapsed <= 0) {
        exit 1
    }
    if (syntax_bad || trailing_garbage || depth != 0 || !started ||
            !root_object || !root_closed || root_count != 1 ||
            in_string || escaped) {
        exit 1
    }
    if (target == "finagle-http" || target == "finagle-chirper") {
        if (requests < 1) {
            exit 1
        }
        ok_requests = measured * requests
    } else if (target == "neo4j-analytics") {
        if (short_repeats < 1 || mutator_repeats < 1) {
            exit 1
        }
        # The one-worker class lists contain 8 long, 5 short and 3 mutation queries.
        ok_requests = measured * (8 + 5 * short_repeats + 3 * mutator_repeats)
    } else {
        ok_requests = measured
    }
    for (i = 1; i <= seen; i++) {
        printf "RENAISSANCE_RESULT benchmark=%s iteration=%d duration_ns=%.0f\n", target, i, durations[i]
    }
    printf "RENAISSANCE_ROI_END\n"
    if (target == "finagle-chirper") {
        printf "RENAISSANCE_SUMMARY benchmark=finagle-chirper warmup_reps=%d total_reps=%d request_count_per_client=%d ok_requests_lower_bound=%.0f failed_requests=0 elapsed_ns=%.0f throughput_requests_per_sec_lower_bound=%.9f\n", \
            warmups, repetitions, requests, ok_requests, elapsed, 1e9 * ok_requests / elapsed
    } else {
        printf "RENAISSANCE_SUMMARY benchmark=%s warmup_reps=%d total_reps=%d requests_per_rep=%d ok_requests=%.0f failed_requests=0 elapsed_ns=%.0f throughput_ops_per_sec=%.9f\n", \
            target, warmups, repetitions, requests, ok_requests, elapsed, 1e9 * ok_requests / elapsed
    }
}
