#!/usr/bin/env python3
"""Generate the MariaDB BenchBase configuration XML for all ten cases.

The templates mirror the verified MySQL/MariaDB recipes: every case uses
TRANSACTION_READ_COMMITTED, rate=unlimited, batchsize=128, the MySQL Connector/J
driver against 127.0.0.1, and the upstream procedure/weight mix.  Each XML has
two ``<work>`` phases: phase 1 warms up the same JVM, the ThreadBench hook then
emits ``nemu-trap 257`` and resets the measurement window, and phase 2 is the
measured steady-state OLTP interval.  Schema/data creation is done in a
separate ``--create=true --load=true`` preparation process.
"""

from __future__ import annotations

import argparse
from decimal import Decimal, InvalidOperation
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

CASES = (
    "tpcc",
    "ycsb",
    "smallbank",
    "sibench",
    "tatp",
    "twitter",
    "voter",
    "wikipedia",
    "epinions",
    "seats",
)

RANDOM_SEED = "20261204"
JDBC_URL = (
    "jdbc:mysql://127.0.0.1:3306/benchbase?rewriteBatchedStatements=true"
    "&allowPublicKeyRetrieval=True&sslMode=DISABLED&useSSL=false"
)

# Defaults match the verified 16 GiB production contracts. Every value can be
# overridden from make.
CASE_SPECS = {
    "tpcc": {
        "warmup_sec": 3,
        "roi_sec": 80,
        "scale": "1",
        "terminals": 2,
        "weights": "45,43,4,4,4",
        "procedures": (
            "NewOrder",
            "Payment",
            "OrderStatus",
            "Delivery",
            "StockLevel",
        ),
        "pre_scale_fields": (),
        "post_scale_fields": (),
    },
    "ycsb": {
        "warmup_sec": 12,
        "roi_sec": 135,
        "scale": "10",
        "terminals": 2,
        "weights": "50,5,15,10,10,10",
        "procedures": (
            "ReadRecord",
            "InsertRecord",
            "ScanRecord",
            "UpdateRecord",
            "DeleteRecord",
            "ReadModifyWriteRecord",
        ),
        "pre_scale_fields": (
            ("fieldSize", "100"),
            ("loaderThreads", "1"),
            ("retries", "1"),
        ),
        "post_scale_fields": (("randomSeed", RANDOM_SEED),),
    },
    "smallbank": {
        "warmup_sec": 5,
        "roi_sec": 148,
        "scale": "1",
        "terminals": 1,
        "weights": "15,15,15,25,15,15",
        "procedures": (
            "Amalgamate",
            "Balance",
            "DepositChecking",
            "SendPayment",
            "TransactSavings",
            "WriteCheck",
        ),
        "pre_scale_fields": (("loaderThreads", "1"),),
        "post_scale_fields": (("randomSeed", RANDOM_SEED),),
    },
    "sibench": {
        "warmup_sec": 3,
        "roi_sec": 135,
        "scale": "1",
        "terminals": 2,
        "weights": "50,50",
        "procedures": ("MinRecord", "UpdateRecord"),
        "pre_scale_fields": (("loaderThreads", "1"),),
        "post_scale_fields": (("randomSeed", RANDOM_SEED),),
    },
    "tatp": {
        "warmup_sec": 8,
        "roi_sec": 150,
        "scale": "1",
        "terminals": 2,
        "weights": "2,35,10,35,2,14,2",
        "procedures": (
            "DeleteCallForwarding",
            "GetAccessData",
            "GetNewDestination",
            "GetSubscriberData",
            "InsertCallForwarding",
            "UpdateLocation",
            "UpdateSubscriberData",
        ),
        "pre_scale_fields": (("loaderThreads", "1"),),
        "post_scale_fields": (("randomSeed", RANDOM_SEED),),
    },
    "twitter": {
        "warmup_sec": 3,
        "roi_sec": 133,
        "scale": "1",
        "terminals": 2,
        "weights": "1,1,7,90,1",
        "procedures": (
            "GetTweet",
            "GetTweetsFromFollowing",
            "GetFollowers",
            "GetUserTweets",
            "InsertTweet",
        ),
        "pre_scale_fields": (),
        "post_scale_fields": (
            ("randomSeed", RANDOM_SEED),
            ("tracefile", "data/twitter/twitter_tweetids.txt"),
            ("tracefile2", "data/twitter/twitter_user_ids.txt"),
            ("base_ip", "10.1."),
        ),
    },
    "voter": {
        "warmup_sec": 5,
        "roi_sec": 141,
        "scale": "1",
        "terminals": 2,
        "weights": "100",
        "procedures": ("Vote",),
        "pre_scale_fields": (("loaderThreads", "1"),),
        "post_scale_fields": (("randomSeed", RANDOM_SEED),),
    },
    "wikipedia": {
        "warmup_sec": 5,
        "roi_sec": 151,
        "scale": "1",
        "terminals": 2,
        "weights": "1,1,7,90,1",
        "procedures": (
            "AddWatchList",
            "RemoveWatchList",
            "UpdatePage",
            "GetPageAnonymous",
            "GetPageAuthenticated",
        ),
        "pre_scale_fields": (),
        "post_scale_fields": (("randomSeed", RANDOM_SEED),),
    },
    "epinions": {
        "warmup_sec": 10,
        "roi_sec": 145,
        "scale": "1",
        "terminals": 2,
        "weights": "10,10,10,10,10,10,10,10,20",
        "procedures": (
            "GetReviewItemById",
            "GetReviewsByUser",
            "GetAverageRatingByTrustedUser",
            "GetItemAverageRating",
            "GetItemReviewsByTrustedUser",
            "UpdateUserName",
            "UpdateItemTitle",
            "UpdateReviewRating",
            "UpdateTrustRating",
        ),
        "pre_scale_fields": (),
        "post_scale_fields": (("randomSeed", RANDOM_SEED),),
    },
    "seats": {
        "warmup_sec": 8,
        "roi_sec": 140,
        "scale": "0.02",
        "terminals": 2,
        "weights": "10,10,35,20,10,15",
        "procedures": (
            "DeleteReservation",
            "FindFlights",
            "FindOpenSeats",
            "NewReservation",
            "UpdateCustomer",
            "UpdateReservation",
        ),
        "pre_scale_fields": (),
        "post_scale_fields": (("randomSeed", RANDOM_SEED),),
    },
}


