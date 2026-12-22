#!/usr/bin/env python3
"""Stage the per-case Renaissance 0.16.2 payload from the pinned GPL suite JAR.

The suite JAR is the immutable release artifact pinned in links.txt. Instead of
packing every benchmark module into each initramfs, each case retains only the
module closure it executes (plus the bytecode adaptations verified for the
Finagle HTTP and Neo4j Analytics benchmarks).
"""

import argparse
import hashlib
import io
import json
import re
import struct
import subprocess
import tempfile
import zipfile
from pathlib import Path

SOURCE_SHA256 = "03718ba2c62b497456e5f034ce6a23797bbd4a713b63bcf6ada8c7b935d2c10d"
SIGNATURE = re.compile(r"META-INF/(?:[^/]+\.(?:SF|RSA|DSA|EC)|SIG-[^/]+)$", re.I)
NATIVE = re.compile(r"\.(?:so(?:\.\d+)*|dll|dylib|jnilib)$", re.I)
OPTIONAL_NATIVE_JAR = re.compile(
    r"(?:/zstd-jni-[^/]+|/netty-transport-native-epoll-[^/]+-linux-[^/]+"
    r"|/netty-tcnative-boringssl-static-[^/]+-(?:linux|osx|windows)-[^/]+)\.jar$"
)
FINAGLE_MODULE_JAR = "unique/twitter-finagle/twitter-finagle_2.13-0.16.2.jar"
FINAGLE_CLASSES = (
    "org/renaissance/twitter/finagle/FinagleHttp.class",
    "org/renaissance/twitter/finagle/FinagleHttp$WorkerThread.class",
)
NEO4J_MODULE_JAR = "unique/neo4j/neo4j_2.13-0.16.2.jar"
NEO4J_SOURCE_SHA = "e52ed80d17dfb5adeef700d8580ad97e62742e4a7fa87824f464c19b103b9c13"
NEO4J_CLASS = "org/renaissance/neo4j/analytics/AnalyticsBenchmark.class"
NEO4J_OLD_TIMEOUT = 100
NEO4J_NEW_TIMEOUT = 3600
NEO4J_WAIT_SIGNATURE = b"\x14\x01\x1d\xb2\x01\x24\xb9\x01\x28\x05\x00"
JNA_RESOURCE = "com/sun/jna/linux-riscv64/libjnidispatch.so"

MODULE_SETS = {
    "dotty": ("scala-dotty", "renaissance-harness_3"),
    "finagle-http": ("twitter-finagle", "renaissance-harness_3", "renaissance-core"),
    "finagle-chirper": (
        "twitter-finagle",
        "renaissance-core",
        "renaissance-harness_2.13",
        "renaissance-harness_3",
    ),
    "movie-lens": (
        "apache-spark",
        "renaissance-core",
        "renaissance-harness_2.13",
        "renaissance-harness_3",
    ),
    "neo4j-analytics": ("neo4j", "renaissance-core", "renaissance-harness_2.13"),
}


def sha256_file(path):
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def read_properties(data):
    properties = {}
    for line in data.decode("utf-8").splitlines():
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        properties[key] = value
    return properties


def module_deps(suite, modules, *, mutate=None):
    properties = read_properties(suite.read("modules.properties"))
    missing = [module for module in modules if module not in properties]
    if missing:
        raise ValueError(f"Renaissance modules.properties lacks: {missing}")
    deps = {module: properties[module].split(",") for module in modules}
    if mutate is not None:
        mutate(deps)
    wanted = set().union(*deps.values())
    names = set(suite.namelist())
    absent = sorted(wanted - names)
    if absent:
        raise ValueError(f"Renaissance suite JAR lacks module entries: {absent[:5]}")
    return deps


def rewrite_modules_filter_omitted(data, module_deps_map):
    lines = []
    for line in data.decode("utf-8").splitlines():
        key, sep, _ = line.partition("=")
        if sep and key in module_deps_map:
            line = key + sep + ",".join(module_deps_map[key])
        lines.append(line)
    return ("\n".join(lines) + "\n").encode("utf-8")


def rewrite_modules_selected_only(modules, module_deps_map):
    return "".join(
        f"{module}={','.join(module_deps_map[module])}\n" for module in modules
    ).encode("utf-8")


