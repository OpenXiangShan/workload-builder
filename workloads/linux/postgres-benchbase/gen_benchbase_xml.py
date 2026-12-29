#!/usr/bin/env python3
"""Generate the PostgreSQL BenchBase configuration XML for all four cases.

Each of the four OLTP cases (smallbank, sibench, twitter, ycsb) uses
TRANSACTION_READ_COMMITTED, rate=unlimited, batchsize=128, the PostgreSQL JDBC
driver against 127.0.0.1, a fixed deterministic random seed, and the verified
per-case procedure/weight mix.  The "run" XML carries very large wall-clock
safety limits because FactoryPgBenchBase switches from warmup to measured ROI
by exact transaction counts; the "seed" XML is used for the optional inline
`--create=true --load=true` preparation JVM.
"""

from __future__ import annotations

import argparse
from decimal import Decimal, InvalidOperation, ROUND_HALF_UP
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

CASES = ("smallbank", "sibench", "twitter", "ycsb")

DEFAULT_RANDOM_SEED = 20261226
MAX_RANDOM_SEED = 2147483647
DEFAULT_WARMUP_TXNS = 1000
DEFAULT_ROI_TXNS = 1000
RUN_SAFETY_SEC = 86400
SEED_TIME_SEC = 1

# Upstream BenchBase v2023 Loader integer scale formulas. The minimum counts
# guard against loaders whose workload procedures or generators degenerate
# when a tiny scale factor rounds to zero or a single row/user/account.
SCALE_BASES = {
    "smallbank": {"accounts": 1000000},
    "sibench": {"rows": 10},
    "twitter": {"users": 500, "tweets": 20000},
    "ycsb": {"rows": 1000},
}

# Defaults match the verified 16 GiB ss-pg-benchbase contracts. Every value
# can be overridden from make.
CASE_SPECS = {
    "smallbank": {
        "workload_id": "ss-pg-smallbank",
        "case_name": "SMALLBANK",
        "scale": "1",
        "weights": "15,15,15,25,15,15",
        "procedures": (
            "Amalgamate",
            "Balance",
            "DepositChecking",
            "SendPayment",
            "TransactSavings",
            "WriteCheck",
        ),
        "pre_scale_fields": (),
        "post_scale_fields": (),
    },
    "sibench": {
        "workload_id": "ss-pg-sibench",
        "case_name": "SIBENCH",
        "scale": "1",
        "weights": "50,50",
        "procedures": ("MinRecord", "UpdateRecord"),
        "pre_scale_fields": (),
        "post_scale_fields": (),
    },
    "twitter": {
        "workload_id": "ss-pg-twitter",
        "case_name": "TWITTER",
        "scale": "5",
        "weights": "1,1,7,90,1",
        "procedures": (
            "GetTweet",
            "GetTweetsFromFollowing",
            "GetFollowers",
            "GetUserTweets",
            "InsertTweet",
        ),
        "pre_scale_fields": (
            ("tracefile", "data/twitter/twitter_tweetids.txt"),
            ("tracefile2", "data/twitter/twitter_user_ids.txt"),
            ("base_ip", "10.1."),
        ),
        "post_scale_fields": (),
    },
    "ycsb": {
        "workload_id": "ss-pg-ycsb",
        "case_name": "YCSB",
        "scale": "100",
        "weights": "50,5,15,10,10,10",
        "procedures": (
            "ReadRecord",
            "InsertRecord",
            "ScanRecord",
            "UpdateRecord",
            "DeleteRecord",
            "ReadModifyWriteRecord",
        ),
        "pre_scale_fields": (),
        "post_scale_fields": (("fieldSize", "100"),),
    },
}


def jdbc_url(case_name: str) -> str:
    return (
        f"jdbc:postgresql://127.0.0.1:5432/benchbase?sslmode=disable"
        f"&ApplicationName={case_name}&reWriteBatchedInserts=true"
    )


def scale_count(base: int, scale: Decimal) -> int:
    """Mirror Java Math.round(base * scale) for non-negative decimal scales."""
    return int((Decimal(base) * scale).quantize(Decimal(1), rounding=ROUND_HALF_UP))


