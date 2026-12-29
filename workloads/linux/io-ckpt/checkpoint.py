#!/usr/bin/env python3
"""Profile, cluster, generate and verify single-hart I/O checkpoints."""

import argparse
import gzip
import math
import os
from pathlib import Path
import re
import struct
import subprocess

CASES = ("readwhilewriting", "updaterandom", "dpdk")


def run(command, log):
    print(f"Running {log.name}", flush=True)
    with log.open("w") as stream:
        result = subprocess.run(command, stdout=stream, stderr=subprocess.STDOUT)
    if result.returncode:
        raise SystemExit(f"{command[0]} exited with {result.returncode}, see {log}")


def check_log(path, case):
    text = path.read_text(errors="replace")
    if case == "dpdk":
        ready = ["lcore=0 ready stock=4096 preheat=32768"]
        result = "rx=tx=2097152 bytes=268402688 digest=1395895838"
    else:
        ready = ["keys_read=0 keys_written=16384", "PREFILL_DONE", "GCPT ROI after 512"]
        result = "keys_read=12000 keys_written=12000"
        if text.count("TTL_bytes=0 ") != 2:
            raise ValueError(f"{path}: expected zero TTL writes in both phases")
    required = [f"epoch=1798502400 case={case} cpus=0\n", *ready,
                "nemu_trap case 101", result, "IO_SUCCESS", "HIT GOOD TRAP"]
    offset = 0
    for token in required:
        pos = text.find(token, offset)
        if pos < 0:
            raise ValueError(f"{path}: missing or out of order: {token}")
        offset = pos + len(token)
    if text.count("nemu_trap case 101") != 1:
        raise ValueError(f"{path}: expected one profiling marker")
    return text


def read_points(cluster, windows):
    weights = {}
    for line in (cluster / "weights0").read_text().splitlines():
        weight, label = line.split()
        if label in weights or not 0 < float(weight) <= 1:
            raise ValueError(f"invalid cluster weight: {line}")
        weights[label] = float(weight)
    if not math.isclose(sum(weights.values()), 1, abs_tol=1e-5):
        raise ValueError("SimPoint weights must sum to one")
    points = {}
    for line in (cluster / "simpoints0").read_text().splitlines():
        index, label = line.split()
        i = int(index)
        if i in points or not 0 <= i < windows or label not in weights:
            raise ValueError(f"invalid SimPoint: {line}")
        points[i] = weights.pop(label)
    if weights:
        raise ValueError("unmatched SimPoint weights")
    return sorted(points.items())


def check_image(path, restorer, pc):
    # Read the single-hart LibCheckpointAlpha header, then drain zstd so
    # truncation and frame errors anywhere in the 2 GiB image are detected.
    with subprocess.Popen(["zstd", "-dc", path], stdout=subprocess.PIPE) as proc:
        header = proc.stdout.read(1 << 20)
        size = len(header)
        for chunk in iter(lambda: proc.stdout.read(1 << 20), b""):
            size += len(chunk)
    if proc.returncode or size != 2 << 30:
        raise ValueError(f"{path}: invalid zstd stream or memory size")

    def word(offset):
        return struct.unpack_from("<Q", header, offset)[0]

    def csr(number):
        return word(0xedff0 + 8 * number)

    if (header[:3072] != restorer or word(0x9a0) != 0xcaff or word(0xecdb0) != 0xbeef):
        raise ValueError(f"{path}: invalid restorer or GCPT magic")
    mode = word(0xecdc0)
    if (not pc or pc % 2 or word(0xecdb8) != pc or csr(0x341) != pc or
            mode not in (0, 1) or (csr(0x300) >> 11) & 3 != mode or csr(0xc22) != 16):
        raise ValueError(f"{path}: inconsistent PC, privilege or VLENB")


