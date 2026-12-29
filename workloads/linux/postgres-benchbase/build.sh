#!/usr/bin/env bash
# Build the shared PostgreSQL 17 + OpenJDK 21 + BenchBase Postgres runtime
# into an uncompressed common package tree. All work happens in node-local
# temporary storage; the finished tree is archived atomically to NFS.
set -euo pipefail

: "${WORKLOAD_DIR:?WORKLOAD_DIR is required}"
: "${WORKLOAD_BUILD_DIR:?WORKLOAD_BUILD_DIR is required}"
: "${DOWNLOAD_DIR:?DOWNLOAD_DIR is required}"
: "${COMMON_ARCHIVE:?COMMON_ARCHIVE is required}"
: "${CROSS_COMPILE:?CROSS_COMPILE is required}"

readonly dist_tgz="${POSTGRES_BENCHBASE_DIST_TGZ:-}"
readonly seed_tar="${POSTGRES_BENCHBASE_SEED_TAR:-}"
readonly random_seed="${POSTGRES_BENCHBASE_SEED:-20261226}"

case "$random_seed" in
    ''|*[!0-9]*) echo "[postgres-benchbase] POSTGRES_BENCHBASE_SEED must be an integer in the range 0..2147483647: $random_seed" >&2; exit 1 ;;
esac
seed_norm="${random_seed#"${random_seed%%[!0]*}"}"
[ -z "$seed_norm" ] && seed_norm=0
if [ "${#seed_norm}" -gt 10 ] || { [ "${#seed_norm}" -eq 10 ] && [ "$seed_norm" -gt 2147483647 ]; }; then
    echo "[postgres-benchbase] POSTGRES_BENCHBASE_SEED must be an integer in the range 0..2147483647: $random_seed" >&2
    exit 1
fi

work_root=""
archive_tmp="${COMMON_ARCHIVE}.tmp"
cleanup() {
    rc=$?
    trap - EXIT
    if [ -n "$work_root" ] && [ -d "$work_root" ]; then
        rm -rf -- "$work_root" 2>/dev/null || true
    fi
    if [ "$rc" -ne 0 ]; then
        rm -f -- "$archive_tmp" 2>/dev/null || true
    fi
    exit "$rc"
}
trap cleanup EXIT

# Older revisions unpacked the shared tree directly on NFS. Move or remove any
# leftover package directory without blocking the new local build.
legacy_package="$WORKLOAD_BUILD_DIR/package"
if [ -e "$legacy_package" ] || [ -L "$legacy_package" ]; then
    if ! rm -rf -- "$legacy_package" 2>/dev/null; then
        stale_package="${legacy_package}.stale.$$"
        if mv -- "$legacy_package" "$stale_package" 2>/dev/null; then
            echo "[postgres-benchbase] moved busy legacy package tree to $stale_package" >&2
        else
            echo "[postgres-benchbase] could not remove legacy package tree; continuing with local /tmp build" >&2
        fi
    fi
fi

if [ ! -d "$DOWNLOAD_DIR" ] || ! compgen -G "$DOWNLOAD_DIR/*.deb" >/dev/null; then
    echo "[postgres-benchbase] downloaded Debian packages are missing from $DOWNLOAD_DIR" >&2
    exit 1
fi
mkdir -p "$(dirname "$COMMON_ARCHIVE")"

work_root="$(mktemp -d "${TMPDIR:-/tmp}/wb-postgres-common.XXXXXX")"
readonly package_root="$work_root/package"
readonly chroot_dir="$package_root/opt/debian"
readonly guest_dir="$chroot_dir/postgres-benchbase"
mkdir -p "$chroot_dir"

supports_full_jdk() {
    java -m jdk.compiler/com.sun.tools.javac.Main -version >/dev/null 2>&1
}

