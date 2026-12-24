#!/usr/bin/env python3
"""Install opt-in scheduling support without adding default guest dependencies."""
import sys
import os
from pathlib import Path
import re
import shlex
import shutil


def cpuset(text, harts):
    result = set()
    for part in text.split(','):
        if not re.fullmatch(r'[0-9]+(?:-[0-9]+)?', part):
            raise ValueError(f'invalid CPU list: {text}')
        ends = [int(value) for value in part.split('-')]
        if not 0 <= ends[0] <= ends[-1] < harts:
            raise ValueError(f'CPU list {text} outside 0..{harts - 1}')
        result.update(range(ends[0], ends[-1] + 1))
    return result


def default_values(values):
    return ''.join(f'{key}=${{{key}:-{shlex.quote(str(value))}}}\nexport {key}\n' for key, value in values.items())


def replace_file(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.unlink(missing_ok=True)
    path.write_text(content, encoding='utf-8')


def guest_root(root):
    path = Path(os.environ.get('MULTIHART_TRAP_ROOT', '/'))
    if not path.is_absolute() or '..' in path.parts:
        raise ValueError('MULTIHART_TRAP_ROOT must be an absolute guest path without ..')
    guest = root / path.relative_to('/')
    guest.resolve().relative_to(root.resolve())
    return guest


def check_profile_cpus(cpus, harts, name):
    if harts > 1 and os.environ.get('PROFILING') == '1' and 0 not in cpus:
        raise ValueError(f'{name} must include hart 0 for multi-hart profiling (QEMU BBV and SimPoint)')


def install(root, force=False):
    cpus = os.environ.get('WORKLOAD_CPUS', '')
    policy = os.environ.get('WORKLOAD_RT_POLICY') or 'off'
    if not force and not cpus and policy == 'off':
        return None
    harts = int(os.environ.get('HARTS', '2')) if os.environ.get('MULTIHART', '0') == '1' else 1
    if not 1 <= harts <= 128:
        raise ValueError('configured harts must be in 1..128')
    if cpus:
        allowed = cpuset(cpus, harts)
        check_profile_cpus(allowed, harts, 'WORKLOAD_CPUS')
        if os.environ.get('MULTIHART_MODE') == 'parallel' and len(allowed) != harts:
            raise ValueError(f'parallel mode requires WORKLOAD_CPUS to cover all harts (0-{harts - 1})')
    if policy not in ('off', 'fifo', 'rr'):
        raise ValueError('RT policy must be off, fifo or rr')
    values = dict(WORKLOAD_SCHEDULING='1', WORKLOAD_HARTS=harts, WORKLOAD_CPUS=cpus,
                  WORKLOAD_RT_POLICY=policy, WORKLOAD_POLICY_DEBUG=os.environ.get('WORKLOAD_POLICY_DEBUG', '0'))
    if values['WORKLOAD_POLICY_DEBUG'] not in ('0', '1'):
        raise ValueError('WORKLOAD_POLICY_DEBUG must be 0 or 1')
    if policy != 'off':
        priority = os.environ.get('WORKLOAD_RT_PRIORITY', '50')
        if not re.fullmatch(r'[0-9]+', priority) or not 1 <= int(priority) <= 99:
            raise ValueError('RT priority must be in 1..99')
        values['WORKLOAD_RT_PRIORITY'] = priority
    content = default_values(values) + '''workload_bb=/usr/bin/busybox
[ -x "$workload_bb" ] || workload_bb=/bin/busybox
. /usr/lib/workload-policy.sh
WORKLOAD_CPU_COUNT=$WORKLOAD_HARTS
if [ -n "$WORKLOAD_CPUS" ]; then
    WORKLOAD_CPU_COUNT=$(workload_cpu_count "$WORKLOAD_CPUS") || return 2
fi
export WORKLOAD_CPU_COUNT
'''
    scripts = Path(__file__).resolve().parent
    guest = guest_root(root)
    roots = [root] if guest == root else [root, guest]
    for dst in roots:
        replace_file(dst / 'etc/default/workload-policy', content)
        for source, target in [('workload-exec.sh', 'usr/bin/workload-exec'), ('workload-policy.sh', 'usr/lib/workload-policy.sh')]:
            replace_file(dst / target, (scripts / source).read_text())
            (dst / target).chmod(0o755)
    if policy != 'off' and guest != root:
        # The chroot's own BusyBox may lack chrt.
        busybox = Path(os.environ.get('WORKLOAD_CHRT_BUSYBOX') or str(Path(os.environ['BUILDROOT_DIR']) / 'output/target/bin/busybox'))
        if not busybox.is_file():
            raise ValueError('WORKLOAD_CHRT_BUSYBOX must name the Buildroot BusyBox executable')
        target = guest / 'usr/lib/workload/busybox'
        target.parent.mkdir(parents=True, exist_ok=True)
        target.unlink(missing_ok=True)
        shutil.copyfile(busybox, target)
        target.chmod(0o755)
    return values


if __name__ == '__main__':
    try:
        install(Path(sys.argv[1]))
    except (ValueError, KeyError) as exc:
        raise SystemExit(str(exc))
