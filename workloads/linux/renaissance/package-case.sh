#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 1 ]; then
    echo "usage: $0 CASE_BUILD_DIR" >&2
    exit 2
fi

case_build_dir="$(realpath -m "$1")"
workload_dir="${RENAISSANCE_WORKLOAD_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)}"
case_name="${RENAISSANCE_CASE:?RENAISSANCE_CASE is required}"
profiling="${RENAISSANCE_PROFILING:?RENAISSANCE_PROFILING is required}"
reps="${RENAISSANCE_REPS:?RENAISSANCE_REPS is required}"
warmup_override="${RENAISSANCE_WARMUP_REPS:-}"
requests="${RENAISSANCE_REQUESTS:?RENAISSANCE_REQUESTS is required}"
configuration="${RENAISSANCE_CONFIGURATION:?RENAISSANCE_CONFIGURATION is required}"
neo4j_long="${RENAISSANCE_NEO4J_LONG_QUERY_THREADS:-1}"
neo4j_short="${RENAISSANCE_NEO4J_SHORT_QUERY_REPEATS:-1}"
neo4j_mutator="${RENAISSANCE_NEO4J_MUTATOR_QUERY_REPEATS:-1}"
jvm_xms="${RENAISSANCE_JVM_XMS:-256m}"
jvm_xmx="${RENAISSANCE_JVM_XMX:-3072m}"
common_package="${RENAISSANCE_COMMON_PACKAGE:?RENAISSANCE_COMMON_PACKAGE is required}"
download_dir="${RENAISSANCE_DOWNLOAD_DIR:?RENAISSANCE_DOWNLOAD_DIR is required}"
tools_dir="${RENAISSANCE_TOOLS_DIR:?RENAISSANCE_TOOLS_DIR is required}"

case "$case_name" in
    dotty|finagle-http|finagle-chirper|neo4j-analytics|movie-lens) ;;
    *) echo "unknown Renaissance case: $case_name" >&2; exit 2 ;;
esac
case "$profiling" in
    0|1) ;;
    *) echo "RENAISSANCE_PROFILING/PROFILING must be 0 or 1: $profiling" >&2; exit 2 ;;
esac
for name in reps requests; do
    value="${!name}"
    if ! [[ "$value" =~ ^[0-9]+$ ]]; then
        echo "$name must be a non-negative integer: $value" >&2
        exit 2
    fi
done
if [ -n "$warmup_override" ] && ! [[ "$warmup_override" =~ ^[0-9]+$ ]]; then
    echo "warmup_override must be a non-negative integer: $warmup_override" >&2
    exit 2
fi
if [ -z "$warmup_override" ]; then
    case "$case_name" in
        dotty|finagle-http|finagle-chirper) default_warmup=2 ;;
        *) default_warmup=1 ;;
    esac
    if [ "$reps" -le 1 ]; then
        warmup_reps=0
    elif [ "$reps" -le "$default_warmup" ]; then
        warmup_reps=$((reps - 1))
    else
        warmup_reps="$default_warmup"
    fi
else
    warmup_reps="$warmup_override"
fi
if [ "$reps" -lt 1 ] || [ "$warmup_reps" -ge "$reps" ]; then
    echo "require 0 <= warmup_reps < reps: warmup_reps=$warmup_reps reps=$reps" >&2
    exit 2
fi
case "$case_name" in
    finagle-http|finagle-chirper)
        if [ "$requests" -lt 1 ]; then
            echo "$case_name requires positive RENAISSANCE_REQUESTS: $requests" >&2
            exit 2
        fi
        ;;
esac
if [ "$case_name" = "neo4j-analytics" ]; then
    for value in "$neo4j_long" "$neo4j_short" "$neo4j_mutator"; do
        [[ "$value" =~ ^[0-9]+$ ]] && [ "$value" -ge 1 ] || {
            echo "invalid Neo4j iteration/queries setting: $value" >&2
            exit 2
        }
    done
fi
if ! [[ "$configuration" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "invalid Renaissance configuration name: $configuration" >&2
    exit 2
fi
for value in "$jvm_xms" "$jvm_xmx"; do
    if ! [[ "$value" =~ ^[0-9]+[kKmMgG]?$ ]]; then
        echo "invalid JVM heap setting: $value" >&2
        exit 2
    fi
done

common_package="$(realpath "$common_package")"
package_dir="$case_build_dir/package"
rm -rf "$package_dir"
mkdir -p "$package_dir"
cp -a "$common_package/." "$package_dir/"

readonly debian_root="$package_dir/opt/debian"
mkdir -p "$package_dir/renaissance" "$package_dir/etc/default" \
    "$debian_root/renaissance" "$debian_root/work/scratch" "$debian_root/work/tmp"
install -Dm755 "$workload_dir/run.sh" "$package_dir/renaissance/run.sh"
install -Dm755 "$workload_dir/run.sh" "$debian_root/renaissance/run.sh"
install -Dm644 "$workload_dir/inittab" "$package_dir/etc/inittab"
install -Dm644 "$workload_dir/verify-result.awk" \
    "$debian_root/renaissance/verify-result.awk"
install -Dm644 "$workload_dir/verify-jvm-log.awk" \
    "$debian_root/renaissance/verify-jvm-log.awk"
if [ ! -s "$debian_root/renaissance/plugin.jar" ]; then
    echo "common package lacks Renaissance plugin.jar" >&2
    exit 1
fi

python3 "$workload_dir/prepare-case-jar.py" \
    --case "$case_name" \
    --source "$download_dir/renaissance-gpl-0.16.2.jar" \
    --output-dir "$debian_root/renaissance" \
    --debian-root "$debian_root" \
    --tools-dir "$tools_dir"

{
    printf 'RENAISSANCE_CASE=%s\n' "$case_name"
    printf 'RENAISSANCE_PROFILING=%s\n' "$profiling"
    printf 'RENAISSANCE_REPS=%s\n' "$reps"
    printf 'RENAISSANCE_WARMUP_REPS=%s\n' "$warmup_reps"
    printf 'RENAISSANCE_REQUESTS=%s\n' "$requests"
    printf 'RENAISSANCE_CONFIGURATION=%s\n' "$configuration"
    printf 'RENAISSANCE_NEO4J_LONG_QUERY_THREADS=%s\n' "$neo4j_long"
    printf 'RENAISSANCE_NEO4J_SHORT_QUERY_REPEATS=%s\n' "$neo4j_short"
    printf 'RENAISSANCE_NEO4J_MUTATOR_QUERY_REPEATS=%s\n' "$neo4j_mutator"
    printf 'RENAISSANCE_JVM_XMS=%s\n' "$jvm_xms"
    printf 'RENAISSANCE_JVM_XMX=%s\n' "$jvm_xmx"
} > "$package_dir/etc/default/renaissance"
chmod 0644 "$package_dir/etc/default/renaissance"

bash "$workload_dir/../../../scripts/package-multihart.sh" "$workload_dir" "$package_dir" "${HARTS:-2}" "$profiling"

rm -f "$case_build_dir/rootfs.cpio"
(
    cd "$package_dir"
    find . | fakeroot cpio -o -H newc > "$case_build_dir/rootfs.cpio" 2>/dev/null
)
# Avoid page-aligned initrd-end addresses that can stall early RISC-V Linux boot.
if [ $(( $(stat -c%s "$case_build_dir/rootfs.cpio") % 4096 )) -eq 0 ]; then
    dd if=/dev/zero bs=512 count=1 >> "$case_build_dir/rootfs.cpio" 2>/dev/null
fi
