#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 10 ]; then
    echo "usage: $0 COMMON_ARCHIVE CASE_BUILD_DIR CASE WARMUP_TXNS ROI_TXNS SCALE PROFILING SEEDED LO_QUICKACK RANDOM_SEED" >&2
    exit 2
fi

common_archive="$(realpath "$1")"
case_build_dir="$(realpath -m "$2")"
case_name="$3"
warmup_txns="$4"
roi_txns="$5"
scale="$6"
profiling="$7"
seeded="$8"
lo_quickack="${9:-auto}"
random_seed="${10}"
workload_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

case "$case_name" in
    smallbank|sibench|twitter|ycsb) ;;
    *) echo "unknown postgres-benchbase case: $case_name" >&2; exit 2 ;;
esac
case "$profiling" in
    0|1) ;;
    *) echo "PROFILING must be 0 or 1: $profiling" >&2; exit 2 ;;
esac
case "$seeded" in
    0|1) ;;
    *) echo "SEEDED must be 0 or 1: $seeded" >&2; exit 2 ;;
esac
case "$lo_quickack" in
    ''|auto|0|1) ;;
    *) echo "POSTGRES_BENCHBASE_LO_QUICKACK must be empty, auto, 0, or 1: $lo_quickack" >&2; exit 2 ;;
esac
if [ -z "$lo_quickack" ]; then
    lo_quickack="auto"
fi
case "$warmup_txns" in
    ''|*[!0-9]*|0) echo "WARMUP_TXNS must be a positive integer: $warmup_txns" >&2; exit 2 ;;
esac
case "$roi_txns" in
    ''|*[!0-9]*|0) echo "ROI_TXNS must be a positive integer: $roi_txns" >&2; exit 2 ;;
esac
case "$random_seed" in
    ''|*[!0-9]*) echo "RANDOM_SEED must be an integer in the range 0..2147483647: $random_seed" >&2; exit 2 ;;
esac
seed_norm="${random_seed#"${random_seed%%[!0]*}"}"
[ -z "$seed_norm" ] && seed_norm=0
if [ "${#seed_norm}" -gt 10 ] || { [ "${#seed_norm}" -eq 10 ] && [ "$seed_norm" -gt 2147483647 ]; }; then
    echo "RANDOM_SEED must be an integer in the range 0..2147483647: $random_seed" >&2
    exit 2
fi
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

work_case="$(mktemp -d "${TMPDIR:-/tmp}/wb-postgres-case-${case_name}.XXXXXX")"
tar -xf "$common_archive" -C "$work_case"
mkdir -p "$work_case/opt/debian/postgres-benchbase/xml" \
    "$work_case/opt/debian/etc/default"

python3 "$workload_dir/gen_benchbase_xml.py" \
    --case "$case_name" \
    --warmup-txns "$warmup_txns" \
    --roi-txns "$roi_txns" \
    --scale "$scale" \
    --profiling "$profiling" \
    --seeded "$seeded" \
    --lo-quickack "$lo_quickack" \
    --random-seed "$random_seed" \
    --output "$work_case/opt/debian/postgres-benchbase/xml/run.xml" \
    --seed-output "$work_case/opt/debian/postgres-benchbase/xml/seed.xml" \
    --config-output "$work_case/opt/debian/etc/default/postgres-benchbase"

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
