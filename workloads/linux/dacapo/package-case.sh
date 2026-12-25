#!/usr/bin/env bash
set -euo pipefail

workload_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ "$#" -ne 10 ]; then
    echo "usage: $0 COMMON_PACKAGE PAYLOADS_DIR CASE_BUILD_DIR CASE SIZE ITERS WARMUP_ITERS PROFILING JVM_XMS JVM_XMX" >&2
    exit 2
fi

common_package="$(realpath "$1")"
payloads_dir="$(realpath "$2")"
case_build_dir="$(realpath -m "$3")"
case_name="$4"
size="$5"
iters="$6"
warmup="$7"
profiling="$8"
xms="$9"
xmx="${10}"
package_dir="$case_build_dir/package"

case "$case_name" in
    tomcat|cassandra|kafka|spring|h2|h2o|xalan|lusearch|luindex) ;;
    *) echo "unknown DaCapo case: $case_name" >&2; exit 2 ;;
esac
case "$size" in
    small|default) ;;
    *) echo "unsupported DACAPO_SIZE: $size" >&2; exit 2 ;;
esac
case "$profiling" in
    0|1) ;;
    *) echo "DACAPO_PROFILING/PROFILING must be 0 or 1: $profiling" >&2; exit 2 ;;
esac
case "$iters" in
    ''|*[!0-9]*) echo "invalid DACAPO_ITERS: $iters" >&2; exit 2 ;;
esac
[ "$iters" -ge 1 ] || { echo "DACAPO_ITERS must be >= 1" >&2; exit 2; }
case "$warmup" in
    ''|*[!0-9]*) echo "invalid DACAPO_WARMUP_ITERS: $warmup" >&2; exit 2 ;;
esac
if [ "$iters" -le 1 ]; then
    warmup=0
elif [ "$warmup" -ge "$iters" ]; then
    warmup=$((iters - 1))
fi

payload="$payloads_dir/$case_name.tar.gz"
[ -f "$payload" ] || { echo "missing payload archive: $payload" >&2; exit 1; }

rm -rf "$package_dir"
mkdir -p "$package_dir"
cp -al "$common_package"/. "$package_dir"/ 2>/dev/null || cp -a "$common_package"/. "$package_dir"/
mkdir -p "$package_dir/opt/debian/dacapo" "$package_dir/etc/default"
tar -xzf "$payload" -C "$package_dir/opt/debian/dacapo"

printf '%s\n' \
    "DACAPO_CASE=$case_name" \
    "DACAPO_SIZE=$size" \
    "DACAPO_ITERS=$iters" \
    "DACAPO_WARMUP_ITERS=$warmup" \
    "DACAPO_PROFILING=$profiling" \
    "DACAPO_JVM_XMS=$xms" \
    "DACAPO_JVM_XMX=$xmx" \
    > "$package_dir/etc/default/dacapo"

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