for deb in "$DOWNLOAD_DIR"/*.deb; do
    base="${deb##*/}"
    case "$base" in
        util-linux_*)
            # Only setpriv is needed from util-linux; avoid pulling in the
            # unused util-linux CLI dependency closure.
            mkdir -p "$work_root/util-linux"
            dpkg-deb -x "$deb" "$work_root/util-linux"
            ;;
        iproute2_*)
            # Only /usr/bin/ip is needed for loopback quickack route metrics.
            mkdir -p "$work_root/iproute2"
            dpkg-deb -x "$deb" "$work_root/iproute2"
            ;;
        *)
            dpkg-deb -x "$deb" "$chroot_dir"
            ;;
    esac
done
if [ -f "$work_root/util-linux/usr/bin/setpriv" ]; then
    install -Dm755 "$work_root/util-linux/usr/bin/setpriv" "$chroot_dir/usr/bin/setpriv"
fi
if [ -f "$work_root/iproute2/usr/bin/ip" ]; then
    install -Dm755 "$work_root/iproute2/usr/bin/ip" "$chroot_dir/usr/bin/ip"
fi
mkdir -p "$chroot_dir/usr/sbin"
ln -sfn ../bin/ip "$chroot_dir/usr/sbin/ip"

# Debian trixie packages are merged-usr; recreate the root links inside the
# private chroot instead of modifying the host filesystem.
for link in bin lib sbin; do
    rm -rf "$chroot_dir/$link"
    ln -s "usr/$link" "$chroot_dir/$link"
done

mkdir -p "$chroot_dir"/{dev,proc,sys,tmp,work,root,postgres-benchbase/xml} \
    "$chroot_dir/etc/alternatives" "$chroot_dir/etc/default"
chmod 1777 "$chroot_dir/tmp"
chmod 0755 "$chroot_dir/work"

cat > "$chroot_dir/etc/passwd" <<'PASSWD'
root:x:0:0:root:/root:/bin/sh
postgres:x:100:100:PostgreSQL:/work:/bin/sh
PASSWD
cat > "$chroot_dir/etc/group" <<'GROUP'
root:x:0:
postgres:x:100:
GROUP
printf '127.0.0.1 localhost\n' > "$chroot_dir/etc/hosts"
printf 'passwd: files\ngroup: files\nhosts: files\n' > "$chroot_dir/etc/nsswitch.conf"
ln -sfn /usr/lib/jvm/java-21-openjdk-riscv64/bin/java \
    "$chroot_dir/etc/alternatives/java"
rm -f "$chroot_dir/usr/bin/java"
ln -s /etc/alternatives/java "$chroot_dir/usr/bin/java"

# Keep license material (usr/share/common-licenses, per-package copyright
# files, and OpenJDK legal/) while removing non-license documentation, locales,
# and systemd/init integration the guest never uses.
if [ -d "$chroot_dir/usr/share/doc" ]; then
    find "$chroot_dir/usr/share/doc" -mindepth 1 -type f ! -name 'copyright*' -delete
    find "$chroot_dir/usr/share/doc" -mindepth 1 -type l -delete
    find "$chroot_dir/usr/share/doc" -mindepth 1 -depth -type d -empty -delete
fi
rm -rf \
    "$chroot_dir/usr/share/man" \
    "$chroot_dir/usr/share/locale" \
    "$chroot_dir/usr/share/i18n" \
    "$chroot_dir/usr/share/info" \
    "$chroot_dir/usr/share/lintian" \
    "$chroot_dir/usr/share/menu" \
    "$chroot_dir/usr/share/apport" \
    "$chroot_dir/usr/share/bash-completion" \
    "$chroot_dir/usr/share/gcc" \
    "$chroot_dir/usr/lib/systemd" \
    "$chroot_dir/usr/share/systemd" \
    "$chroot_dir/usr/lib/tmpfiles.d" \
    "$chroot_dir/usr/lib/udev" \
    "$chroot_dir/etc/logcheck" \
    "$chroot_dir/etc/apparmor.d" \
    "$chroot_dir/etc/init.d" \
    "$chroot_dir/etc/logrotate.d" \
    "$chroot_dir/etc/postgresql" \
    "$chroot_dir/etc/postgresql-common" \
    "$chroot_dir/var/lib/apt" \
    "$chroot_dir/var/lib/postgresql" \
    "$chroot_dir/var/cache/apt" \
    "$chroot_dir/var/cache/ldconfig" \
    "$chroot_dir/usr/share/postgresql/17/man" \
    "$chroot_dir/usr/lib/jvm/java-21-openjdk-riscv64/man" \
    "$chroot_dir/usr/lib/jvm/java-21-openjdk-riscv64/docs"
