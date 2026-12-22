#!/usr/bin/env python3
"""Prepare trimmed per-case DaCapo payload archives from the shared archive."""

import argparse
import hashlib
import io
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import patch_cassandra  # noqa: E402

DIST = "dacapo-23.11-MR2-chopin"
HARNESS = DIST + ".jar"
ECJ_MEMBER = f"{DIST}/jar/tomcat/ecj-4.27.jar"
KNOWN_CASES = ("tomcat", "cassandra", "kafka", "spring", "h2", "h2o", "xalan", "lusearch", "luindex")
SUPPORTED_SIZES = ("small", "default")
H2O_CSV = {
    "small": "citibiketripdata201908s.csv",
    "default": "citibiketripdata201908.csv",
}
LUINDEX_INPUTS = {
    "small": ("enwiki-anarchism-abydos.md",),
    "default": ("enwiki-anarchism-abydos.md", "enwiki-abydos-copleston.md"),
}


def md5_bytes(data):
    return hashlib.md5(data).hexdigest()


def md5_file(path):
    return md5_bytes(path.read_bytes())


def parse_manifest(harness_bytes, case):
    with zipfile.ZipFile(io.BytesIO(harness_bytes)) as harness:
        text = harness.read(f"META-INF/md5/{case}.MD5").decode("ascii")
    lines = []
    for raw in text.splitlines():
        digest, rel = raw.split(None, 1)
        lines.append((digest.strip(), rel.strip()))
    return lines


def keep_member(case, rel, size):
    if case == "h2o" and rel.startswith("dat/h2o/"):
        return rel == f"dat/h2o/{H2O_CSV[size]}"
    if case == "luindex" and rel.startswith("dat/luindex/"):
        return rel in {f"dat/luindex/{name}" for name in LUINDEX_INPUTS[size]}
    if case == "lusearch" and rel.startswith("dat/lusearch/index-enwiki/"):
        return False
    return True


class JavaCompiler:
    def __init__(self, tool_dir, ecj_jar, original_harness):
        self.java = shutil.which("java")
        if not self.java:
            raise RuntimeError("host java is required to compile and patch DaCapo classes")
        self.javac = shutil.which("javac")
        self.ecj = ecj_jar
        self.tool_dir = tool_dir
        self.original_harness = original_harness

    def compile(self, sources, classpath, outdir):
        outdir = Path(outdir)
        outdir.mkdir(parents=True, exist_ok=True)
        source_args = [str(path) for path in sources]
        if self.javac:
            command = [
                self.javac, "-proc:none", "-source", "11", "-target", "11",
                "-cp", classpath, "-d", str(outdir), *source_args,
            ]
        else:
            tmp = self.tool_dir / "tmp"
            tmp.mkdir(parents=True, exist_ok=True)
            command = [
                self.java, "-XX:-UsePerfData", f"-Djava.io.tmpdir={tmp}",
                "-jar", str(self.ecj), "-proc:none", "-source", "11", "-target", "11",
                "-cp", classpath, "-d", str(outdir), *source_args,
            ]
        print("+", " ".join(command), flush=True)
        subprocess.run(command, check=True)


def extract_member(archive, member, dest):
    dest.parent.mkdir(parents=True, exist_ok=True)
    with archive.open(member) as source, dest.open("wb") as target:
        shutil.copyfileobj(source, target, length=1 << 20)


def build_harness_jar(original_bytes, manifest_name, manifest_lines, replacements):
    pending = dict(replacements)
    pending[manifest_name] = (
        "".join(f"{digest} {rel}\n" for digest, rel in manifest_lines).encode("ascii")
    )
    output = io.BytesIO()
    with zipfile.ZipFile(io.BytesIO(original_bytes)) as source:
        with zipfile.ZipFile(output, "w", zipfile.ZIP_DEFLATED) as target:
            for member in source.infolist():
                data = pending.pop(member.filename, None)
                target.writestr(member, source.read(member) if data is None else data)
            for name, data in pending.items():
                target.writestr(
                    zipfile.ZipInfo(name), data, compress_type=zipfile.ZIP_DEFLATED
                )
    data = output.getvalue()
    with zipfile.ZipFile(io.BytesIO(data)) as check:
        damaged = check.testzip()
        if damaged is not None:
            raise ValueError(f"invalid rewritten harness JAR member: {damaged}")
    return data


