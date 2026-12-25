#!/usr/bin/env python3
"""Validate explicit CPU partitions using the shared policy installer."""
import importlib.util
import os
from pathlib import Path
import sys

scripts = Path(__file__).resolve().parents[3] / "scripts"
spec = importlib.util.spec_from_file_location("policy", scripts / "package-workload-policy.py")
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)


def install(root):
    harts = int(os.environ["HARTS"]) if os.environ.get("MULTIHART") == "1" else 1
    server = os.environ.get("DB_SERVER_CPUS", "")
    client = os.environ.get("DB_CLIENT_CPUS", "")
    if not server or not client:
        raise ValueError("set both DB_SERVER_CPUS and DB_CLIENT_CPUS")
    servers = policy.cpuset(server, harts)
    clients = policy.cpuset(client, harts)
    if servers & clients:
        raise ValueError("server/client CPU lists overlap")
    pool = os.environ.get("WORKLOAD_CPUS")
    if pool and not (servers | clients) <= policy.cpuset(pool, harts):
        raise ValueError("server/client CPUs must be within WORKLOAD_CPUS")
    policy.check_profile_cpus(servers | clients, harts, "combined server/client affinity")
    if not (root / "etc/default/workload-policy").exists():
        policy.install(root, force=True)
    policy.replace_file(policy.guest_root(root) / "etc/default/db-scheduling",
                        f"DB_SERVER_CPUS={server}\nDB_CLIENT_CPUS={client}\nDB_CLIENT_COUNT={len(clients)}\n")


if __name__ == "__main__":
    try:
        install(Path(sys.argv[1]))
    except (KeyError, ValueError) as exc:
        raise SystemExit(str(exc))
