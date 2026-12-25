#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 8 ]; then
    echo "usage: $0 COMMON_ARCHIVE CASE_BUILD_DIR CASE WARMUP_SEC ROI_SEC SCALE PROFILING SEEDED" >&2
    exit 2
fi

common_archive="$(realpath "$1")"
case_build_dir="$(realpath -m "$2")"
case_name="$3"
warmup_sec="$4"
roi_sec="$5"
scale="$6"
profiling="$7"
seeded="$8"
workload_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

case "$case_name" in
    tpcc|ycsb|smallbank|sibench|tatp|twitter|voter|wikipedia|epinions|seats) ;;
    *) echo "unknown MySQL BenchBase case: $case_name" >&2; exit 2 ;;
esac
case "$profiling" in
    0|1) ;;
    *) echo "PROFILING must be 0 or 1: $profiling" >&2; exit 2 ;;
esac
case "$seeded" in
    0|1) ;;
    *) echo "SEEDED must be 0 or 1: $seeded" >&2; exit 2 ;;
esac
if [ ! -f "$common_archive" ]; then
    echo "common package archive not found: $common_archive" >&2
    exit 2
fi

work_case=""
cpio_tmp="$case_build_dir/rootfs.cpio.tmp"
cleanup() {
    rc=$?
    trap - EXIT
    if [ -n "$work_case" ] && [ -d "$work_case" ]; then
        rm -rf -- "$work_case" 2>/dev/null || true
    fi
    if [ "$rc" -ne 0 ]; then
        rm -f -- "$cpio_tmp" 2>/dev/null || true
    fi
    exit "$rc"
}
trap cleanup EXIT

work_case="$(mktemp -d "${TMPDIR:-/tmp}/wb-mysql-case-${case_name}.XXXXXX")"
tar -xf "$common_archive" -C "$work_case"
mkdir -p "$work_case/opt/debian/mysql-benchbase/xml" \
    "$work_case/opt/debian/etc/default"

python3 "$workload_dir/gen_benchbase_xml.py" \
    --case "$case_name" \
    --warmup-sec "$warmup_sec" \
    --roi-sec "$roi_sec" \
    --scale "$scale" \
    --profiling "$profiling" \
    --seeded "$seeded" \
    --output "$work_case/opt/debian/mysql-benchbase/xml/benchbase.xml" \
    --config-output "$work_case/opt/debian/etc/default/mysql-benchbase"

bash "$workload_dir/../../../scripts/package-multihart.sh" "$workload_dir" "$work_case" "${HARTS:-2}" "$profiling"

if [ -n "${WORKLOAD_CPUS:-}${MYSQL_BENCHBASE_SERVER_CPUS:-}${MYSQL_BENCHBASE_CLIENT_CPUS:-}${MYSQL_BENCHBASE_TERMINALS:-}" ] || [ "${WORKLOAD_RT_POLICY:-off}" != off ]; then
    source "$workload_dir/multihart.conf"
    PROFILING="$profiling" MULTIHART_TRAP_ROOT="$MULTIHART_TRAP_ROOT" \
        python3 "$workload_dir/package-scheduling.py" "$work_case"
fi

mkdir -p "$case_build_dir"
rm -f -- "$cpio_tmp"
(
    cd "$work_case"
    find . | fakeroot cpio -o -H newc > "$cpio_tmp" 2>/dev/null
)
# Avoid page-aligned initrd-end addresses that can stall early RISC-V Linux boot.
if [ $(( $(stat -c%s "$cpio_tmp") % 4096 )) -eq 0 ]; then
    dd if=/dev/zero bs=512 count=1 >> "$cpio_tmp" 2>/dev/null
fi
mv -f -- "$cpio_tmp" "$case_build_dir/rootfs.cpio"
