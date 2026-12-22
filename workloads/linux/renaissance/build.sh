#!/usr/bin/env bash
set -euo pipefail

: "${CROSS_COMPILE:?CROSS_COMPILE is required}"
: "${RENAISSANCE_BUILD_DIR:?RENAISSANCE_BUILD_DIR is required}"

readonly WORKLOAD_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly BUILD_DIR="$RENAISSANCE_BUILD_DIR"
readonly DOWNLOAD_DIR="${RENAISSANCE_DOWNLOAD_DIR:-$BUILD_DIR/download}"
readonly PKG_DIR="${RENAISSANCE_PKG_DIR:-$BUILD_DIR/package}"
readonly TOOLS_DIR="${RENAISSANCE_TOOLS_DIR:-$BUILD_DIR/tools}"
readonly JDK_INPUT="${RENAISSANCE_RV_JDK_INPUT:-}"
readonly SUITE_JAR="$DOWNLOAD_DIR/renaissance-gpl-0.16.2.jar"
readonly ECJ_JAR="$DOWNLOAD_DIR/ecj-3.33.0.jar"
readonly DEBIAN_ROOT="$PKG_DIR/opt/debian"
readonly CROSS_CC="${CROSS_COMPILE}gcc"

for tool in "$CROSS_CC" dpkg-deb java python3; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "required build tool not found: $tool" >&2
        exit 1
    fi
done
if [ ! -f "$SUITE_JAR" ]; then
    echo "Renaissance suite JAR not found: $SUITE_JAR" >&2
    exit 1
fi
if [ -n "$JDK_INPUT" ] && [ ! -e "$JDK_INPUT" ]; then
    echo "RENAISSANCE_RV_JDK_INPUT not found: $JDK_INPUT" >&2
    exit 1
fi
compiler_version="$("$CROSS_CC" --version 2>/dev/null | sed -n '1p')"
java_version="$(java -version 2>&1 | sed -n '1p')"
echo "[renaissance] Cross compiler: ${compiler_version:-unknown}"
echo "[renaissance] Host Java: ${java_version:-unknown}"

BUILD_TMP="$(mktemp -d "${TMPDIR:-/tmp}/renaissance-build.XXXXXX")"
cleanup() {
    rm -rf "$BUILD_TMP"
}
trap cleanup EXIT

compile_java() {
    local dest="$1"
    local classpath="$2"
    local source="$3"
    mkdir -p "$dest"
    if command -v javac >/dev/null 2>&1; then
        javac -Xlint:-options -encoding UTF-8 -source 11 -target 11 \
            -d "$dest" -cp "$classpath" "$source"
    elif java -m jdk.compiler/com.sun.tools.javac.Main -version >/dev/null 2>&1; then
        java -m jdk.compiler/com.sun.tools.javac.Main \
            -Xlint:-options -encoding UTF-8 -source 11 -target 11 \
            -d "$dest" -cp "$classpath" "$source"
    else
        if [ ! -f "$ECJ_JAR" ]; then
            echo "javac or $ECJ_JAR is required to compile Java sources" >&2
            exit 1
        fi
        java -XX:-UsePerfData "-Djava.io.tmpdir=$BUILD_TMP" -jar "$ECJ_JAR" \
            -proc:none -source 11 -target 11 -cp "$classpath" -d "$dest" "$source"
    fi
}

stage_external_jdk() {
    local input="$1"
    local dest="$DEBIAN_ROOT/usr/lib/jvm/java-21-openjdk-riscv64"
    mkdir -p "$dest"
    if [ -d "$input" ]; then
        cp -a "$input"/. "$dest/"
    else
        local stage="$BUILD_TMP/jdk"
        rm -rf "$stage"
        mkdir -p "$stage"
        case "$input" in
            *.tar.gz|*.tgz) tar -xzf "$input" -C "$stage" ;;
            *.tar.xz) tar -xJf "$input" -C "$stage" ;;
            *.tar) tar -xf "$input" -C "$stage" ;;
            *.zip) python3 -m zipfile -e "$input" "$stage" ;;
            *)
                echo "unsupported RENAISSANCE_RV_JDK_INPUT archive: $input" >&2
                exit 1
                ;;
        esac
        if [ -x "$stage/bin/java" ]; then
            cp -a "$stage"/. "$dest/"
        else
            local java_root
            java_root="$(find "$stage" -mindepth 1 -maxdepth 3 -type f -path '*/bin/java' \
                -printf '%h\n' | sed 's|/bin$||' | head -n 1)"
            if [ -z "$java_root" ]; then
                echo "no bin/java found in RV64 JDK input: $input" >&2
                exit 1
            fi
            cp -a "$java_root"/. "$dest/"
        fi
    fi
    if [ ! -x "$dest/bin/java" ]; then
        echo "RV64 JDK input has no runnable bin/java: $input" >&2
        exit 1
    fi
}

