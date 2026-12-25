#!/usr/bin/env bash
set -euo pipefail
umask 022
src=$(cd "$(dirname "$0")" && pwd)
build=$(realpath "$1")
name=$2
export PROFILING=$3
case $PROFILING in 0|1) ;; *) echo 'PROFILING must be 0 or 1' >&2; exit 2 ;; esac
case $name in
    pg-smallbank|pg-sibench|pg-twitter|pg-ycsb) driver=benchbase ;;
    pg-sysbench|mysql-sysbench) driver=sysbench ;;
    *) echo "invalid database case: $name" >&2; exit 2 ;;
esac
engine=${name%%-*}
source "$src/multihart.conf"
root=$(mktemp -d)
out="$build/$name/rootfs.cpio"
trap 'rm -rf "$root"; rm -f "$out.tmp"' EXIT
guest=$root$MULTIHART_TRAP_ROOT
mkdir -p "$guest" "$root/etc" "$build/$name"
for layer in common "$engine" "$driver"; do
    tar -xf "$build/$layer.tar" -C "$guest"
done
install -Dm755 "$src/launch.sh" "$root/db/launch.sh"
echo '::once:sh -c "/db/launch.sh; nemu-trap -1"' > "$root/etc/inittab"
install -m755 "$src/run.sh" "$src/begin-roi.sh" "$guest/db/"
for part in "$engine" "$driver"; do
    install -m644 "$src/$part/run.sh" "$guest/db/$part.sh"
done
python3 -B "$src/configure.py" "$guest" "$name"
bash "$src/../../../scripts/package-multihart.sh" "$src" "$root" "${HARTS:-2}" "$PROFILING"
if [[ -n ${DB_SERVER_CPUS:-}${DB_CLIENT_CPUS:-} ]]; then
    MULTIHART_TRAP_ROOT="$MULTIHART_TRAP_ROOT" python3 -B "$src/package-scheduling.py" "$root"
fi
if [[ ${WORKLOAD_POLICY_DEBUG:-0} == 1 && -f $guest/etc/default/workload-policy ]]; then
    install -m755 "$src/check-policy.sh" "$guest/db/"
fi
(cd "$root"; find . -print0 | cpio --null -o -H newc --owner=0:0 > "$out.tmp")
# Keep initrd-end off the page boundary, as in mysql-benchbase.
if (( $(stat -c%s "$out.tmp") % 4096 == 0 )); then
    dd if=/dev/zero bs=512 count=1 >> "$out.tmp" 2>/dev/null
fi
mv "$out.tmp" "$out"