if [ -d "$chroot_dir/var/log" ]; then
    find "$chroot_dir/var/log" -mindepth 1 -delete
fi

keep_pg=" postgres initdb pg_ctl pg_isready pg_controldata psql createdb "
for path in "$chroot_dir"/usr/lib/postgresql/17/bin/*; do
    [ -e "$path" ] || [ -L "$path" ] || continue
    name="${path##*/}"
    case "$keep_pg" in
        *" $name "*) ;;
        *) rm -f "$path" ;;
    esac
done

for path in \
    usr/lib/postgresql/17/bin/postgres \
    usr/lib/postgresql/17/bin/initdb \
    usr/lib/postgresql/17/bin/pg_ctl \
    usr/lib/postgresql/17/bin/pg_isready \
    usr/lib/postgresql/17/bin/pg_controldata \
    usr/lib/postgresql/17/bin/psql \
    usr/lib/postgresql/17/bin/createdb \
    usr/share/postgresql/17/postgres.bki \
    usr/bin/setpriv \
    usr/bin/ip \
    usr/bin/busybox \
    usr/bin/dash \
    usr/lib/jvm/java-21-openjdk-riscv64/bin/java \
    etc/passwd etc/group etc/hosts etc/nsswitch.conf etc/alternatives/java; do
    if [ ! -e "$chroot_dir/$path" ] && [ ! -L "$chroot_dir/$path" ]; then
        echo "[postgres-benchbase] missing runtime path in chroot: $path" >&2
        exit 1
    fi
done

readonly compiler="${CROSS_COMPILE}gcc"
if ! command -v "$compiler" >/dev/null 2>&1; then
    echo "[postgres-benchbase] cross compiler not found: $compiler" >&2
    exit 1
fi
compiler_version="$("$compiler" --version 2>/dev/null || true)"
if [ -z "$compiler_version" ]; then
    echo "[postgres-benchbase] cross compiler failed --version check: $compiler" >&2
    exit 1
fi
compiler_version="$(printf '%s\n' "$compiler_version" | sed -n '1p')"
"$compiler" -O2 -static -o "$chroot_dir/usr/bin/nemu-trap" \
    "$WORKLOAD_DIR/nemu-trap.c"
chmod 0755 "$chroot_dir/usr/bin/nemu-trap"
readelf_cmd="${CROSS_COMPILE}readelf"
if [ ! -x "$readelf_cmd" ]; then
    readelf_cmd="$(command -v readelf || true)"
fi
if [ -n "$readelf_cmd" ] && "$readelf_cmd" -l "$chroot_dir/usr/bin/nemu-trap" | grep INTERP >/dev/null; then
    echo "[postgres-benchbase] nemu-trap must be statically linked" >&2
    exit 1
fi

source_tgz="$DOWNLOAD_DIR/benchbase-v2023.tar.gz"
if [ ! -f "$source_tgz" ]; then
    echo "[postgres-benchbase] missing downloaded archive: $source_tgz" >&2
    exit 1
fi
if ! command -v java >/dev/null 2>&1; then
    echo "[postgres-benchbase] Java 21 JDK is required for the BenchBase overlay; set POSTGRES_BENCHBASE_DIST_TGZ to skip Maven" >&2
    exit 1
fi
java_version="$(java -version 2>&1)"
case "$java_version" in
    *'"21.'*) ;;
    *)
        echo "[postgres-benchbase] Java 21 JDK is required; found: $(printf '%s\n' "$java_version" | sed -n '1p')" >&2
        echo "[postgres-benchbase] pass POSTGRES_BENCHBASE_DIST_TGZ=/path/to/benchbase-postgres.tgz to skip Maven" >&2
        exit 1
        ;;
