#!/usr/bin/env bash
# Build each runtime once. Only the requested server and client go into a case.
set -euo pipefail
umask 022
src=$(cd "$(dirname "$0")" && pwd)
layer=$1
download=$(realpath "$2")
out=$(realpath "$3")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
root=$work/root
mkdir -p "$root"
while read -r name rest; do
    if [[ $name == *.deb ]]; then
        dpkg-deb -x "$download/$name" "$root"
    fi
done < "$src/$layer/links.txt"

# Leave package copyright notices and licenses intact.
rm -rf "$root"/usr/share/{locale,man,info,lintian,bash-completion} \
    "$root"/usr/lib/{systemd,tmpfiles.d} "$root"/etc/{init.d,logrotate.d}
find "$root/usr/share/doc" -type f ! -name 'copyright*' -delete
case $layer in
    common)
        for dir in bin lib sbin; do
            ln -sfn "usr/$dir" "$root/$dir"
        done
        mkdir -p "$root"/{dev,proc,sys,work,etc/default,db}
        # The broadcast trap invokes taskset by name inside the chroot.
        ln -s busybox "$root/usr/bin/taskset"
        printf 'root:x:0:0:root:/work:/bin/sh\npostgres:x:100:100:PostgreSQL:/work/pg:/bin/sh\n' > "$root/etc/passwd"
        printf 'root:x:0:\npostgres:x:100:\n' > "$root/etc/group"
        printf '127.0.0.1 localhost\n' > "$root/etc/hosts"
        printf 'passwd: files\ngroup: files\nhosts: files\n' > "$root/etc/nsswitch.conf"
        "${CROSS_COMPILE}gcc" -O2 -static -o "$root/usr/bin/nemu-trap" "$src/../mysql-benchbase/nemu-trap.c"
        ;;
    mysql)
        rm -rf "$root"/usr/lib/mysql/plugin/auth_pam*
        find "$root/usr/bin" -maxdepth 1 ! -type d \
            ! -name mariadb ! -name mariadb-admin ! -name mariadb-install-db \
            ! -name my_print_defaults ! -name resolveip -delete
        ;;
    benchbase)
        mkdir -p "$work/src" "$root/benchbase"/{lib,config,data}
        tar -xf "$download/benchbase-v2023.tar.gz" --strip-components=1 -C "$work/src"
        cd "$work/src"
        patch -p1 < "$src/benchbase/roi.patch"
        # Pin the postgres profile's complete classpath, including the host-only
        # Immutables processor. No Maven resolution at build time.
        jars=()
        while read -r name rest; do
            [[ $name == *.jar ]] || continue
            jars+=("$download/$name")
            [[ $name == value-* ]] || cp "$download/$name" "$root/benchbase/lib/"
        done < "$src/benchbase/links.txt"
        find src/main/java -name '*.java' > sources
        java -XX:-UsePerfData -m jdk.compiler/com.sun.tools.javac.Main \
            -source 21 -target 21 -encoding UTF-8 -cp "$(IFS=:; echo "${jars[*]}")" \
            -d classes -s generated @sources
        java -XX:-UsePerfData -m jdk.jartool/sun.tools.jar.Main \
            cf "$root/benchbase/benchbase.jar" -C classes . -C src/main/resources .
        cp LICENSE "$root/benchbase/"
        cp config/plugin.xml "$root/benchbase/config/"
        cp -r data/twitter "$root/benchbase/data/"
        ;;
esac
tar -C "$root" -cf "$out/$layer.tar.tmp" .
mv "$out/$layer.tar.tmp" "$out/$layer.tar"