def rewrite_jar_entries(path, entries):
    pending = dict(entries)
    temp = path.with_suffix(".new")
    with zipfile.ZipFile(path) as source, zipfile.ZipFile(temp, "x") as target:
        for member in source.infolist():
            data = pending.pop(member.filename, None)
            target.writestr(member, source.read(member) if data is None else data)
        for name, data in pending.items():
            target.writestr(
                zipfile.ZipInfo(name), data, compress_type=zipfile.ZIP_DEFLATED
            )
    with zipfile.ZipFile(temp) as check:
        damaged = check.testzip()
        if damaged is not None:
            raise ValueError(f"invalid rewritten JAR member: {damaged}")
    temp.replace(path)


def configure_properties(path, changes):
    text = path.read_text()
    for key, value in changes.items():
        text = re.sub(rf"(?m)^#?{re.escape(key)}=.*\n", "", text)
        text += f"{key}={value}\n"
    path.write_text(text)


def write_tar_gz(stage, target):
    target.parent.mkdir(parents=True, exist_ok=True)
    temp = target.with_name(target.name + ".tmp")
    if temp.exists():
        temp.unlink()
    with temp.open("wb") as output:
        tar = subprocess.Popen(
            [
                "tar", "--sort=name", "--mtime=@0", "--owner=0", "--group=0",
                "--numeric-owner", "-cf", "-", "-C", str(stage), ".",
            ],
            stdout=subprocess.PIPE,
        )
        gzip_proc = subprocess.Popen(["gzip", "-n", "-1"], stdin=tar.stdout, stdout=output)
        tar.stdout.close()
        gzip_rc = gzip_proc.wait()
        tar_rc = tar.wait()
    if tar_rc != 0 or gzip_rc != 0:
        raise RuntimeError(f"failed to archive {stage}: tar={tar_rc} gzip={gzip_rc}")
    subprocess.run(["gzip", "-t", str(temp)], check=True)
    temp.replace(target)


