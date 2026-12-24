#!/usr/bin/env bash
set -euo pipefail

source_dir="$SRC_DIR/dpdk"
build_dir="$SRC_DIR/build"
cross_file="$SRC_DIR/riscv64.ini"

mkdir -p "$source_dir"
tar -C "$source_dir" --strip-components=1 -xf "$SRC_DIR/dpdk-26.11.tar.xz"

cat > "$cross_file" <<CROSS
[binaries]
c = '${CROSS_COMPILE}gcc'
ar = '${CROSS_COMPILE}ar'
strip = '${CROSS_COMPILE}strip'
pkg-config = 'pkg-config'

[host_machine]
system = 'linux'
cpu_family = 'riscv64'
cpu = 'rv64gc'
endian = 'little'

[properties]
vendor_id = 'generic'
arch_id = 'generic'
max_numa_nodes = 1
sys_root = '$SYSROOT_DIR'
pkg_config_libdir = '$SYSROOT_DIR/usr/lib/pkgconfig'
CROSS

# Target the apps directly to avoid linking shared libraries with -static.
meson setup "$build_dir" "$source_dir" --cross-file "$cross_file" \
    -Denable_apps=test,test-pmd -Denable_drivers=net/null -Dc_link_args=-static
ninja -C "$build_dir" -j"${JOBS:-$(nproc)}" app/dpdk-test app/dpdk-testpmd

for app in dpdk-test dpdk-testpmd; do
    install -Dm755 "$build_dir/app/$app" "$PKG_DIR/usr/bin/$app"
    "${CROSS_COMPILE}strip" "$PKG_DIR/usr/bin/$app"
done
install -Dm755 "$WORKLOAD_DIR/run.sh" "$PKG_DIR/dpdk/run.sh"
install -Dm644 "$WORKLOAD_DIR/inittab" "$PKG_DIR/etc/inittab"
