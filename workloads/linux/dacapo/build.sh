#!/usr/bin/env bash
set -euo pipefail

: "${WORKLOAD_DIR:?WORKLOAD_DIR is required}"
: "${WORKLOAD_BUILD_DIR:?WORKLOAD_BUILD_DIR is required}"
: "${PKG_DIR:=${WORKLOAD_BUILD_DIR}/package}"
: "${DOWNLOAD_DIR:=${WORKLOAD_BUILD_DIR}/download}"
: "${SRC_DIR:=${WORKLOAD_BUILD_DIR}/source}"
: "${CROSS_COMPILE:=${DACAPO_CROSS_COMPILE:-riscv64-linux-gnu-}}"
: "${DACAPO_BUILDROOT_DIR:=${BUILDROOT_DIR:-}}"
: "${DACAPO_RV_JDK_INPUT:=}"
: "${DACAPO_SIZE:=small}"
: "${DACAPO_CASES:=tomcat cassandra kafka spring h2 h2o xalan lusearch luindex}"

readonly chroot="$PKG_DIR/opt/debian"
readonly payload_dir="$WORKLOAD_BUILD_DIR/payloads"
readonly zip_file="$DOWNLOAD_DIR/dacapo-23.11-MR2-chopin.zip"

if [ ! -r "$zip_file" ]; then
    echo "missing DaCapo archive: $zip_file" >&2
    exit 1
