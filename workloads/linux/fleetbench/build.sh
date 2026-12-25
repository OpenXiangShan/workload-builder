#!/usr/bin/env bash
set -euo pipefail

: "${WORKLOAD_DIR:?WORKLOAD_DIR is required}"
: "${WORKLOAD_BUILD_DIR:?WORKLOAD_BUILD_DIR is required}"
: "${SRC_DIR:?SRC_DIR is required}"
: "${PKG_DIR:?PKG_DIR is required}"
: "${CROSS_COMPILE:?CROSS_COMPILE is required}"

FLEETBENCH_MARCH="${FLEETBENCH_MARCH:-rv64gc_zba_zbb_zbc_zbs}"
FLEETBENCH_MABI="${FLEETBENCH_MABI:-lp64d}"
FLEETBENCH_OPT_FLAGS="${FLEETBENCH_OPT_FLAGS:--O3 -fno-tree-vectorize}"
jobs="${FLEETBENCH_JOBS:-${CMAKE_BUILD_PARALLEL_LEVEL:-16}}"
case "$jobs" in
    ''|*[!0-9]*)
        echo "FLEETBENCH_JOBS/CMAKE_BUILD_PARALLEL_LEVEL must be a positive integer: $jobs" >&2
        exit 1
        ;;
esac
if [ "$jobs" -le 0 ]; then
    echo "FLEETBENCH_JOBS/CMAKE_BUILD_PARALLEL_LEVEL must be a positive integer: $jobs" >&2
    exit 1
fi

unset CFLAGS CXXFLAGS CPPFLAGS LDFLAGS ASMFLAGS

cc="${CROSS_COMPILE}gcc"
cxx="${CROSS_COMPILE}g++"
ar="${CROSS_COMPILE}ar"
ranlib="${CROSS_COMPILE}ranlib"
strip="${CROSS_COMPILE}strip"
readelf="${CROSS_COMPILE}readelf"
for tool in "$cc" "$cxx" "$ar" "$ranlib" "$strip" "$readelf"; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "required RISC-V Linux tool not found: $tool" >&2
        exit 1
    fi
done
if ! compiler_id="$("$cxx" --version | sed -n '1p')"; then
    echo "failed to query RISC-V compiler version: $cxx" >&2
    exit 1
fi
if [ -z "$compiler_id" ]; then
    echo "RISC-V compiler reported an empty version string: $cxx" >&2
    exit 1
fi

sysroot="${SYSROOT_DIR:-$("$cxx" -print-sysroot)}"
if [ -z "$sysroot" ] || [ ! -d "$sysroot" ]; then
    echo "cannot determine a valid sysroot from $cxx" >&2
    exit 1
fi
sysroot="$(realpath "$sysroot")"

src="$WORKLOAD_BUILD_DIR/src"
rm -rf "$src"
mkdir -p "$src"

extract_archive() {
    local archive="$1"
    local destination="$2"
    if [ ! -f "$archive" ]; then
        echo "missing source archive: $archive" >&2
        exit 1
    fi
    rm -rf "$destination"
    mkdir -p "$destination"
    tar -C "$destination" --strip-components=1 -xf "$archive"
}

# Shared source tree used by proto and stl-cord.
extract_archive "$SRC_DIR/fleetbench.tar.gz" "$src/fleetbench"
extract_archive "$SRC_DIR/abseil-cpp-20260107.1.tar.gz" "$src/abseil-cpp"
extract_archive "$SRC_DIR/benchmark-1.9.5.tar.gz" "$src/benchmark"
extract_archive "$SRC_DIR/protobuf-33.0.tar.gz" "$src/protobuf"

# SwissMap uses a dedicated copy of Fleetbench and Abseil because its
# deterministic fixed-batches patch changes both trees.
swissmap_cache="$src/swissmap-cache"
mkdir -p "$swissmap_cache"
extract_archive "$SRC_DIR/fleetbench.tar.gz" "$swissmap_cache/fleetbench"
extract_archive "$SRC_DIR/abseil-cpp-20260107.1.tar.gz" "$swissmap_cache/abseil-cpp"
extract_archive "$SRC_DIR/benchmark-1.9.5.tar.gz" "$swissmap_cache/benchmark"
patch -d "$swissmap_cache" -p1 --batch --forward -i "$WORKLOAD_DIR/swissmap/fixed-batches.patch"

# TCMalloc uses dedicated copies as well so its deterministic Abseil clock
# patch does not alter the unmodified Abseil built for proto and stl-cord.
tcmalloc_cache="$src/tcmalloc-cache"
mkdir -p "$tcmalloc_cache"
extract_archive "$SRC_DIR/abseil-cpp-20260107.1.tar.gz" "$tcmalloc_cache/abseil-cpp"
extract_archive "$SRC_DIR/benchmark-1.9.5.tar.gz" "$tcmalloc_cache/benchmark"
extract_archive "$SRC_DIR/fleetbench.tar.gz" "$tcmalloc_cache/fleetbench"
extract_archive "$SRC_DIR/tcmalloc-12f2552.tar.gz" "$tcmalloc_cache/tcmalloc"
patch -d "$tcmalloc_cache/abseil-cpp" -p1 --batch --forward -i "$WORKLOAD_DIR/tcmalloc/abseil.patch"
patch -d "$tcmalloc_cache/fleetbench" -p1 --batch --forward -i "$WORKLOAD_DIR/tcmalloc/fleetbench.patch"
patch -d "$tcmalloc_cache/tcmalloc" -p1 --batch --forward -i "$WORKLOAD_DIR/tcmalloc/tcmalloc.patch"