def validate_scale_counts(case_name: str, scale: Decimal) -> None:
    bases = SCALE_BASES[case_name]
    if case_name == "twitter":
        users = scale_count(bases["users"], scale)
        tweets = scale_count(bases["tweets"], scale)
        if users < 2:
            raise ValueError(
                f"twitter scale={scale} yields only {users} user(s); "
                "TwitterLoader requires at least 2 distinct users for follow generation"
            )
        if tweets < 1:
            raise ValueError(
                f"twitter scale={scale} yields {tweets} tweet(s); at least 1 tweet is required"
            )
    elif case_name == "smallbank":
        accounts = scale_count(bases["accounts"], scale)
        if accounts < 2:
            raise ValueError(
                f"smallbank scale={scale} yields only {accounts} account(s); "
                "SendPayment and Amalgamate require at least 2 accounts"
            )
    else:
        rows = scale_count(bases["rows"], scale)
        if rows < 1:
            raise ValueError(
                f"{case_name} scale={scale} yields {rows} row(s); at least 1 row is required"
            )


def normalize_scale(case_name: str, value: str | None) -> str:
    spec = CASE_SPECS[case_name]
    raw = spec["scale"] if value is None or value == "" else value
    try:
        scale = Decimal(str(raw).strip())
    except InvalidOperation as exc:
        raise ValueError(f"scale must be a positive decimal number: {raw!r}") from exc
    if not scale.is_finite() or scale <= 0:
        raise ValueError(f"scale must be finite and positive: {raw!r}")
    if case_name == "sibench" and scale != Decimal("1"):
        raise ValueError(
            "sibench must stay at scale=1 to prevent unindexed full-table scan degeneration"
        )
    validate_scale_counts(case_name, scale)
    norm = scale.normalize()
    if norm == norm.to_integral_value():
        return str(int(norm))
    return format(norm, "f")


def resolve_positive_int(value: str | None, default: int, name: str) -> int:
    if value is None or value == "":
        return default
    try:
        number = int(str(value), 10)
    except ValueError as exc:
        raise ValueError(f"{name} must be a positive integer: {value!r}") from exc
    if number <= 0:
        raise ValueError(f"{name} must be positive: {value!r}")
    return number


def resolve_random_seed(value: str | None) -> int:
    if value is None or value == "":
        return DEFAULT_RANDOM_SEED
    try:
        seed = int(str(value), 10)
    except ValueError as exc:
        raise ValueError(
            f"random seed must be an integer in the range 0..{MAX_RANDOM_SEED}: {value!r}"
        ) from exc
    if seed < 0 or seed > MAX_RANDOM_SEED:
        raise ValueError(
            f"random seed must be an integer in the range 0..{MAX_RANDOM_SEED}: {value!r}"
        )
    return seed


def resolve_lo_quickack(case_name: str, value: str | None) -> str:
    if value is None or value == "" or value == "auto":
        return "1" if case_name == "ycsb" else "0"
    if value not in ("0", "1"):
        raise ValueError(f"lo-quickack must be 0, 1, or auto: {value!r}")
    return value