def normalize_scale(value: str | None, default: str) -> str:
    raw = default if value is None or value == "" else value
    try:
        scale = Decimal(str(raw))
    except InvalidOperation as exc:
        raise ValueError(f"scale must be a positive decimal number: {raw!r}") from exc
    if scale <= 0:
        raise ValueError(f"scale must be positive: {raw!r}")
    return format(scale.normalize(), "f")


def resolve_seconds(value: str | None, default: int, name: str) -> int:
    if value is None or value == "":
        return default
    try:
        seconds = int(str(value), 10)
    except ValueError as exc:
        raise ValueError(f"{name} must be a positive integer: {value!r}") from exc
    if seconds <= 0:
        raise ValueError(f"{name} must be positive: {value!r}")
    return seconds


def build_xml(case_name: str, warmup_sec: int, roi_sec: int, scale: str) -> str:
    spec = CASE_SPECS[case_name]
    weights = [part.strip() for part in spec["weights"].split(",")]
    if len(weights) != len(spec["procedures"]):
        raise ValueError(f"{case_name}: weights/procedures length mismatch")

    root = ET.Element("parameters")

    def add(parent: ET.Element, tag: str, text: str) -> ET.Element:
        node = ET.SubElement(parent, tag)
        node.text = str(text)
        return node

    add(root, "type", "MYSQL")
    add(root, "driver", "com.mysql.cj.jdbc.Driver")
    add(root, "url", JDBC_URL)
    add(root, "username", "admin")
    add(root, "password", "password")
    add(root, "isolation", "TRANSACTION_READ_COMMITTED")
    add(root, "batchsize", "128")
    for tag, value in spec["pre_scale_fields"]:
        add(root, tag, value)
    add(root, "scalefactor", scale)
    for tag, value in spec["post_scale_fields"]:
        add(root, tag, value)
    add(root, "terminals", str(spec["terminals"]))

    works = ET.SubElement(root, "works")
    for seconds in (warmup_sec, roi_sec):
        work = ET.SubElement(works, "work")
        add(work, "time", str(seconds))
        add(work, "rate", "unlimited")
        add(work, "weights", spec["weights"])

    transaction_types = ET.SubElement(root, "transactiontypes")
    for procedure in spec["procedures"]:
        transaction_type = ET.SubElement(transaction_types, "transactiontype")
        add(transaction_type, "name", procedure)

    ET.indent(root, space="    ")
    return '<?xml version="1.0"?>\n' + ET.tostring(root, encoding="unicode") + "\n"


def build_config(
    case_name: str,
    warmup_sec: int,
    roi_sec: int,
    scale: str,
    profiling: str,
    seeded: str,
) -> str:
    lines = [
        "# Generated by gen_benchbase_xml.py; sourced by /mysql-benchbase/run.sh.",
        f"MYSQL_BENCHBASE_CASE={case_name}",
        f"MYSQL_BENCHBASE_WARMUP_SEC={warmup_sec}",
        f"MYSQL_BENCHBASE_ROI_SEC={roi_sec}",
        f"MYSQL_BENCHBASE_SCALE={scale}",
        f"MYSQL_BENCHBASE_PROFILING={profiling}",
        f"MYSQL_BENCHBASE_SEEDED={seeded}",
    ]
    return "\n".join(lines) + "\n"