def prepare_case(archive, all_names, original_harness, stage, case, size, context):
    workload_dir = context["workload_dir"]
    compiler = context["compiler"]
    temp_dir = context["tool_dir"] / "tmp"
    temp_dir.mkdir(parents=True, exist_ok=True)

    manifest_lines = parse_manifest(original_harness, case)
    selected = [(digest, rel) for digest, rel in manifest_lines if keep_member(case, rel, size)]
    selected_map = {rel: digest for digest, rel in selected}
    for digest, rel in selected:
        member = f"{DIST}/{rel}"
        if member not in all_names:
            raise ValueError(f"missing archive member for {case}: {member}")
        extract_member(archive, member, stage / member)
    logging_member = f"{DIST}/dat/logging.properties"
    if logging_member in all_names:
        extract_member(archive, logging_member, stage / logging_member)
    (stage / HARNESS).write_bytes(original_harness)

    changed_md5 = {}
    harness_replacements = {}

    def change_file(rel, new_digest):
        if rel not in selected_map:
            raise ValueError(f"modified file is absent from {case}.MD5: {rel}")
        changed_md5[rel] = new_digest

    if case == "tomcat":
        server_xml = stage / DIST / "dat/tomcat/conf/server.xml"
        original = server_xml.read_bytes()
        expected = selected_map["dat/tomcat/conf/server.xml"]
        if int(md5_bytes(original), 16) != int(expected, 16):
            raise ValueError("stock Tomcat server.xml does not match its DaCapo checksum")
        text = original.decode("utf-8")
        old_conn = '<Connector port="${dacapo.tomcat.port}" protocol="HTTP/1.1"'
        new_conn = (
            '<Connector address="127.0.0.1" port="${dacapo.tomcat.port}" '
            'protocol="org.apache.coyote.http11.Http11NioProtocol"'
        )
        if old_conn not in text:
            raise ValueError("unexpected Tomcat server.xml connector pattern")
        text = text.replace(old_conn, new_conn, 1)
        text = "\n".join(
            line for line in text.splitlines()
            if '<Listener className="org.apache.catalina.core.AprLifecycleListener"' not in line
        ) + "\n"
        server_xml.write_text(text)
        change_file("dat/tomcat/conf/server.xml", md5_file(server_xml))

    elif case == "kafka":
        data_dir = stage / DIST / "dat/kafka"
        server = data_dir / "server.properties"
        configure_properties(server, {
            "listeners": "PLAINTEXT://127.0.0.1:9092",
            "advertised.listeners": "PLAINTEXT://127.0.0.1:9092",
            "zookeeper.connect": "127.0.0.1:2181",
            "log.dirs": "/tmp/scratch/kafka-logs",
            "compression.type": "uncompressed",
            "log.cleaner.enable": "false",
        })
        change_file("dat/kafka/server.properties", md5_file(server))
        zookeeper = data_dir / "zookeeper.properties"
        configure_properties(zookeeper, {
            "clientPortAddress": "127.0.0.1",
            "dataDir": "/tmp/scratch/zookeeper",
            "admin.enableServer": "false",
        })
        change_file("dat/kafka/zookeeper.properties", md5_file(zookeeper))
        clients_jar = next(
            (stage / DIST / "jar/kafka").glob("kafka-clients-*.jar"), None
        )
        if clients_jar is None:
            raise FileNotFoundError("missing kafka-clients jar in Kafka payload")
        kafka_classes = temp_dir / "kafka-classes"
        if kafka_classes.exists():
            shutil.rmtree(kafka_classes)
        compiler.compile(
            [workload_dir / "DacapoProducerEvidence.java"],
            str(clients_jar),
            kafka_classes,
        )
        evidence_classes = {
            path.name: path.read_bytes()
            for path in sorted(kafka_classes.glob("DacapoProducerEvidence*.class"))
        }
        if "DacapoProducerEvidence.class" not in evidence_classes:
            raise ValueError("DacapoProducerEvidence compilation produced no class file")
        rewrite_jar_entries(clients_jar, evidence_classes)
        change_file(f"jar/kafka/{clients_jar.name}", md5_file(clients_jar))
        for spec in sorted(data_dir.glob("simple_produce_bench*.json")):
            text = spec.read_text()
            text = text.replace("localhost:9092", "127.0.0.1:9092")
            if '"activeTopics":' not in text:
                raise ValueError(f"unexpected Kafka spec layout: {spec.name}")
            if '"producerConf"' not in text:
                text = text.replace(
                    '"activeTopics":',
                    '"producerConf": {"compression.type": "none", "acks": "all", '
                    '"interceptor.classes": "DacapoProducerEvidence"},\n'
                    '  "activeTopics":',
                    1,
                )
            spec.write_text(text)
            change_file(f"dat/kafka/{spec.name}", md5_file(spec))

    elif case == "h2o":
        with zipfile.ZipFile(io.BytesIO(original_harness)) as harness:
            facade = harness.read("org/dacapo/h2o/DacapoH2OFacade.class")
        if facade.count(b"&seed=-1&") != 2:
            raise ValueError("unexpected H2O DRF seed constants in DacapoH2OFacade")
        harness_replacements["org/dacapo/h2o/DacapoH2OFacade.class"] = facade.replace(
            b"&seed=-1&", b"&seed=42&"
        )

    elif case == "cassandra":
        cassandra_root = stage / DIST / "dat/cassandra"
        cassandra_yaml = cassandra_root / "conf/cassandra.yaml"
        yaml_text = cassandra_yaml.read_text()
        timeout_keys = (
            "read_request_timeout",
            "range_request_timeout",
            "write_request_timeout",
            "counter_write_request_timeout",
            "cas_contention_timeout",
            "truncate_request_timeout",
            "request_timeout",
        )
        for key in timeout_keys:
            pattern = re.compile(rf"^{re.escape(key)}:[ \t]*[0-9]+ms[ \t]*$", re.M)
            yaml_text, count = pattern.subn(f"{key}: 300000ms", yaml_text)
            if count != 1:
                raise ValueError(f"expected one {key} entry in cassandra.yaml, found {count}")
        cassandra_yaml.write_text(yaml_text)
        change_file("dat/cassandra/conf/cassandra.yaml", md5_file(cassandra_yaml))
        workloads = sorted((cassandra_root / "ycsb").glob("workload-*"))
        if not workloads:
            raise ValueError("missing Cassandra YCSB workload files")
        for workload in workloads:
            text = workload.read_text()
            if not text.endswith("\n"):
                text += "\n"
            text += (
                "cassandra.connecttimeoutmillis=300000\n"
                "cassandra.readtimeoutmillis=300000\n"
            )
            workload.write_text(text)
            rel = f"dat/cassandra/ycsb/{workload.name}"
            change_file(rel, md5_file(workload))
        result = patch_cassandra.patch_cassandra(
            stage, selected, workload_dir, compiler,
            context["java"], temp_dir,
        )
        changed_md5.update(result["changed_md5"])
        harness_replacements.update(result["harness_entries"])

    updated = []
    pending = dict(changed_md5)
    for digest, rel in selected:
        if rel in pending:
            updated.append((pending.pop(rel), rel))
        else:
            updated.append((digest, rel))
    if pending:
        raise ValueError(f"unmatched DaCapo checksum updates for {case}: {sorted(pending)}")

    replacements = dict(harness_replacements)
    replacements.update(context["callback_classes"])
    (stage / HARNESS).write_bytes(
        build_harness_jar(
            original_harness,
            f"META-INF/md5/{case}.MD5",
            updated,
            replacements,
        )
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workload-dir", required=True, type=Path)
    parser.add_argument("--download-dir", required=True, type=Path)
    parser.add_argument("--build-dir", required=True, type=Path)
    parser.add_argument("--output-dir", required=True, type=Path)
    parser.add_argument("--size", required=True, choices=SUPPORTED_SIZES)
    parser.add_argument("--cases", nargs="+", required=True, choices=KNOWN_CASES)
    args = parser.parse_args()

    archive_path = args.download_dir / "dacapo-23.11-MR2-chopin.zip"
    if not archive_path.is_file():
        raise SystemExit(f"missing DaCapo archive: {archive_path}")
    java = shutil.which("java")
    if not java:
        raise SystemExit("host java is required to prepare DaCapo payloads")

    with tempfile.TemporaryDirectory(prefix="wb-dacapo-tools-") as tools_path:
        tool_dir = Path(tools_path)
        with zipfile.ZipFile(archive_path) as archive:
            all_names = set(archive.namelist())
            if HARNESS not in all_names or ECJ_MEMBER not in all_names:
                raise SystemExit("DaCapo archive lacks the harness jar or ecj compiler")
            original_harness = archive.read(HARNESS)
            ecj_jar = tool_dir / "ecj-4.27.jar"
            ecj_jar.write_bytes(archive.read(ECJ_MEMBER))
            (tool_dir / HARNESS).write_bytes(original_harness)

            compiler = JavaCompiler(tool_dir, ecj_jar, original_harness)
            callback_dir = tool_dir / "callback-classes"
            compiler.compile(
                [args.workload_dir / "XiangShanCallback.java"],
                str(tool_dir / HARNESS),
                callback_dir,
            )
            callback_classes = {
                path.name: path.read_bytes()
                for path in sorted(callback_dir.glob("XiangShanCallback*.class"))
            }
            if "XiangShanCallback.class" not in callback_classes:
                raise SystemExit("XiangShanCallback compilation produced no class file")

            context = {
                "workload_dir": args.workload_dir,
                "compiler": compiler,
                "tool_dir": tool_dir,
                "java": java,
                "callback_classes": callback_classes,
            }
            args.output_dir.mkdir(parents=True, exist_ok=True)
            for case in args.cases:
                with tempfile.TemporaryDirectory(prefix=f"wb-dacapo-{case}-") as stage_path:
                    stage = Path(stage_path)
                    print(f"[dacapo] Preparing payload {case} (size={args.size})", flush=True)
                    prepare_case(
                        archive, all_names, original_harness, stage, case, args.size, context
                    )
                    target = args.output_dir / f"{case}.tar.gz"
                    write_tar_gz(stage, target)
                    print(
                        f"[dacapo] Wrote {target.name}: {target.stat().st_size} bytes",
                        flush=True,
                    )


if __name__ == "__main__":
    main()