def build_xml(
    case_name: str,
    warmup_sec: int,
    roi_sec: int,
    scale: str,
    random_seed: int = DEFAULT_RANDOM_SEED,
) -> str:
    spec = CASE_SPECS[case_name]
    weights = [part.strip() for part in spec["weights"].split(",")]
    if len(weights) != len(spec["procedures"]):
        raise ValueError(f"{case_name}: weights/procedures length mismatch")

    root = ET.Element("parameters")

    def add(parent: ET.Element, tag: str, text: str) -> ET.Element:
        node = ET.SubElement(parent, tag)
        node.text = str(text)
        return node

    add(root, "type", "POSTGRES")
    add(root, "driver", "org.postgresql.Driver")
    add(root, "url", jdbc_url(case_name))
    add(root, "username", "admin")
    add(root, "password", "password")
    add(root, "isolation", "TRANSACTION_READ_COMMITTED")
    add(root, "batchsize", "128")
    add(root, "scalefactor", scale)
    for tag, value in spec["pre_scale_fields"]:
        add(root, tag, value)
    add(root, "terminals", "1")

    works = ET.SubElement(root, "works")
    work = ET.SubElement(works, "work")
    add(work, "time", str(roi_sec))
    add(work, "rate", "unlimited")
    add(work, "weights", spec["weights"])
    add(work, "warmup", str(warmup_sec))

    transaction_types = ET.SubElement(root, "transactiontypes")
    for procedure in spec["procedures"]:
        transaction_type = ET.SubElement(transaction_types, "transactiontype")
        add(transaction_type, "name", procedure)

    add(root, "loaderThreads", "1")
    add(root, "randomSeed", str(random_seed))
    for tag, value in spec["post_scale_fields"]:
        add(root, tag, value)

    ET.indent(root, space="    ")
    xml_text = ET.tostring(root, encoding="utf-8", xml_declaration=True)
    return xml_text.decode("utf-8") + "\n"


def build_config(
    case_name: str,
    warmup_txns: int,
    roi_txns: int,
    scale: str,
    profiling: str,
    seeded: str,
    lo_quickack: str,
    random_seed: int,
) -> str:
    spec = CASE_SPECS[case_name]
    lines = [
        "# Generated by gen_benchbase_xml.py; sourced by /postgres-benchbase/run.sh.",
        f"POSTGRES_BENCHBASE_WORKLOAD_ID='{spec['workload_id']}'",
        f"POSTGRES_BENCHBASE_CASE='{spec['case_name']}'",
        f"POSTGRES_BENCHBASE_BENCH_NAME='{case_name}'",
        f"POSTGRES_BENCHBASE_SCALE='{scale}'",
        f"POSTGRES_BENCHBASE_WARMUP_TXNS={warmup_txns}",
        f"POSTGRES_BENCHBASE_ROI_TXNS={roi_txns}",
        f"POSTGRES_BENCHBASE_PROFILING={profiling}",
        f"POSTGRES_BENCHBASE_SEEDED={seeded}",
        f"POSTGRES_BENCHBASE_LO_QUICKACK={lo_quickack}",
        f"POSTGRES_BENCHBASE_RANDOM_SEED={random_seed}",
        "POSTGRES_BENCHBASE_MEM_GIB=16",
        "POSTGRES_BENCHBASE_WORK_TMPFS_SIZE='6g'",
    ]
    return "\n".join(lines) + "\n"


def validate_xml(
    case_name: str,
    text: str,
    warmup_sec: int,
    roi_sec: int,
    scale: str,
    random_seed: int = DEFAULT_RANDOM_SEED,
) -> None:
    root = ET.fromstring(text)
    spec = CASE_SPECS[case_name]
    expected = {
        "type": "POSTGRES",
        "driver": "org.postgresql.Driver",
        "url": jdbc_url(case_name),
        "username": "admin",
        "password": "password",
        "isolation": "TRANSACTION_READ_COMMITTED",
        "batchsize": "128",
        "scalefactor": scale,
        "terminals": "1",
        "loaderThreads": "1",
        "randomSeed": str(random_seed),
    }
    for tag, value in spec["pre_scale_fields"] + spec["post_scale_fields"]:
        expected[tag] = value
    for tag, value in expected.items():
        actual = root.findtext(tag)
        if actual != value:
            raise ValueError(f"{case_name}: {tag}={actual!r}, expected {value!r}")
    works = root.findall("works/work")
    if len(works) != 1:
        raise ValueError(f"{case_name}: expected one <works>/<work> phase, got {len(works)}")
    work = works[0]
    if work.findtext("time") != str(roi_sec):
        raise ValueError(f"{case_name}: unexpected work time {work.findtext('time')!r}")
    if work.findtext("warmup") != str(warmup_sec):
        raise ValueError(f"{case_name}: unexpected work warmup {work.findtext('warmup')!r}")
    if work.findtext("rate") != "unlimited":
        raise ValueError(f"{case_name}: work rate must be unlimited")
    if work.findtext("weights") != spec["weights"]:
        raise ValueError(f"{case_name}: unexpected work weights")
    names = [
        node.findtext("name")
        for node in root.findall("transactiontypes/transactiontype")
    ]
    if tuple(names) != tuple(spec["procedures"]):
        raise ValueError(f"{case_name}: unexpected transactiontypes: {names}")


