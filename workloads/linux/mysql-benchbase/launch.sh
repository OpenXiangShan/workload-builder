#!/bin/sh
# Boot entry point run by the Buildroot busybox inittab before entering the
# Debian userspace chroot. All guest services live under /opt/debian.
set -eu

chroot_dir=/opt/debian
bb="$chroot_dir/usr/bin/busybox"

"$bb" mount -t devtmpfs devtmpfs "$chroot_dir/dev" 2>/dev/null || \
    "$bb" mount --bind /dev "$chroot_dir/dev"
"$bb" mount -t proc proc "$chroot_dir/proc"
"$bb" mount -t sysfs sysfs "$chroot_dir/sys"
"$bb" mount -t tmpfs -o size=6g,mode=0755 tmpfs "$chroot_dir/work"
"$bb" mount -t tmpfs -o size=512m,mode=1777 tmpfs "$chroot_dir/tmp"

exec "$bb" chroot "$chroot_dir" /bin/sh /mysql-benchbase/run.sh
