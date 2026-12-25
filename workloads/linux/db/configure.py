#!/usr/bin/env python3
"""Generate the guest parameters and one native BenchBase warmup/measurement."""
import os
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "mysql-benchbase"))
from gen_benchbase_xml import CASE_SPECS, build_xml, normalize_scale, resolve_seconds


def configure(guest, name):
    env = os.environ
    engine, case = name.split("-", 1)
    driver = "sysbench" if case == "sysbench" else "benchbase"
    defaults = CASE_SPECS.get(case, {"warmup_sec": 5, "roi_sec": 120})
    warmup = resolve_seconds(env.get("DB_WARMUP_SEC"), defaults["warmup_sec"], "warmup")
    roi = resolve_seconds(env.get("DB_ROI_SEC"), defaults["roi_sec"], "ROI")
    settings = dict(name=name, driver=driver, engine=engine, warmup=warmup, roi=roi,
                    profiling=env["PROFILING"])
    if driver == "sysbench":
        settings["tables"] = resolve_seconds(env.get("DB_TABLES"), 4, "tables")
        settings["rows"] = resolve_seconds(env.get("DB_TABLE_SIZE"), 100000, "table size")
    else:
        scale = normalize_scale(env.get("DB_SCALE"), defaults["scale"])
        xml = ET.fromstring(build_xml(case, warmup, roi, scale))
        xml.find("type").text = "POSTGRES"
        xml.find("driver").text = "org.postgresql.Driver"
        xml.find("url").text = ("jdbc:postgresql://127.0.0.1:5432/benchbase"
                                "?sslmode=disable&reWriteBatchedInserts=true")
        works = xml.find("works")
        works.remove(works[0])
        ET.SubElement(works[0], "warmup").text = str(warmup)
        ET.indent(xml)
        ET.ElementTree(xml).write(guest / "db/benchbase.xml")
    (guest / "etc/default/db").write_text("".join(f"{k}={v}\n" for k, v in settings.items()))


if __name__ == "__main__":
    configure(Path(sys.argv[1]), sys.argv[2])