def write_reduced(
    suite,
    output_path,
    module_deps_map,
    *,
    rewrite_benchmarks=None,
    rewrite_modules=None,
    replace_entry=None,
):
    wanted = set().union(*module_deps_map.values())
    names = set(suite.namelist())
    missing = sorted(wanted - names)
    if missing:
        raise ValueError(f"Renaissance suite JAR lacks module entries: {missing[:5]}")
    signatures = [name for name in names if SIGNATURE.fullmatch(name)]
    if signatures:
        raise ValueError("cannot trim a signed Renaissance launcher")
    produced = set()
    with zipfile.ZipFile(output_path, "w") as out:
        for entry in suite.infolist():
            name = entry.filename
            if name.endswith(".jar") and name not in wanted:
                continue
            data = suite.read(name)
            if replace_entry is not None and name in replace_entry:
                data = replace_entry[name](data)
            if name == "benchmarks.properties" and rewrite_benchmarks is not None:
                data = rewrite_benchmarks(data)
            elif name == "modules.properties" and rewrite_modules is not None:
                data = rewrite_modules(data, module_deps_map)
            out.writestr(entry, data)
            if name.endswith(".jar"):
                produced.add(name)
    if produced != wanted:
        raise ValueError("reduced launcher JAR contents differ from module closure")
    with zipfile.ZipFile(output_path) as check:
        damaged = check.testzip()
        if damaged is not None:
            raise ValueError(f"reduced launcher JAR CRC failure: {damaged}")


def verify_closure(output_path, expected, modules=None):
    with zipfile.ZipFile(output_path) as jar:
        actual = {name for name in jar.namelist() if name.endswith(".jar")}
        declared = set()
        for line in jar.read("modules.properties").decode("utf-8").splitlines():
            key, sep, value = line.partition("=")
            if not sep or not key or key.startswith("#"):
                continue
            if modules is not None and key not in modules:
                continue
            declared.update(item for item in value.split(",") if item)
    if actual != expected or declared != expected:
        raise ValueError("reduced JAR closure differs from declared modules")


def make_finagle_patch(suite, module_deps_map, tools_dir):
    wanted = set().union(*module_deps_map.values())
    omitted = {name for name in wanted if OPTIONAL_NATIVE_JAR.search(name)}
    discovered = set()
    for name in sorted(wanted):
        data = suite.read(name)
        with zipfile.ZipFile(io.BytesIO(data)) as nested:
            if any(NATIVE.search(entry) for entry in nested.namelist()):
                discovered.add(name)
    if discovered != omitted:
        raise ValueError(
            f"Unexpected optional-native JAR set: {sorted(discovered ^ omitted)}"
        )
    for module in module_deps_map:
        module_deps_map[module] = [
            name for name in module_deps_map[module] if name not in omitted
        ]

    asm_jar = tools_dir / "asm-9.7.1.jar"
    patch_classes = tools_dir / "patch-classes"
    if not asm_jar.is_file() or not (patch_classes / "PatchFinagle.class").is_file():
        raise ValueError("Finagle patch tools are missing; rebuild the common stamp")

    def patch_module(data):
        with zipfile.ZipFile(io.BytesIO(data)) as module:
            members = set(module.namelist())
            if not set(FINAGLE_CLASSES).issubset(members):
                raise ValueError("Finagle module is missing expected classes")
            if any(SIGNATURE.fullmatch(name) for name in members):
                raise ValueError("Cannot adapt a signed Finagle module")
            patched = io.BytesIO()
            with tempfile.TemporaryDirectory(prefix="renaissance-finagle-") as directory:
                directory = Path(directory)
                with zipfile.ZipFile(patched, "w") as out:
                    for member in module.infolist():
                        content = module.read(member)
                        if member.filename in FINAGLE_CLASSES:
                            class_file = directory / Path(member.filename).name
                            class_file.write_bytes(content)
                            subprocess.run(
                                [
                                    "java",
                                    "-XX:-UsePerfData",
                                    f"-Djava.io.tmpdir={directory}",
                                    "-cp",
                                    f"{asm_jar}:{patch_classes}",
                                    "PatchFinagle",
                                    str(class_file),
                                ],
                                check=True,
                            )
                            content = class_file.read_bytes()
                        out.writestr(member, content)
            return patched.getvalue()

    return patch_module