esac
if ! supports_full_jdk; then
    echo "[postgres-benchbase] a full Java 21 JDK (with jdk.compiler) is required to compile the BenchBase overlay" >&2
    exit 1
fi
benchbase_src="$work_root/benchbase-src"
mkdir -p "$benchbase_src"
tar -xzf "$source_tgz" -C "$benchbase_src" --strip-components=1

if [ -n "$dist_tgz" ]; then
    if [ ! -f "$dist_tgz" ]; then
        echo "[postgres-benchbase] POSTGRES_BENCHBASE_DIST_TGZ not found: $dist_tgz" >&2
        exit 1
    fi
    benchbase_tgz="$dist_tgz"
    acquisition="prebuilt"
else
    maven_tgz="$DOWNLOAD_DIR/apache-maven-3.9.9-bin.tar.gz"
    if [ ! -f "$maven_tgz" ]; then
        echo "[postgres-benchbase] missing downloaded archive: $maven_tgz" >&2
        exit 1
    fi
    python3 - "$benchbase_src/pom.xml" <<'PY'
import sys
from pathlib import Path

pom = Path(sys.argv[1])
text = pom.read_text()
changed = False
if "<tarLongFileMode>" not in text:
    marker = "<finalName>${project.artifactId}-${classifier}</finalName>"
    if text.count(marker) != 1:
        raise SystemExit("unexpected BenchBase pom.xml: assembly finalName missing")
    text = text.replace(
        marker,
        marker + "\n                    <tarLongFileMode>posix</tarLongFileMode>",
        1,
    )
    changed = True
if "<failOnNoGitDirectory>false</failOnNoGitDirectory>" not in text:
    if "<failOnNoGitDirectory>true</failOnNoGitDirectory>" in text:
        text = text.replace(
            "<failOnNoGitDirectory>true</failOnNoGitDirectory>",
            "<failOnNoGitDirectory>false</failOnNoGitDirectory>",
            1,
        )
    elif "<failOnNoGitDirectory>" not in text:
        marker = "<verbose>true</verbose>"
        if text.count(marker) != 1:
            raise SystemExit("unexpected BenchBase pom.xml: git plugin verbose marker missing")
        text = text.replace(
            marker,
            marker + "\n                    <failOnNoGitDirectory>false</failOnNoGitDirectory>",
            1,
        )
    changed = True
if changed:
    pom.write_text(text)
PY

    maven_dir="$work_root/apache-maven-3.9.9"
    mkdir -p "$maven_dir"
    tar -xzf "$maven_tgz" -C "$maven_dir" --strip-components=1
    m2_repo="$work_root/m2-repo"
    maven_home="$work_root/maven-home"
    mkdir -p "$m2_repo" "$maven_home"
    maven_log="$work_root/benchbase-maven.log"
    printf '[postgres-benchbase] Building BenchBase v2023 (postgres profile) with Maven\n'
    if ! (
        cd "$benchbase_src"
        MAVEN_OPTS="-Duser.home=$maven_home" "$maven_dir/bin/mvn" -B \
            -Dmaven.repo.local="$m2_repo" -Dmaven.test.skip=true -DskipTests \
            -Ddescriptors=src/main/assembly/tgz.xml \
            -Dmaven.gitcommitid.skip=true \
            -P postgres package
    ) >"$maven_log" 2>&1; then
        tail -n 80 "$maven_log" >&2 || true
        echo "[postgres-benchbase] Maven build of BenchBase failed" >&2
        exit 1
    fi
    benchbase_tgz="$benchbase_src/target/benchbase-postgres.tgz"
    if [ ! -f "$benchbase_tgz" ]; then
        echo "[postgres-benchbase] Maven build did not produce $benchbase_tgz" >&2
        exit 1
    fi
    acquisition="maven"
fi

tgz_list="$work_root/benchbase-tgz.list"
tar -tzf "$benchbase_tgz" > "$tgz_list"
for required in \
    benchbase-postgres/benchbase.jar \
    benchbase-postgres/config/plugin.xml \
    benchbase-postgres/data/twitter/twitter_tweetids.txt \
    benchbase-postgres/data/twitter/twitter_user_ids.txt; do
    if ! grep -Fx "$required" "$tgz_list" >/dev/null; then
        echo "[postgres-benchbase] $benchbase_tgz is missing $required" >&2
        exit 1
    fi