def validate_xml(
    case_name: str, text: str, warmup_sec: int, roi_sec: int, scale: str
) -> None:
    root = ET.fromstring(text)
    spec = CASE_SPECS[case_name]
    expected = {
        "type": "MYSQL",
        "driver": "com.mysql.cj.jdbc.Driver",
        "url": JDBC_URL,
        "username": "admin",
        "password": "password",
        "isolation": "TRANSACTION_READ_COMMITTED",
        "batchsize": "128",
        "scalefactor": scale,
        "terminals": str(spec["terminals"]),
    }
    for tag, value in expected.items():
        actual = root.findtext(tag)
        if actual != value:
            raise ValueError(f"{case_name}: {tag}={actual!r}, expected {value!r}")
    works = root.findall("works/work")
    if len(works) != 2:
        raise ValueError(f"{case_name}: expected two <works>/<work> phases, got {len(works)}")
    for index, (work, seconds) in enumerate(zip(works, (warmup_sec, roi_sec)), start=1):
        if work.findtext("time") != str(seconds):
            raise ValueError(f"{case_name}: unexpected work[{index}] time")
        if work.findtext("rate") != "unlimited":
            raise ValueError(f"{case_name}: work[{index}] rate must be unlimited")
        if work.findtext("weights") != spec["weights"]:
            raise ValueError(f"{case_name}: unexpected work[{index}] weights")
        if work.find("warmup") is not None:
            raise ValueError(f"{case_name}: work[{index}] must not use native <warmup>")
    names = [
        node.findtext("name")
        for node in root.findall("transactiontypes/transactiontype")
    ]
    if tuple(names) != tuple(spec["procedures"]):
        raise ValueError(f"{case_name}: unexpected transactiontypes: {names}")
    for tag, value in spec["pre_scale_fields"] + spec["post_scale_fields"]:
        if root.findtext(tag) != value:
            raise ValueError(f"{case_name}: unexpected {tag}={root.findtext(tag)!r}")


def self_test() -> None:
    for case_name in CASES:
        spec = CASE_SPECS[case_name]
        scale = normalize_scale(None, spec["scale"])
        xml = build_xml(case_name, spec["warmup_sec"], spec["roi_sec"], scale)
        validate_xml(case_name, xml, spec["warmup_sec"], spec["roi_sec"], scale)
        config = build_config(
            case_name, spec["warmup_sec"], spec["roi_sec"], scale, "1", "0"
        )
        for token in (
            f"MYSQL_BENCHBASE_CASE={case_name}",
            f"MYSQL_BENCHBASE_WARMUP_SEC={spec['warmup_sec']}",
            f"MYSQL_BENCHBASE_ROI_SEC={spec['roi_sec']}",
            f"MYSQL_BENCHBASE_SCALE={scale}",
        ):
            if token not in config:
                raise ValueError(f"{case_name}: missing config line {token}")
    # Exercise the override path used by smoke runs and scale normalization.
    smoke = build_xml("tpcc", 1, 2, normalize_scale("1.0", "1"))
    validate_xml("tpcc", smoke, 1, 2, "1")
    print(f"SELF_TEST_OK cases={len(CASES)}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--case", choices=CASES)
    parser.add_argument("--warmup-sec", default=None)
    parser.add_argument("--roi-sec", default=None)
    parser.add_argument("--scale", default=None)
    parser.add_argument("--profiling", choices=("0", "1"), default="1")
    parser.add_argument("--seeded", choices=("0", "1"), default="0")
    parser.add_argument("--output", type=Path)
    parser.add_argument("--config-output", type=Path)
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
    for flag, value in (
        ("--output", args.output),
        ("--config-output", args.config_output),
    ):
        if value is None:
            parser.error(f"{flag} is required")

    spec = CASE_SPECS[args.case]
    try:
        warmup_sec = resolve_seconds(args.warmup_sec, spec["warmup_sec"], "warmup-sec")
        roi_sec = resolve_seconds(args.roi_sec, spec["roi_sec"], "roi-sec")
        scale = normalize_scale(args.scale, spec["scale"])
    except ValueError as exc:
        parser.error(str(exc))

    outputs = (
        (args.output, build_xml(args.case, warmup_sec, roi_sec, scale)),
        (
            args.config_output,
            build_config(
                args.case,
                warmup_sec,
                roi_sec,
                scale,
                args.profiling,
                args.seeded,
            ),
        ),
    )
    for path, text in outputs:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
