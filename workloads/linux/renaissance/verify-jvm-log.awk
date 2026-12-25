# Verify the captured JVM console and -Xlog:library=info evidence.
# Required variables: case_name, jdk_lib, jna_path.
BEGIN {
    loaded = 0
    jna_loads = 0
    failed = 0
    if (case_name == "") {
        print "JNI_LOG_MISSING_CASE"
        exit 2
    }
}
{
    line = $0
    lower = tolower(line)
    if (line ~ /UnsatisfiedLinkError|Failed to load native library|Failed to load library|wrong ELF class|ValidationException|OutOfMemoryError|A fatal error has been detected|Exception in thread|failed with exception|The following benchmarks failed/) {
        print "JNI_LOG_FAILURE: " line
        failed = 1
    }
    if (index(line, "[library]") > 0) {
        if (lower ~ /netty.*(epoll|tcnative)|snappy|lz4|zstd-jni|rocksdb|openblas/) {
            print "JNI_LOG_OPTIONAL_NATIVE_PROBE: " line
            failed = 1
        }
        if (case_name != "neo4j-analytics" && lower ~ /jnidispatch/) {
            print "JNI_LOG_OPTIONAL_NATIVE_PROBE: " line
            failed = 1
        }
    }
    marker = "Loaded library "
    pos = index(line, marker)
    if (pos > 0 && index(line, "[library]") > 0) {
        rest = substr(line, pos + length(marker))
        comma = index(rest, ",")
        if (comma > 0) {
            path = substr(rest, 1, comma - 1)
        } else {
            path = rest
        }
        loaded++
        if (path == jna_path) {
            jna_loads++
            if (case_name != "neo4j-analytics") {
                print "JNI_LOG_UNEXPECTED_LIBRARY: " path
                failed = 1
            }
        } else if (jdk_lib == "" || index(path, jdk_lib) != 1) {
            print "JNI_LOG_UNEXPECTED_LIBRARY: " path
            failed = 1
        }
    }
}
END {
    if (failed) {
        exit 1
    }
    if (loaded < 1) {
        print "JNI_LOG_NO_LIBRARIES"
        exit 1
    }
    if (case_name == "neo4j-analytics" && jna_loads != 1) {
        print "JNI_LOG_JNA_COUNT: " jna_loads
        exit 1
    }
}