def process(args, case):
    out = args.output
    image = args.images / case / "fw_payload.bin"
    bbv = out / "profiling" / case / "simpoint_bbv.gz"
    cluster = out / "cluster" / case
    checkpoints = out / "checkpoint" / case
    profile_log = out / f"{case}.prof"
    checkpoint_log = out / f"{case}.cpt"
    # Keep NEMU's marker ordered with the guest console in the combined log.
    nemu = ["stdbuf", "-oL", "-eL", args.nemu, "-b", "-D", out, "-w", case,
            f"--cpt-interval={args.interval}"]
    if not args.verify_only:
        run(nemu + ["-C", "profiling", "--simpoint-profile", image], profile_log)
    profile = check_log(profile_log, case)
    with gzip.open(bbv) as stream:
        bins = [sum(int(item.rsplit(b":", 1)[1]) for item in line.split()) for line in stream]
    # NEMU can finish a basic block just beyond an interval boundary.
    if not bins or any(abs(n - args.interval) >= 1024 for n in bins):
        raise ValueError(f"{bbv}: empty or malformed intervals")

    if not args.verify_only:
        cluster.mkdir(parents=True)
        run([args.simpoint, "-loadFVFile", bbv, "-inputVectorsGzipped",
             "-saveSimpoints", cluster / "simpoints0", "-saveSimpointWeights", cluster / "weights0",
             "-maxK", str(args.max_k), "-numInitSeeds", "5", "-iters", "1000",
             "-seedkm", "123456", "-seedproj", "234567"], out / f"{case}.simpoint")
    points = read_points(cluster, len(bins))
    if not args.verify_only:
        run(nemu + ["-C", "checkpoint", "-S", out / "cluster",
                    f"--warmup-interval={args.warmup}", "--checkpoint-format=zstd",
                    image], checkpoint_log)
    log = check_log(checkpoint_log, case)
    totals = []
    for pattern in (r"Current inst count (\d+)", r"total guest instructions = ([\d,]+)"):
        counts = re.findall(pattern, profile)
        if len(counts) != 1 or counts != re.findall(pattern, log):
            raise ValueError(f"{case}: profiling and checkpoint instruction counts differ")
        totals.append(int(counts[0].replace(",", "")))
    marker, total = totals
    if not 0 <= total - marker - sum(bins) < args.interval:
        raise ValueError(f"{case}: incomplete BBV coverage")

    pcs = re.findall(r"Writing PC: (0x[0-9a-f]+)", log)
    positions = re.findall(r"Taking checkpoint @ instruction count (\d+)", log)
    files = list(checkpoints.rglob("*.zstd"))
    if not len(files) == len(pcs) == len(positions) == len(points):
        raise ValueError(f"{case}: checkpoint counts differ")
    with image.open("rb") as firmware:
        restorer = firmware.read(3072)
    for (index, weight), pc, position in zip(points, pcs, positions):
        expected = max(0, index * args.interval - args.warmup)
        if not 0 <= int(position) - expected < 1024:
            raise ValueError(f"{case}: unexpected checkpoint position {position}")
        path, = (checkpoints / str(index)).glob("*.zstd")
        match = re.fullmatch(rf"_{index}_(.+)_memory_\.zstd", path.name)
        if not match or not math.isclose(float(match[1]), weight, abs_tol=1e-6):
            raise ValueError(f"{path}: unexpected index or weight")
        check_image(path, restorer, int(pc, 16))
        print(f"Verified {case} point={index} weight={weight} pc={pc}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--images", type=Path, default=Path("build/linux-workloads/io-ckpt"))
    parser.add_argument("--output", type=Path, required=True, help="new directory for this run")
    parser.add_argument("--nemu", default=os.getenv("NEMU", "riscv64-nemu-interpreter"))
    parser.add_argument("--simpoint", default=os.getenv("SIMPOINT", "simpoint"))
    parser.add_argument("--case", choices=CASES, help="default: run all three sequentially")
    parser.add_argument("--interval", type=int, default=20_000_000)
    parser.add_argument("--warmup", type=int, default=500_000)
    parser.add_argument("--max-k", type=int, default=5)
    parser.add_argument("--verify-only", action="store_true", help="recheck an existing output")
    args = parser.parse_args()
    if not 0 < args.warmup < args.interval or args.max_k < 1:
        parser.error("require 0 < warmup < interval and max-k >= 1")
    args.output = args.output.resolve()
    args.images = args.images.resolve()
    if not args.verify_only:
        try:
            args.output.mkdir(parents=True)
        except FileExistsError:
            parser.error("choose a new --output directory or use --verify-only")
    cases = (args.case,) if args.case else CASES
    for case in cases:
        try:
            process(args, case)
        except (OSError, ValueError, EOFError) as error:
            raise SystemExit(f"{case}: {error}") from error


if __name__ == "__main__":
    main()
