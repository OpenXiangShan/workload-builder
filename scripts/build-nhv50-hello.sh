#!/usr/bin/env bash
# Build a tiny kernel and use workload-builder's hello, OpenSBI and image packer.
set -euo pipefail
cd "$(dirname "$0")/.."
export CROSS_COMPILE=${CROSS_COMPILE:-riscv64-linux-gnu-} ARCH=riscv
export DEFAULT_DTB=nhv50 INITRAMFS_OFFSET_ALIGNMENT_MB=4
build=$(realpath -m "${1:-build/nhv50}")
export DTS_TEMPLATE_DIR=$build/generated-dts
out=$build/linux-hello
fragment=$PWD/bootloader/nhv50/linux.fragment
# Local temporary storage avoids extracting the kernel over NFS. Set
# LINUX_DIR to a dedicated kernel tree to keep it for incremental builds.
if [[ -n ${LINUX_DIR:-} ]]; then
    kernel=$(realpath -m "$LINUX_DIR")
else
    kernel=$(mktemp -d "${TMPDIR:-/tmp}/nhv50-linux.XXXXXXXX")
    trap 'rm -rf -- "$kernel"' EXIT
fi
jobs=${JOBS:-20}
mkdir -p "$out/download" "$build/downloads"
if [[ ! -e "$kernel/Makefile" ]]; then
    archive=$build/downloads/linux-6.6.70.tar.xz
    if [[ ! -s "$archive" ]]; then
        curl -fLSs --retry 3 "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.6.70.tar.xz" -o "$archive.part"
        mv "$archive.part" "$archive"
    fi
    echo "84d23ee07fb26febbcb6d1295ba15efdc67ac382b4137b2c8853146c10fd2f97  $archive" | sha256sum -c
    mkdir -p "$kernel"
    tar xf "$archive" --strip-components=1 -C "$kernel"
fi
if [[ ! -f "$kernel/.config" || "$fragment" -nt "$kernel/.config" ]]; then
    make -C "$kernel" tinyconfig
    "$kernel/scripts/kconfig/merge_config.sh" -m -O "$kernel" "$kernel/.config" "$fragment"
    make -C "$kernel" olddefconfig
fi
make -C "$kernel" -j"$jobs" Image
cp "$kernel/arch/riscv/boot/Image" "$kernel/System.map" "$out/"
if [[ ! -f bootloader/opensbi/Makefile ]]; then
    git submodule update --init --depth 1 bootloader/opensbi
fi
touch "$out/download/sentinel"
bash scripts/build-workload-linux.sh workloads/linux/hello "$out"
MAKEFLAGS="-j$jobs" bash scripts/build-sbi.sh bootloader/opensbi "$build/opensbi"
"${CROSS_COMPILE}gcc" -nostdlib -static -fno-pie -no-pie -march=rv64gc -mabi=lp64d \
    -Wl,--build-id=none,-Ttext=0x80000000 -o "$out/start.elf" bootloader/nhv50/start.S
"${CROSS_COMPILE}objcopy" -O binary "$out/start.elf" "$out/start.bin"
bash scripts/build-firmware-linux.sh "$out/start.bin" "$build/opensbi" \
    "$DTS_TEMPLATE_DIR" "$out/Image" "$out"
