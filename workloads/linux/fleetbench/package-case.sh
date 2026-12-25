#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 7 ]; then
    echo "usage: $0 COMMON_PACKAGE CASE_BUILD_DIR CASE WARMUP_ITERS MEASURE_ITERS COLD_BATCHES PROFILING" >&2
    exit 2
fi

workload_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
common_package="$(realpath "$1")"
case_build_dir="$(realpath -m "$2")"
case_name="$3"
warmup_iters="$4"
measure_iters="$5"
cold_batches="$6"
profiling="$7"
package_dir="$case_build_dir/package"

is_positive_int() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        *) [ "$1" -gt 0 ] ;;
    esac
}

case "$profiling" in
    0|1) ;;
    *) echo "PROFILING must be 0 or 1: $profiling" >&2; exit 2 ;;
esac

case "$case_name" in
    proto|swissmap|tcmalloc|stl-cord) ;;
    *) echo "unknown Fleetbench case: $case_name" >&2; exit 2 ;;
esac

is_positive_int "$warmup_iters" || { echo "invalid warmup iterations: $warmup_iters" >&2; exit 2; }
is_positive_int "$measure_iters" || { echo "invalid measurement iterations: $measure_iters" >&2; exit 2; }
if [ "$case_name" = swissmap ]; then
    is_positive_int "$cold_batches" || { echo "invalid cold batches: $cold_batches" >&2; exit 2; }
fi

rm -rf "$package_dir"
mkdir -p "$package_dir/etc/default"
cp -a "$common_package/." "$package_dir/"

{
    printf '%s\n' "FLEETBENCH_CASE=$case_name"
    printf '%s\n' "FLEETBENCH_WARMUP_ITERS=$warmup_iters"
    printf '%s\n' "FLEETBENCH_MEASURE_ITERS=$measure_iters"
    if [ "$case_name" = swissmap ]; then
        printf '%s\n' "FLEETBENCH_COLD_BATCHES=$cold_batches"
    fi
    printf '%s\n' "FLEETBENCH_PROFILING=$profiling"
} > "$package_dir/etc/default/fleetbench"

{
    printf '# Fleetbench case: %s\n' "$case_name"
    cat "$workload_dir/inittab"
} > "$package_dir/etc/inittab"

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