def prepare_dotty(suite, output_dir):
    modules = MODULE_SETS["dotty"]
    deps = module_deps(suite, modules)
    write_reduced(suite, output_dir / "renaissance-dotty.jar", deps)


def prepare_finagle_http(suite, output_dir, tools_dir):
    modules = MODULE_SETS["finagle-http"]
    deps = module_deps(suite, modules)
    patch_module = make_finagle_patch(suite, deps, tools_dir)
    wanted = set().union(*deps.values())
    output = output_dir / "renaissance-finagle-http.jar"
    write_reduced(
        suite,
        output,
        deps,
        rewrite_modules=rewrite_modules_filter_omitted,
        replace_entry={FINAGLE_MODULE_JAR: patch_module},
    )
    verify_closure(output, wanted, modules)


def prepare_finagle_chirper(suite, output_dir):
    modules = MODULE_SETS["finagle-chirper"]
    deps = module_deps(suite, modules)
    dropped = "shared/zstd-jni-1.5.6-7.jar"
    if dropped not in deps["twitter-finagle"]:
        raise ValueError("expected optional Zstd codec in pinned Finagle module")
    deps["twitter-finagle"].remove(dropped)
    benchmark = suite.read("benchmarks.properties").splitlines()
    benchmark = b"\n".join(
        row for row in benchmark if row.startswith(b"benchmark.finagle-chirper.")
    ) + b"\n"
    if b"benchmark.finagle-chirper.module=twitter-finagle\n" not in benchmark:
        raise ValueError("Chirper module missing from pinned metadata")
    wanted = set().union(*deps.values())
    output = output_dir / "renaissance-finagle-chirper.jar"
    write_reduced(
        suite,
        output,
        deps,
        rewrite_benchmarks=lambda _data: benchmark,
        rewrite_modules=lambda data, deps_map: rewrite_modules_selected_only(modules, deps_map),
    )
    verify_closure(output, wanted)


def prepare_movie_lens(suite, output_dir):
    modules = MODULE_SETS["movie-lens"]
    deps = module_deps(suite, modules)
    with zipfile.ZipFile(io.BytesIO(suite.read("single/movie-lens.jar"))) as standalone:
        benchmark = standalone.read("benchmarks.properties")
    if b"benchmark.movie-lens.module=apache-spark" not in benchmark:
        raise ValueError("unexpected standalone movie-lens metadata")
    wanted = set().union(*deps.values())
    output = output_dir / "renaissance-movie-lens.jar"
    write_reduced(
        suite,
        output,
        deps,
        rewrite_benchmarks=lambda _data: benchmark,
        rewrite_modules=lambda data, deps_map: rewrite_modules_selected_only(modules, deps_map),
    )
    verify_closure(output, wanted)


def extend_neo4j_timeout(data):
    stream = io.BytesIO(data)
    if stream.read(4) != b"\xca\xfe\xba\xbe":
        raise ValueError("bad Neo4j class header")
    stream.read(4)
    (count,) = struct.unpack(">H", stream.read(2))
    sizes = {
        3: 4, 4: 4, 5: 8, 6: 8, 7: 2, 8: 2, 9: 4, 10: 4,
        11: 4, 12: 4, 15: 3, 16: 2, 17: 4, 18: 4, 19: 2, 20: 2,
    }
    index = 1
    target = None
    while index < count:
        tag = stream.read(1)[0]
        if tag == 1:
            (length,) = struct.unpack(">H", stream.read(2))
        else:
            length = sizes[tag]
        offset = stream.tell()
        value = stream.read(length)
        if index == 285:
            if tag != 5 or struct.unpack(">q", value)[0] != NEO4J_OLD_TIMEOUT:
                raise ValueError("unexpected Neo4j index wait constant")
            target = offset
        index += 2 if tag in (5, 6) else 1
    if target is None or data[stream.tell():].count(NEO4J_WAIT_SIGNATURE) != 1:
        raise ValueError("unexpected Neo4j index wait bytecode")
    patched = data[:target] + struct.pack(">q", NEO4J_NEW_TIMEOUT) + data[target + 8:]
    changed = [i for i, (a, b) in enumerate(zip(data, patched)) if a != b]
    if len(patched) != len(data) or not changed or not all(target <= i < target + 8 for i in changed):
        raise ValueError("Neo4j index timeout patch changed unexpected bytes")
    return patched