export FLEETBENCH_MARCH FLEETBENCH_MABI FLEETBENCH_OPT_FLAGS
export FLEETBENCH_SYSROOT="$sysroot"

# Build a native protoc for the cross-compiled proto benchmark.
host_build="$WORKLOAD_BUILD_DIR/host-protobuf"
rm -rf "$host_build"
host_cc="${HOST_CC:-gcc}"
host_cxx="${HOST_CXX:-g++}"
for tool in "$host_cc" "$host_cxx"; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "required host tool not found: $tool" >&2
        exit 1
    fi
done
cmake -S "$WORKLOAD_DIR/cmake/host-protoc" -B "$host_build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER="$host_cc" \
    -DCMAKE_CXX_COMPILER="$host_cxx" \
    -DCMAKE_C_FLAGS_RELEASE="-O1 -DNDEBUG" \
    -DCMAKE_CXX_FLAGS_RELEASE="-O1 -DNDEBUG" \
    -DFLEETBENCH_SOURCE_DIR="$src" \
    -Dprotobuf_BUILD_TESTS=OFF \
    -Dprotobuf_INSTALL=OFF \
    -Dprotobuf_BUILD_PROTOC_BINARIES=ON \
    -Dprotobuf_BUILD_LIBPROTOC=ON \
    -Dprotobuf_BUILD_SHARED_LIBS=OFF \
    -Dprotobuf_LOCAL_DEPENDENCIES_ONLY=ON \
    -Dprotobuf_WITH_ZLIB=OFF
cmake --build "$host_build" --target protoc --parallel "$jobs"
host_protoc="$host_build/protobuf/protoc-33.0.0"
if [ ! -x "$host_protoc" ]; then
    host_protoc="$(find "$host_build" -type f -name 'protoc-*' -perm -u+x -print -quit)"
fi
if [ -z "$host_protoc" ] || [ ! -x "$host_protoc" ]; then
    echo "host protoc binary was not produced under $host_build" >&2
    exit 1
fi

toolchain_file="$WORKLOAD_DIR/cmake/riscv64-linux.cmake"

build_case() {
    local case_name="$1"
    local source_cache="$2"
    shift 2
    local build_dir="$WORKLOAD_BUILD_DIR/cmake/$case_name"
    rm -rf "$build_dir"
    cmake -S "$WORKLOAD_DIR/$case_name" -B "$build_dir" \
        -DCMAKE_TOOLCHAIN_FILE="$toolchain_file" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_C_COMPILER="$cc" \
        -DCMAKE_CXX_COMPILER="$cxx" \
        -DCMAKE_ASM_COMPILER="$cc" \
        -DCMAKE_AR="$ar" \
        -DCMAKE_RANLIB="$ranlib" \
        -DCMAKE_SYSROOT="$sysroot" \
        -DCMAKE_FIND_ROOT_PATH="$sysroot" \
        -DSOURCE_CACHE="$source_cache" \
        "$@"
    cmake --build "$build_dir" --target "fleetbench-$case_name" --parallel "$jobs"
}

build_case proto "$src" -DHOST_PROTOC="$host_protoc"
build_case swissmap "$swissmap_cache"
build_case tcmalloc "$tcmalloc_cache"
build_case stl-cord "$src"

bin_dir="$PKG_DIR/fleetbench/bin"
distribution_dir="$PKG_DIR/fleetbench/distributions"
mkdir -p "$bin_dir" "$distribution_dir"
for case_name in proto swissmap tcmalloc stl-cord; do
    binary="$WORKLOAD_BUILD_DIR/cmake/$case_name/fleetbench-$case_name"
    if [ ! -x "$binary" ]; then
        echo "expected Fleetbench binary not produced: $binary" >&2
        exit 1
    fi
    install -Dm755 "$binary" "$bin_dir/fleetbench-$case_name"
done
install -Dm755 "$WORKLOAD_DIR/run.sh" "$PKG_DIR/fleetbench/run.sh"
for profile in 1 5 8; do
    csv="$tcmalloc_cache/fleetbench/fleetbench/tcmalloc/distributions/TCMALLOC_$profile.csv"
    if [ ! -f "$csv" ]; then
        echo "missing TCMalloc distribution file: $csv" >&2
        exit 1
    fi
    install -Dm644 "$csv" "$distribution_dir/TCMALLOC_$profile.csv"
done

{
    printf 'compiler=%s\n' "$compiler_id"
    printf 'sysroot=%s\n' "$sysroot"
    printf 'march=%s\n' "$FLEETBENCH_MARCH"
    printf 'mabi=%s\n' "$FLEETBENCH_MABI"
    printf 'optimization=%s\n' "$FLEETBENCH_OPT_FLAGS"
    for case_name in proto swissmap tcmalloc stl-cord; do
        binary="$bin_dir/fleetbench-$case_name"
        if "$readelf" -l "$binary" | grep INTERP >/dev/null; then
            echo "fleetbench-$case_name must be statically linked" >&2
            exit 1
        fi
        arch="$("$readelf" -A "$binary" | grep -m1 'Tag_RISCV_arch' | sed 's/^[[:space:]]*//' || true)"
        printf 'case=%s static=yes %s\n' "$case_name" "$arch"
    done
} > "$PKG_DIR/fleetbench/build-info.txt"

for case_name in proto swissmap tcmalloc stl-cord; do
    "$strip" "$bin_dir/fleetbench-$case_name"
done