fi
shopt -s nullglob
deb_files=("$DOWNLOAD_DIR"/*.deb)
shopt -u nullglob
if [ "${#deb_files[@]}" -eq 0 ]; then
    echo "missing Debian package closure in $DOWNLOAD_DIR" >&2
    exit 1
fi

local_tmp="$(mktemp -d /tmp/wb-dacapo-build-XXXXXX)"
cleanup_local_tmp() {
    rm -rf "$local_tmp" 2>/dev/null || true
}
trap cleanup_local_tmp EXIT
export TMPDIR="$local_tmp"

# Best-effort cleanup of scratch directories left by earlier NFS-based runs.
rm -rf "$WORKLOAD_BUILD_DIR/staging" "$WORKLOAD_BUILD_DIR/tools" \
    "$WORKLOAD_BUILD_DIR/rv-jdk-stage" 2>/dev/null || true

find_cross_gcc() {
    local candidate
    for candidate in \
        "${CROSS_COMPILE:+${CROSS_COMPILE}gcc}" \
        "${DACAPO_BUILDROOT_DIR:+${DACAPO_BUILDROOT_DIR}/output/host/bin/riscv64-linux-gcc}" \
        riscv64-linux-gnu-gcc \
        riscv64-unknown-linux-gnu-gcc; do
        [ -n "$candidate" ] || continue
        if command -v "$candidate" >/dev/null 2>&1; then
            command -v "$candidate"
            return 0
        fi
        if [ -x "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

rm -rf "$PKG_DIR"
mkdir -p "$PKG_DIR" "$chroot"/{usr/bin,usr/lib,usr/sbin,etc,var/lib,dev,proc,sys,root,tmp,opt}
ln -sfn usr/lib "$chroot/lib"
ln -sfn usr/bin "$chroot/bin"
ln -sfn usr/sbin "$chroot/sbin"

while IFS= read -r -d '' deb; do
    dpkg-deb -x "$deb" "$chroot"
done < <(printf '%s\0' "${deb_files[@]}" | LC_ALL=C sort -z)

for pair in "lib:usr/lib" "bin:usr/bin" "sbin:usr/sbin"; do
    name="${pair%%:*}"
    target="${pair#*:}"
    if [ ! -L "$chroot/$name" ]; then
        if [ -e "$chroot/$name" ]; then
            mkdir -p "$chroot/$target"
            cp -a "$chroot/$name/." "$chroot/$target/"
            rm -rf "$chroot/$name"
        fi
        ln -sfn "$target" "$chroot/$name"
    fi
done

mkdir -p "$chroot/etc/ld.so.conf.d" "$chroot/etc/ssl/certs/java" "$chroot/var/tmp" \
    "$chroot/root" "$chroot/opt" "$chroot/dacapo"
install -d -m 1777 "$chroot/tmp" "$chroot/tmp/scratch"
printf '127.0.0.1 localhost\n' > "$chroot/etc/hosts"
printf 'passwd: files\ngroup: files\nhosts: files\n' > "$chroot/etc/nsswitch.conf"
printf 'root:x:0:0:root:/root:/bin/sh\n' > "$chroot/etc/passwd"
printf 'root:x:0:\n' > "$chroot/etc/group"
printf '/usr/lib/riscv64-linux-gnu\n' > "$chroot/etc/ld.so.conf.d/riscv64-linux-gnu.conf"

cacerts="$chroot/etc/ssl/certs/java/cacerts"
host_java="$(command -v java || true)"
if [ -n "$host_java" ]; then
    host_java_real="$(readlink -f "$host_java" 2>/dev/null || printf '%s' "$host_java")"
    host_java_home="$(dirname "$(dirname "$host_java_real")")"
    if [ -r "$host_java_home/lib/security/cacerts" ]; then
        cp "$host_java_home/lib/security/cacerts" "$cacerts"
    fi
fi
if [ ! -s "$cacerts" ] && [ -r /etc/ssl/certs/java/cacerts ]; then
    cp /etc/ssl/certs/java/cacerts "$cacerts"
fi
if [ ! -e "$cacerts" ]; then
    : > "$cacerts"
fi
chmod 644 "$cacerts"

java_home_guest=/usr/lib/jvm/java-21-openjdk-riscv64
if [ -n "$DACAPO_RV_JDK_INPUT" ]; then
    if [ ! -e "$DACAPO_RV_JDK_INPUT" ]; then
        echo "RV64 JDK input not found: $DACAPO_RV_JDK_INPUT" >&2
        exit 1
    fi
    rm -rf "$chroot/opt/rv-jdk"
    mkdir -p "$chroot/opt/rv-jdk"
    if [ -d "$DACAPO_RV_JDK_INPUT" ]; then
        cp -a "$DACAPO_RV_JDK_INPUT"/. "$chroot/opt/rv-jdk/"
    else
        jdk_stage="$local_tmp/rv-jdk-stage"
        rm -rf "$jdk_stage"
        mkdir -p "$jdk_stage"
        tar -xf "$DACAPO_RV_JDK_INPUT" -C "$jdk_stage"
        java_entry="$(find "$jdk_stage" -maxdepth 3 -type f -path '*/bin/java' -print -quit)"
        if [ -z "$java_entry" ]; then
            echo "RV64 JDK archive does not contain bin/java" >&2
            exit 1
        fi
        jdk_root="$(dirname "$(dirname "$java_entry")")"
        cp -a "$jdk_root"/. "$chroot/opt/rv-jdk/"
        rm -rf "$jdk_stage"
    fi
    if [ ! -x "$chroot/opt/rv-jdk/bin/java" ]; then
        echo "RV64 JDK input does not contain an executable bin/java" >&2
        exit 1
    fi
    java_home_guest=/opt/rv-jdk
    ln -sfn ../../opt/rv-jdk/bin/java "$chroot/usr/bin/java"
else
    if [ ! -x "$chroot/usr/lib/jvm/java-21-openjdk-riscv64/bin/java" ]; then
        echo "openjdk-21-jre-headless package did not provide the expected java binary" >&2
        exit 1
    fi
    ln -sfn ../lib/jvm/java-21-openjdk-riscv64/bin/java "$chroot/usr/bin/java"
fi
printf '%s\n' "$java_home_guest" > "$chroot/etc/dacapo-java-home"

cross_cc="$(find_cross_gcc || true)"
if [ -z "$cross_cc" ]; then
    echo "no RISC-V cross compiler found (set CROSS_COMPILE or provide riscv64-linux-gnu-gcc)" >&2
    exit 1
fi
trap_tmp="$local_tmp/nemu-trap"
rm -f "$trap_tmp"
"$cross_cc" -O2 -static -o "$trap_tmp" "$WORKLOAD_DIR/nemu-trap.c"
install -m 755 "$trap_tmp" "$chroot/usr/bin/nemu-trap"
rm -f "$trap_tmp"

install -D -m 755 "$WORKLOAD_DIR/run.sh" "$PKG_DIR/dacapo/run.sh"
install -D -m 755 "$WORKLOAD_DIR/run-jvm.sh" "$chroot/dacapo/run-jvm.sh"
install -D -m 644 "$WORKLOAD_DIR/inittab" "$PKG_DIR/etc/inittab"

rm -rf "$payload_dir"
mkdir -p "$payload_dir"
read -r -a dacapo_cases <<< "$DACAPO_CASES"
python3 -I -B "$WORKLOAD_DIR/prepare_payloads.py" \
    --workload-dir "$WORKLOAD_DIR" \
    --download-dir "$DOWNLOAD_DIR" \
    --build-dir "$WORKLOAD_BUILD_DIR" \
    --output-dir "$payload_dir" \
    --size "$DACAPO_SIZE" \
    --cases "${dacapo_cases[@]}"
