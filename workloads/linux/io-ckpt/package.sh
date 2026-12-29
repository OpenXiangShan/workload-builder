#!/usr/bin/env bash
set -euo pipefail

out=$(realpath "$1")
dpdk=$(realpath "$2")
gcpt=$(realpath "$3")
sbi=$(realpath "$4")
kernel=$(realpath "$5")
here=$(dirname "$(realpath "$0")")
root=$(realpath "$here/../../..")

# Use the headers and machine flags of the existing cross build. Only the
# ring mempool driver needs whole-archive registration for this EAL setup.
flags=$(PKG_CONFIG_PATH="$dpdk/meson-uninstalled" pkg-config --cflags libdpdk)
read -ra cflags <<< "$flags"
"${CROSS_COMPILE}gcc" -O3 -static -D_GNU_SOURCE "${cflags[@]}" "$here/forward.c" \
    -Wl,--start-group,--whole-archive "$dpdk/drivers/librte_mempool_ring.a" \
    -Wl,--no-whole-archive "$dpdk"/lib/librte_{mbuf,mempool,ring,eal,telemetry,kvargs,log,net,rcu,argparse}.a \
    -Wl,--end-group -pthread -lm -ldl -latomic -o "$out/forward"
"${CROSS_COMPILE}strip" -o "$out/forward.bin" "$out/forward"

for workload in readwhilewriting updaterandom dpdk; do
    dir="$out/$workload"
    mkdir -p "$dir"
    cd "$dir"
    if [[ $workload == dpdk ]]; then
        bench="$out/forward.bin"
        firmware="$sbi"
        dtb=xiangshan-qemu-nemu-mem2g
    else
        bench="$out/rocksdb/common-package/usr/bin/rocksdb-db-bench"
        firmware="$out/opensbi"
        dtb=xiangshan-io-scalar
    fi
    install -m755 "$bench" bench
    install -m755 "$here/init" gcpt-init
    echo "$workload" > case
    touch -d @1700000000 bench gcpt-init case
    cp "$(dirname "$kernel")/rootfs.cpio" rootfs.cpio
    printf '%s\n' bench gcpt-init case | cpio --reproducible --owner=0:0 -o -H newc >> rootfs.cpio
    DEFAULT_DTB="$dtb" DTS_BOOTARGS='console=hvc0 earlycon=sbi rdinit=/gcpt-init nokaslr' \
        bash "$root/scripts/build-firmware-linux.sh" "$gcpt" "$firmware" "$out/dts" "$kernel" "$dir"
done
