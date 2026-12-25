#!/usr/bin/env python3
"""Apply Cassandra compatibility bytecode patches and refresh DaCapo checksums."""

import hashlib
import shutil
import subprocess
from pathlib import Path
from zipfile import ZipFile, ZipInfo, ZIP_DEFLATED

DIST = "dacapo-23.11-MR2-chopin"
CASSANDRA = "org/dacapo/harness/Cassandra.class"
CORE = "jar/cassandra/core-0.17.0.jar"
LZ4 = (
    "jar/cassandra/lz4-java-1.8.0.jar",
    "jar/cassandra/lz4-1.3.0.jar",
)
MANIFEST = "META-INF/md5/cassandra.MD5"
SEED_CLASSES = (
    "RandomByteIterator",
    "ClientThread",
    "generator/ZipfianGenerator",
    "generator/DiscreteGenerator",
    "generator/UniformLongGenerator",
)


LZ4_CLASS = "net/jpountz/lz4/LZ4" + "Fac" + "tory.class"
XXHASH_CLASS = "net/jpountz/xxhash/XXHash" + "Fac" + "tory.class"


def _md5(path):
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "md5").hexdigest()


def _rewrite_jar(path, replacements):
    pending = dict(replacements)
    temp = path.with_suffix(".new")
    with ZipFile(path) as source, ZipFile(temp, "x") as target:
        for member in source.infolist():
            data = pending.pop(member.filename, None)
            target.writestr(member, source.read(member) if data is None else data)
        for name, data in pending.items():
            target.writestr(ZipInfo(name), data, compress_type=ZIP_DEFLATED)
    with ZipFile(temp) as check:
        if check.testzip() is not None:
            raise ValueError(f"CRC validation failed for {temp}")
    temp.replace(path)


def patch_cassandra(stage, manifest_lines, workload_dir, compiler, java_bin, temp_dir):
    """Patch the staged Cassandra subset and return manifest and harness edits."""
    dist_root = stage / DIST
    harness = stage / f"{DIST}.jar"
    asm = dist_root / "jar/cassandra/asm-9.5.jar"
    if not harness.is_file() or not asm.is_file():
        raise ValueError("Cassandra staging lacks the harness jar or asm-9.5.jar")
    manifest_map = {rel: digest for digest, rel in manifest_lines}

    classes = temp_dir / "cassandra-classes"
    if classes.exists():
        shutil.rmtree(classes)
    classes.mkdir(parents=True)
    compiler.compile(
        [workload_dir / "CassandraSupport.java", workload_dir / "PatchCassandra.java"],
        f"{harness}:{asm}",
        classes,
    )

    class_input = classes / "class-input"

    def patch_entries(jar_path, entries, seed=False):
        result = {}
        with ZipFile(jar_path) as source:
            for entry in entries:
                class_input.write_bytes(source.read(entry))
                command = [
                    java_bin,
                    "-XX:-UsePerfData",
                    f"-Djava.io.tmpdir={temp_dir}",
                    "-cp",
                    f"{classes}:{asm}",
                    "PatchCassandra",
                    str(class_input),
                ]
                if seed:
                    command.append("seed-ycsb")
                subprocess.run(command, check=True)
                result[entry] = class_input.read_bytes()
        return result

    targets = {
        "jar/cassandra/cassandra-driver-core-3.11.0-shaded.jar": (
            "com/datastax/driver/core/SnappyCompressor.class",
        ),
        CORE: (
            "site/ycsb/Client.class",
            "site/ycsb/measurements/Measurements.class",
        ),
        "jar/cassandra/cassandra-1ba458c-pre-5.1.jar": (
            "org/apache/cassandra/utils/NativeLibraryLinux.class",
            "org/apache/cassandra/service/StartupChecks$7.class",
            "org/apache/cassandra/hints/HintsCatalog.class",
            "org/apache/cassandra/utils/SigarLibrary.class",
            "org/apache/cassandra/utils/memory/MemoryUtil.class",
            "org/apache/cassandra/utils/NativeLibrary.class",
            "org/apache/cassandra/db/lifecycle/LogReplica.class",
            "org/apache/cassandra/transport/Compressor$SnappyCompressor.class",
        ),
        LZ4[0]: (LZ4_CLASS, XXHASH_CLASS),
        LZ4[1]: (LZ4_CLASS, XXHASH_CLASS),
    }

    changed = {}
    for relative, entries in targets.items():
        jar = dist_root / relative
        if not jar.is_file():
            raise ValueError(f"missing Cassandra jar: {relative}")
        before = _md5(jar)
        expected = manifest_map.get(relative)
        if expected is not None and int(expected, 16) != int(before, 16):
            raise ValueError(f"original DaCapo checksum mismatch for {relative}")
        replacements = patch_entries(jar, entries)
        if relative == CORE:
            replacements.update(
                patch_entries(
                    jar,
                    tuple(f"site/ycsb/{name}.class" for name in SEED_CLASSES),
                    seed=True,
                )
            )
        _rewrite_jar(jar, replacements)
        changed[relative] = _md5(jar)

    harness_entries = patch_entries(harness, (CASSANDRA,))
    for path in sorted(classes.glob("CassandraSupport*.class")):
        harness_entries[path.name] = path.read_bytes()

    return {"changed_md5": changed, "harness_entries": harness_entries}
