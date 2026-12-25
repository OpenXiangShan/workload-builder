#!/bin/sh
set -eu
root=/opt/debian
bb=$root/usr/bin/busybox
"$bb" mount -t devtmpfs devtmpfs "$root/dev" || "$bb" mount --bind /dev "$root/dev"
"$bb" mkdir -p "$root/dev/shm"
"$bb" mount -t tmpfs -o mode=1777 tmpfs "$root/dev/shm"
"$bb" mount -t proc proc "$root/proc"
"$bb" mount -t sysfs sysfs "$root/sys"
"$bb" mount -t tmpfs -o size=6g,mode=0755 tmpfs "$root/work"
"$bb" mount -t tmpfs -o mode=1777 tmpfs "$root/tmp"
exec "$bb" chroot "$root" /bin/sh /db/run.sh
