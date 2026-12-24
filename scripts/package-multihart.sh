#!/usr/bin/env bash
# Each workload owns its mode, entry point and ROI boundary.
set -euo pipefail
[ "${MULTIHART:-0}" = 1 ] || exit 0
workload_dir=$1
package_dir=$2
harts=$3
profiling=$4
if [ -f "$workload_dir/multihart.conf" ]; then
    source "$workload_dir/multihart.conf"
fi
extra=()
[ -z "${MULTIHART_COPIES_ROOT_ENV:-}" ] || extra+=(--copies-root-env "$MULTIHART_COPIES_ROOT_ENV")
[ "${MULTIHART_COPIES_ENTRY_ROI:-0}" != 1 ] || extra+=(--copies-entry-roi)
python3 "$(dirname "${BASH_SOURCE[0]}")/package-multihart-rootfs.py" \
    --pkg-dir "$package_dir" --harts "$harts" \
    --workload-name "${MULTIHART_PAYLOAD_DIR:-$(basename "$workload_dir")}" \
    "${extra[@]}" --mode "${MULTIHART_MODE:-copies}" --entry "${MULTIHART_ENTRY:-run.sh}" \
    --roi-mode "${MULTIHART_ROI_MODE:-none}" \
    --roi-timeout "${MULTIHART_ROI_TIMEOUT_SEC:-300}" \
    --trap-root "${MULTIHART_TRAP_ROOT:-/}" --trap-path "${MULTIHART_TRAP_PATH:-/bin/nemu-trap}" --profiling "$profiling"