def validate_config(
    case_name: str,
    text: str,
    warmup_txns: int,
    roi_txns: int,
    scale: str,
    profiling: str,
    seeded: str,
    lo_quickack: str,
    random_seed: int,
) -> None:
    spec = CASE_SPECS[case_name]
    required = (
        f"POSTGRES_BENCHBASE_WORKLOAD_ID='{spec['workload_id']}'",
        f"POSTGRES_BENCHBASE_CASE='{spec['case_name']}'",
        f"POSTGRES_BENCHBASE_BENCH_NAME='{case_name}'",
        f"POSTGRES_BENCHBASE_SCALE='{scale}'",
        f"POSTGRES_BENCHBASE_WARMUP_TXNS={warmup_txns}",
        f"POSTGRES_BENCHBASE_ROI_TXNS={roi_txns}",
        f"POSTGRES_BENCHBASE_PROFILING={profiling}",
        f"POSTGRES_BENCHBASE_SEEDED={seeded}",
        f"POSTGRES_BENCHBASE_LO_QUICKACK={lo_quickack}",
        f"POSTGRES_BENCHBASE_RANDOM_SEED={random_seed}",
    )
    for token in required:
        if token not in text.splitlines():
            raise ValueError(f"{case_name}: missing config line {token}")


def self_test() -> None:
    for case_name in CASES:
        spec = CASE_SPECS[case_name]
        scale = normalize_scale(case_name, spec["scale"])
        run_xml = build_xml(case_name, RUN_SAFETY_SEC, RUN_SAFETY_SEC, scale)
        validate_xml(case_name, run_xml, RUN_SAFETY_SEC, RUN_SAFETY_SEC, scale)
        seed_xml = build_xml(case_name, 0, SEED_TIME_SEC, scale)
        validate_xml(case_name, seed_xml, 0, SEED_TIME_SEC, scale)
        quickack = resolve_lo_quickack(case_name, None)
        if quickack != ("1" if case_name == "ycsb" else "0"):
            raise ValueError(f"{case_name}: unexpected default quickack {quickack}")
        config = build_config(
            case_name,
            DEFAULT_WARMUP_TXNS,
            DEFAULT_ROI_TXNS,
            scale,
            "1",
            "0",
            quickack,
            DEFAULT_RANDOM_SEED,
        )
        validate_config(
            case_name,
            config,
            DEFAULT_WARMUP_TXNS,
            DEFAULT_ROI_TXNS,
            scale,
            "1",
            "0",
            quickack,
            DEFAULT_RANDOM_SEED,
        )
    # Exercise override paths: scale normalization, custom seed, quickack override.
    smoke = build_xml(
        "smallbank", 0, 1, normalize_scale("smallbank", "1.0"), random_seed=42
    )
    validate_xml("smallbank", smoke, 0, 1, "1", random_seed=42)
    if normalize_scale("ycsb", "50.0") != "50":
        raise ValueError("scale normalization failed for ycsb 50.0")
    try:
        normalize_scale("sibench", "2")
    except ValueError:
        pass
    else:
        raise ValueError("sibench non-1 scale was not rejected")
    if resolve_lo_quickack("ycsb", "0") != "0":
        raise ValueError("quickack override failed")
    try:
        resolve_lo_quickack("smallbank", "2")
    except ValueError:
        pass
    else:
        raise ValueError("invalid quickack was not rejected")

    # Upstream rounding counterexamples: twitter scale=0.002 -> 1 user.
    reject_scale_cases = (
        ("twitter", "0.002", "single-user twitter"),
        ("twitter", "0.00005", "zero-user twitter"),
        ("twitter", "0.00003", "zero-tweet twitter"),
        ("smallbank", "0.000001", "single-account smallbank"),
        ("smallbank", "0.0000004", "zero-account smallbank"),
        ("sibench", "0.04", "sub-one-row sibench"),
        ("sibench", "2", "sibench scale != 1"),
        ("ycsb", "0.0004", "zero-row ycsb"),
        ("ycsb", "0", "non-positive ycsb"),
        ("ycsb", "-1", "negative ycsb"),
    )
    for case_name, bad_scale, label in reject_scale_cases:
        try:
            normalize_scale(case_name, bad_scale)
        except ValueError:
            pass
        else:
            raise ValueError(f"{label} was not rejected: {case_name} scale={bad_scale}")

    # Boundary scales that still round to the minimum supported counts.
    if normalize_scale("twitter", "0.003") != "0.003":
        raise ValueError("twitter boundary scale normalization failed")
    if normalize_scale("smallbank", "0.000002") != "0.000002":
        raise ValueError("smallbank boundary scale normalization failed")
    if normalize_scale("ycsb", "0.0005") != "0.0005":
        raise ValueError("ycsb boundary scale normalization failed")

    # Java-side randomSeed is parsed with getInt(): signed 32-bit range.
    for bad_seed in ("-1", "2147483648", "99999999999999999999", "abc"):
        try:
            resolve_random_seed(bad_seed)
        except ValueError:
            pass
        else:
            raise ValueError(f"invalid random seed was not rejected: {bad_seed}")
    if resolve_random_seed("0") != 0 or resolve_random_seed("2147483647") != MAX_RANDOM_SEED:
        raise ValueError("random seed boundary values failed")
    print(f"SELF_TEST_OK cases={len(CASES)}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--case", choices=CASES)
    parser.add_argument("--warmup-txns", default=None)
    parser.add_argument("--roi-txns", default=None)
    parser.add_argument("--scale", default=None)
    parser.add_argument("--profiling", choices=("0", "1"), default="1")
    parser.add_argument("--seeded", choices=("0", "1"), default="0")
    parser.add_argument("--lo-quickack", choices=("auto", "0", "1"), default="auto")
    parser.add_argument("--random-seed", default=None)
    parser.add_argument("--output", type=Path, help="run XML output path")
    parser.add_argument("--seed-output", type=Path, help="seed XML output path")
    parser.add_argument("--config-output", type=Path, help="defaults config output path")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        try:
            self_test()
        except ValueError as exc:
            print(f"SELF_TEST_FAILED: {exc}", file=sys.stderr)
            return 1
        return 0

    if not args.case:
        parser.error("--case is required unless --self-test is used")
    if args.output is None or args.config_output is None:
        parser.error("--output and --config-output are required")

    try:
        warmup_txns = resolve_positive_int(
            args.warmup_txns, DEFAULT_WARMUP_TXNS, "warmup-txns"
        )
        roi_txns = resolve_positive_int(args.roi_txns, DEFAULT_ROI_TXNS, "roi-txns")
        scale = normalize_scale(args.case, args.scale)
        random_seed = resolve_random_seed(args.random_seed)
        lo_quickack = resolve_lo_quickack(args.case, args.lo_quickack)
    except ValueError as exc:
        parser.error(str(exc))

    run_xml = build_xml(
        args.case, RUN_SAFETY_SEC, RUN_SAFETY_SEC, scale, random_seed
    )
    validate_xml(args.case, run_xml, RUN_SAFETY_SEC, RUN_SAFETY_SEC, scale, random_seed)
    outputs = [
        (args.output, run_xml),
        (
            args.config_output,
            build_config(
                args.case,
                warmup_txns,
                roi_txns,
                scale,
                args.profiling,
                args.seeded,
                lo_quickack,
                random_seed,
            ),
        ),
    ]
    if args.seed_output is not None:
        seed_xml = build_xml(args.case, 0, SEED_TIME_SEC, scale, random_seed)
        validate_xml(args.case, seed_xml, 0, SEED_TIME_SEC, scale, random_seed)
        outputs.append((args.seed_output, seed_xml))
    for path, text in outputs:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
