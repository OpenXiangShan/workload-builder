#!/bin/sh
# Boot entry point run by the Buildroot busybox inittab before entering the
# Debian userspace chroot. All guest services live under /opt/debian.
set -eu

finish() {
    rc=$?
    trap - EXIT
    if [ "$rc" -ne 0 ]; then
        echo "postgres-benchbase launch failed rc=$rc" >&2 || true
        exec /bin/nemu-trap 1
    fi
}
trap finish EXIT

chroot_dir=/opt/debian
bb="$chroot_dir/usr/bin/busybox"

"$bb" mkdir -p "$chroot_dir/dev" "$chroot_dir/proc" "$chroot_dir/sys" \
    "$chroot_dir/tmp" "$chroot_dir/work"
"$bb" mount -t devtmpfs devtmpfs "$chroot_dir/dev" 2>/dev/null || \
    "$bb" mount --bind /dev "$chroot_dir/dev"
"$bb" mkdir -p "$chroot_dir/dev/shm"
exec </dev/console >/dev/console 2>&1
"$bb" mount -t proc proc "$chroot_dir/proc"
"$bb" mount -t sysfs sysfs "$chroot_dir/sys"
"$bb" mount -t tmpfs -o size=6g,mode=0755 tmpfs "$chroot_dir/work"
"$bb" mount -t tmpfs -o size=512m,mode=1777 tmpfs "$chroot_dir/tmp"
"$bb" mount -t tmpfs -o size=1g,mode=1777 tmpfs "$chroot_dir/dev/shm"

exec "$bb" chroot "$chroot_dir" /bin/sh /postgres-benchbase/run.sh