rm -rf "$PKG_DIR" "$TOOLS_DIR"
mkdir -p \
    "$DEBIAN_ROOT/usr/bin" "$DEBIAN_ROOT/usr/sbin" "$DEBIAN_ROOT/usr/lib" \
    "$DEBIAN_ROOT/etc/ssl/certs" "$DEBIAN_ROOT/etc/ssl/certs/java" \
    "$DEBIAN_ROOT/dev" "$DEBIAN_ROOT/proc" "$DEBIAN_ROOT/sys" \
    "$DEBIAN_ROOT/tmp" "$DEBIAN_ROOT/root" "$DEBIAN_ROOT/renaissance" \
    "$DEBIAN_ROOT/work/scratch" "$DEBIAN_ROOT/work/tmp" "$DEBIAN_ROOT/var/lib/dpkg" \
    "$TOOLS_DIR/patch-classes" "$BUILD_TMP/plugin-classes"
chmod 1777 "$DEBIAN_ROOT/tmp" "$DEBIAN_ROOT/work/tmp"

# Unpack the pinned Debian Trixie OpenJDK 21 dependency closure directly with
# dpkg-deb; no privileged package manager or user-space emulator is involved.
deb_count=0
for deb in "$DOWNLOAD_DIR"/*.deb; do
    [ -f "$deb" ] || continue
    if [ -n "$JDK_INPUT" ] && [[ "$(basename "$deb")" == openjdk-21-jre-headless_* ]]; then
        continue
    fi
    dpkg-deb -x "$deb" "$DEBIAN_ROOT"
    deb_count=$((deb_count + 1))
done
if [ "$deb_count" -eq 0 ]; then
    echo "no Debian packages found in $DOWNLOAD_DIR" >&2
    exit 1
fi
if [ -n "$JDK_INPUT" ]; then
    stage_external_jdk "$JDK_INPUT"
fi
echo "[renaissance] Unpacked $deb_count Debian packages into /opt/debian"

# merged-usr layout expected by Debian riscv64 ELF interpreters (/lib/...).
ln -sfn usr/bin "$DEBIAN_ROOT/bin"
ln -sfn usr/lib "$DEBIAN_ROOT/lib"
ln -sfn usr/sbin "$DEBIAN_ROOT/sbin"

printf '%s\n' '127.0.0.1 localhost' > "$DEBIAN_ROOT/etc/hosts"
printf '%s\n' 'passwd: files' 'group: files' 'hosts: files' > "$DEBIAN_ROOT/etc/nsswitch.conf"
printf '%s\n' 'root:x:0:0:root:/root:/bin/sh' > "$DEBIAN_ROOT/etc/passwd"
printf '%s\n' 'root:x:0:' > "$DEBIAN_ROOT/etc/group"
printf '%s\n' 'localhost' > "$DEBIAN_ROOT/etc/hostname"

# ca-certificates-java normally populates this truststore in its postinst.
# The local-only benchmarks do not use TLS, but provide a valid empty JKS so
# the JDK's default symlink target exists.
python3 - "$DEBIAN_ROOT/etc/ssl/certs/java/cacerts" <<'PY'
import hashlib
import struct
import sys

header = struct.pack(">III", 0xFEEDFEED, 2, 0)
password = "changeit".encode("utf-16-be")
digest = hashlib.sha1(password + b"Mighty Aphrodite" + header).digest()
with open(sys.argv[1], "wb") as store:
    store.write(header + digest)
PY

# Small static trap helper used from outside and inside the chroot.
"$CROSS_CC" -O2 -static -o "$DEBIAN_ROOT/usr/bin/nemu-trap" "$WORKLOAD_DIR/nemu-trap.c"
chmod 0755 "$DEBIAN_ROOT/usr/bin/nemu-trap"

# Extract ASM from the pinned Renaissance release and compile the Finagle
# adaptation tool plus the unified guest plugin.
python3 - "$SUITE_JAR" "$TOOLS_DIR/asm-9.7.1.jar" <<'PY'
import shutil
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1]) as suite:
    with suite.open("shared/asm-9.7.1.jar") as source, open(sys.argv[2], "wb") as target:
        shutil.copyfileobj(source, target, 1 << 20)
PY
compile_java "$TOOLS_DIR/patch-classes" "$TOOLS_DIR/asm-9.7.1.jar" \
    "$WORKLOAD_DIR/PatchFinagle.java"
compile_java "$BUILD_TMP/plugin-classes" "$SUITE_JAR" "$WORKLOAD_DIR/XiangShanPlugin.java"
python3 - "$BUILD_TMP/plugin-classes" "$DEBIAN_ROOT/renaissance/plugin.jar" <<'PY'
import sys
import zipfile
from pathlib import Path

classes = Path(sys.argv[1])
with zipfile.ZipFile(sys.argv[2], "w") as plugin:
    for path in sorted(classes.glob("*.class")):
        plugin.writestr(zipfile.ZipInfo(path.name), path.read_bytes())
PY
if [ ! -s "$DEBIAN_ROOT/renaissance/plugin.jar" ]; then
    echo "failed to build Renaissance plugin JAR" >&2
    exit 1
fi
echo "[renaissance] Shared /opt/debian root and plugin are ready"
