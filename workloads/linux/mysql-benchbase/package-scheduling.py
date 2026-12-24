#!/usr/bin/env python3
"""Validate and package MariaDB/BenchBase CPU partitioning."""
import importlib.util
import os
from pathlib import Path
import re
import sys

spec = importlib.util.spec_from_file_location('policy', Path(__file__).resolve().parents[3] / 'scripts/package-workload-policy.py')
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)


def install(root):
    server = os.environ.get('MYSQL_BENCHBASE_SERVER_CPUS', '')
    client = os.environ.get('MYSQL_BENCHBASE_CLIENT_CPUS', '')
    terminals = os.environ.get('MYSQL_BENCHBASE_TERMINALS', '')
    split = bool(server or client)
    harts = int(os.environ.get('HARTS', '2')) if os.environ.get('MULTIHART', '0') == '1' else 1
    cpus = os.environ.get('WORKLOAD_CPUS') or (f'0-{harts-1}' if harts > 1 else '0')
    values = {}
    if split:
        server = server or cpus
        client = client or cpus
        servers, clients = policy.cpuset(server, harts), policy.cpuset(client, harts)
        allowed = policy.cpuset(cpus, harts)
        if not (servers | clients) <= allowed:
            raise ValueError('server/client CPUs must be within WORKLOAD_CPUS')
        policy.check_profile_cpus(servers | clients, harts, 'combined server/client affinity')
        if servers & clients:
            raise ValueError('MariaDB and BenchBase CPU lists overlap')
        values.update(MYSQL_BENCHBASE_SERVER_CPUS=server, MYSQL_BENCHBASE_CLIENT_CPUS=client)
    if terminals:
        if not re.fullmatch('[0-9]+', terminals) or not 1 <= int(terminals) <= 128:
            raise ValueError('MYSQL_BENCHBASE_TERMINALS must be in 1..128')
        values['MYSQL_BENCHBASE_TERMINALS'] = terminals
    if split and not (root / "etc/default/workload-policy").exists():
        policy.install(root, force=True)
    if not values:
        return
    content = policy.default_values(values)
    if split:
        content += '''workload_cpu_count "$MYSQL_BENCHBASE_SERVER_CPUS" >/dev/null || return 2
MYSQL_BENCHBASE_CLIENT_CPU_COUNT=$(workload_cpu_count "$MYSQL_BENCHBASE_CLIENT_CPUS") || return 2
"$workload_bb" awk -v server="$MYSQL_BENCHBASE_SERVER_CPUS" -v client="$MYSQL_BENCHBASE_CLIENT_CPUS" -v allowed="${WORKLOAD_CPUS:-0-$((WORKLOAD_HARTS - 1))}" '
    function add(mask,role, n,a,i,k,b,j,last) {
        n=split(mask,a,","); for(i=1;i<=n;i++) {
            k=split(a[i],b,"-"); last=k==2?b[2]:b[1];
            for(j=b[1]+0;j<=last+0;j++) {
                if(role==0) pool[j]=1;
                else if(!pool[j]) bad=1;
                if(role==1) servers[j]=1;
                if(role==2 && servers[j]) bad=1;
            }
        }
    }
    BEGIN {add(allowed,0);add(server,1);add(client,2);exit bad}' || {
    echo "MYSQL_BENCHBASE_CPU_PARTITION_INVALID" >&2
    return 2
}
export MYSQL_BENCHBASE_CLIENT_CPU_COUNT
'''
    if terminals:
        content += '''case "$MYSQL_BENCHBASE_TERMINALS" in ''|*[!0-9]*) return 2 ;; esac
[ "$MYSQL_BENCHBASE_TERMINALS" -ge 1 ] && [ "$MYSQL_BENCHBASE_TERMINALS" -le 128 ] || return 2
'''
    policy.replace_file(policy.guest_root(root) / 'etc/default/mysql-benchbase-scheduling', content)


if __name__ == '__main__':
    try:
        install(Path(sys.argv[1]))
    except (ValueError, KeyError) as exc:
        raise SystemExit(str(exc))