done

benchbase_stage="$work_root/benchbase-stage"
mkdir -p "$benchbase_stage"
tar -xzf "$benchbase_tgz" -C "$benchbase_stage"
# Only the four shipped OLTP benchmarks are packaged; drop the unused TPC-H and
# templated data files while keeping the Twitter trace files.
rm -rf "$benchbase_stage/benchbase-postgres/data/tpch-sf0.01" \
    "$benchbase_stage/benchbase-postgres/data/tpch-sf0.1" \
    "$benchbase_stage/benchbase-postgres/data/templated"
rm -rf "$guest_dir/benchbase-postgres"
mkdir -p "$guest_dir"
cp -a "$benchbase_stage/benchbase-postgres" "$guest_dir/benchbase-postgres"

# Patch the deterministic BenchBase sources, compile the count-mode overlay
# against the acquired kit, and verify classpath precedence.
overlay_src="$work_root/overlay-src"
python3 "$WORKLOAD_DIR/patch_benchbase.py" \
    --source-root "$benchbase_src" \
    --output-dir "$overlay_src" \
    --hook-source "$WORKLOAD_DIR/FactoryPgBenchBase.java" \
    --random-seed "$random_seed" \
    --dist-tgz "$benchbase_tgz" \
    --classes-dir "$guest_dir/classes"
for class_file in \
    com/oltpbenchmark/FactoryPgBenchBase.class \
    com/oltpbenchmark/ThreadBench.class \
    com/oltpbenchmark/api/Worker.class \
    com/oltpbenchmark/Phase.class \
    com/oltpbenchmark/distributions/Utils.class \
    com/oltpbenchmark/benchmarks/smallbank/procedures/DepositChecking.class \
    com/oltpbenchmark/benchmarks/twitter/procedures/InsertTweet.class; do
    if [ ! -f "$guest_dir/classes/$class_file" ]; then
        echo "[postgres-benchbase] missing compiled overlay class: $class_file" >&2
        exit 1
    fi
done

install -Dm755 "$WORKLOAD_DIR/launch.sh" "$package_root/postgres-benchbase/launch.sh"
install -Dm644 "$WORKLOAD_DIR/inittab" "$package_root/etc/inittab"
install -Dm755 "$WORKLOAD_DIR/run.sh" "$guest_dir/run.sh"
install -Dm755 "$WORKLOAD_DIR/validate_results.sh" "$guest_dir/validate_results.sh"

if [ -n "$seed_tar" ]; then
    if [ ! -f "$seed_tar" ]; then
        echo "[postgres-benchbase] POSTGRES_BENCHBASE_SEED_TAR not found: $seed_tar" >&2
        exit 1
    fi
    install -Dm644 "$seed_tar" "$guest_dir/seeded_pg_data.tar.gz"
fi

benchbase_sha="$(sha256sum "$benchbase_tgz" | cut -d' ' -f1)"
{
    printf 'benchbase_source=cmu-db/benchbase-v2023\n'
    printf 'benchbase_acquisition=%s\n' "$acquisition"
    printf 'benchbase_postgres_tgz_sha256=%s\n' "$benchbase_sha"
    printf 'benchbase_hook=ss-pg-benchbase-count-mode\n'
    printf 'postgres_benchbase_seed=%s\n' "$random_seed"
    printf 'compiler=%s\n' "$compiler_version"
    printf 'seeded_pg_data=%s\n' "$([ -n "$seed_tar" ] && echo 1 || echo 0)"
    for deb in "$DOWNLOAD_DIR"/*.deb; do
        printf 'deb=%s\n' "${deb##*/}"
    done
} > "$guest_dir/build-info.txt"

tar -C "$package_root" -cf "$archive_tmp" .
mv -f -- "$archive_tmp" "$COMMON_ARCHIVE"
printf '[postgres-benchbase] Wrote %s\n' "$COMMON_ARCHIVE"