def patch_neo4j_module(data):
    if hashlib.sha256(data).hexdigest() != NEO4J_SOURCE_SHA:
        raise ValueError("unexpected upstream Neo4j module hash")
    output = io.BytesIO()
    changed = []
    with zipfile.ZipFile(io.BytesIO(data)) as source, zipfile.ZipFile(output, "w") as dest:
        for entry in source.infolist():
            content = source.read(entry)
            if entry.filename == NEO4J_CLASS:
                content = extend_neo4j_timeout(content)
                changed.append(entry.filename)
            dest.writestr(entry, content)
    if changed != [NEO4J_CLASS]:
        raise ValueError(f"unexpected changed Neo4j JAR members: {changed}")
    patched = output.getvalue()
    with zipfile.ZipFile(io.BytesIO(patched)) as verify:
        if verify.testzip() is not None:
            raise ValueError("patched Neo4j module CRC failure")
    return patched


def prepare_neo4j(suite, output_dir, debian_root):
    standalone = suite.read("single/neo4j-analytics.jar")
    with zipfile.ZipFile(io.BytesIO(standalone)) as launcher:
        manifest = launcher.read("META-INF/MANIFEST.MF").decode("utf-8").replace("\r\n ", "")
        if b"benchmark.neo4j-analytics.module=neo4j" not in launcher.read("benchmarks.properties"):
            raise ValueError("standalone launcher does not describe Neo4j Analytics")
    match = re.search(r"^Class-Path: (.+)$", manifest, re.M)
    if match is None:
        raise ValueError("Neo4j standalone launcher has no Class-Path")
    classpath = match.group(1).split()
    if not all(re.fullmatch(r"\.\./(?:shared|unique/[^/]+)/[^/]+\.jar", item) for item in classpath):
        raise ValueError("unexpected standalone classpath entry")
    dependencies = {item[3:] for item in classpath}
    modules = MODULE_SETS["neo4j-analytics"]
    deps = module_deps(suite, modules)
    required = set().union(*deps.values())
    if dependencies != required:
        raise ValueError(
            f"standalone classpath differs from modules.properties: {sorted(dependencies ^ required)}"
        )
    neo4j_root = output_dir / "neo4j"
    single = neo4j_root / "single" / "neo4j-analytics.jar"
    single.parent.mkdir(parents=True, exist_ok=True)
    single.write_bytes(standalone)
    jna_bytes = None
    for name in sorted(dependencies):
        data = suite.read(name)
        if name == NEO4J_MODULE_JAR:
            data = patch_neo4j_module(data)
        if name == "shared/jna-5.15.0.jar":
            with zipfile.ZipFile(io.BytesIO(data)) as jna_jar:
                jna_bytes = jna_jar.read(JNA_RESOURCE)
        destination = neo4j_root / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(data)
    if jna_bytes is None:
        raise ValueError("missing bundled JNA dispatch library")
    jna = debian_root / "usr/lib/neo4j-jna/libjnidispatch.so"
    jna.parent.mkdir(parents=True, exist_ok=True)
    jna.write_bytes(jna_bytes)
    jna.chmod(0o755)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--case", required=True, choices=sorted(MODULE_SETS))
    parser.add_argument("--source", required=True, type=Path)
    parser.add_argument("--output-dir", required=True, type=Path)
    parser.add_argument("--debian-root", required=True, type=Path)
    parser.add_argument("--tools-dir", required=True, type=Path)
    args = parser.parse_args()
    source = args.source.resolve()
    if sha256_file(source) != SOURCE_SHA256:
        raise ValueError(f"unexpected Renaissance suite JAR: {source}")
    args.output_dir.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(source) as suite:
        if args.case == "dotty":
            prepare_dotty(suite, args.output_dir)
        elif args.case == "finagle-http":
            prepare_finagle_http(suite, args.output_dir, args.tools_dir.resolve())
        elif args.case == "finagle-chirper":
            prepare_finagle_chirper(suite, args.output_dir)
        elif args.case == "movie-lens":
            prepare_movie_lens(suite, args.output_dir)
        elif args.case == "neo4j-analytics":
            prepare_neo4j(suite, args.output_dir, args.debian_root.resolve())
    print(json.dumps({"case": args.case, "source_sha256": SOURCE_SHA256}))


if __name__ == "__main__":
    main()
