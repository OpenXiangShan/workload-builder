#!/usr/bin/env python3
import argparse
import shutil
import shlex
import re
from pathlib import Path


MAX_HARTS = 128


def positive_harts(value):
    try:
        harts = int(value, 0)
    except ValueError as exc:
        raise argparse.ArgumentTypeError("HARTS must be an integer") from exc
    if not 2 <= harts <= MAX_HARTS:
        raise argparse.ArgumentTypeError(f"HARTS must be in the range 2..{MAX_HARTS}")
    return harts


def workload_name(value):
    path = Path(value)
    if not value or value in (".", "..") or path.name != value:
        raise argparse.ArgumentTypeError("workload name must be a single directory name")
    return value


def copy_workload_tree(src, dst):
    if dst.exists():
        shutil.rmtree(dst)
    shutil.copytree(src, dst, symlinks=True)


def write_task_script(workload_dir, workload, hart, root_env="", entry_roi=False, entry="run.sh"):
    task = workload_dir / "task.sh"
    workload_path = f"/{workload}{hart}"
    command = f'/bin/sh "{workload_path}/{entry}"'
    if root_env:
        command = f'{root_env}="{workload_path}" {command}'
    begin_markers = [] if entry_roi else [
        "/bin/nemu-trap 256", "/bin/nemu-trap 257"]
    task.write_text(
        "\n".join(
            [
                "#!/bin/sh",
                "set -e",
                *begin_markers,
                "set +e",
                command,
                "status=$?",
                "set -e",
                "/bin/nemu-trap 258",
                "exit $status",
                "",
            ]
        ),
        encoding="utf-8",
    )
    task.chmod(0o755)


def write_launcher(pkg_dir, harts, workload):
    lines = [
        "#!/bin/sh",
        "",
        "run_taskset() {",
        '  cpu="$1"',
        "  shift",
        "",
        "  if [ -x /usr/bin/taskset ]; then",
        '    /usr/bin/taskset -c "$cpu" "$@"',
        "  elif [ -x /bin/taskset ]; then",
        '    /bin/taskset -c "$cpu" "$@"',
        "  else",
        '    echo "launch_multihart.sh: taskset not found"',
        "    exit 127",
        "  fi",
        "}",
        "",
        "set +e",
    ]
    for hart in range(harts):
        lines.append(f"run_taskset {hart} /{workload}{hart}/task.sh &")
        lines.append(f"pid{hart}=$!")
    lines.append("status=0")
    for hart in range(harts):
        lines.append(f'wait "$pid{hart}"')
        lines.append("rc=$?")
        lines.append('if [ "$status" -eq 0 ] && [ "$rc" -ne 0 ]; then')
        lines.append("  status=$rc")
        lines.append("fi")
    lines.append('/bin/nemu-trap "$status"')
    lines.append("exit $status")
    lines.append("")

    common = pkg_dir / f"{workload}_common"
    common.mkdir(parents=True, exist_ok=True)
    launcher = common / "launch_multihart.sh"
    launcher.write_text("\n".join(lines), encoding="utf-8")
    launcher.chmod(0o755)


def transform(pkg_dir, harts, workload, root_env="", entry_roi=False, entry="run.sh"):
    pkg_dir = pkg_dir.resolve()
    workload_dir = pkg_dir / workload
    if not workload_dir.is_dir():
        raise RuntimeError(f"single-hart /{workload} tree is missing under {pkg_dir}")
    if not (workload_dir / entry).is_file():
        raise RuntimeError(f"single-hart {entry} is missing under {workload_dir}")
    common = pkg_dir / f"{workload}_common"
    if common.exists():
        shutil.rmtree(common)
    common.mkdir(parents=True)

    source = pkg_dir / f".{workload}_multihart_source"
    if source.exists():
        shutil.rmtree(source)
    shutil.copytree(workload_dir, source, symlinks=True)
    try:
        for hart in range(harts):
            hart_dir = pkg_dir / f"{workload}{hart}"
            copy_workload_tree(source, hart_dir)
            write_task_script(hart_dir, workload, hart, root_env, entry_roi, entry)
        shutil.rmtree(workload_dir)
    finally:
        shutil.rmtree(source)

    write_launcher(pkg_dir, harts, workload)
    etc = pkg_dir / "etc"
    etc.mkdir(parents=True, exist_ok=True)
    (etc / "inittab").unlink(missing_ok=True)
    (etc / "inittab").write_text(
        f"::once:/bin/sh /{workload}_common/launch_multihart.sh\n", encoding="utf-8"
    )

def shell_config(values):
    return ''.join(f'{key}={shlex.quote(str(value))}\nexport {key}\n' for key, value in values.items())


def transform_shared(pkg_dir, harts, workload, mode, entry, roi_mode, timeout, trap_path, trap_root, profiling):
    if not (pkg_dir / workload / entry).is_file():
        raise ValueError(f'/{workload}/{entry} is missing under {pkg_dir}')
    if roi_mode == 'broadcast' and mode != 'shared':
        raise ValueError('broadcast ROI requires shared mode')
    if roi_mode in ('barrier', 'pre-launch') and mode != 'parallel':
        raise ValueError(f'{roi_mode} ROI requires parallel mode')
    scripts = Path(__file__).resolve().parent
    common = pkg_dir / f'{workload}_common'
    common.mkdir(parents=True, exist_ok=True)
    values = dict(WORKLOAD_HARTS=harts, WORKLOAD_TASK=1,
                  MULTIHART_NAME=workload, MULTIHART_MODE=mode,
                  MULTIHART_ENTRY=f'/{workload}/{entry}',
                  MULTIHART_ROI_MODE=roi_mode if profiling else 'none',
                  MULTIHART_PROFILING=profiling, MULTIHART_ROI_TIMEOUT_SEC=timeout,
                  MULTIHART_STATE='/run/workload')
    launcher = common / 'launch_multihart.sh'
    launcher.unlink(missing_ok=True)
    if profiling and roi_mode in ('broadcast', 'barrier'):
        helper = pkg_dir / trap_path.lstrip('/')
        raw = helper.with_name(helper.name + '-raw')
        guest_raw = '/' + str(Path(trap_path).relative_to(trap_root).with_name(raw.name))
        content = '#!/bin/sh\n' + shell_config(dict(values, MULTIHART_RAW_TRAP=guest_raw)) + (scripts / 'multihart-roi.sh').read_text()
        if helper.is_file():
            raw.unlink(missing_ok=True)
            helper.rename(raw)
        else:
            # The kernel's built-in initramfs can provide the trap. Install
            # its wrapper at boot, after the workload archive has been merged.
            helper = common / 'nemu-trap-roi'
            helper.unlink(missing_ok=True)
            values.update(MULTIHART_TRAP_PATH=trap_path,
                          MULTIHART_ROI_HELPER=f'/{workload}_common/nemu-trap-roi')
        helper.write_text(content, encoding='utf-8')
        helper.chmod(0o755)
    launcher.write_text('#!/bin/sh\n' + shell_config(values) + (scripts / 'multihart-launch.sh').read_text())
    launcher.chmod(0o755)
    etc = pkg_dir / 'etc'
    etc.mkdir(parents=True, exist_ok=True)
    (etc / 'inittab').unlink(missing_ok=True)
    (etc / 'inittab').write_text(f'::once:/bin/sh /{workload}_common/launch_multihart.sh\n', encoding='utf-8')


def positive_timeout(value):
    if not re.fullmatch(r'[1-9][0-9]*', value):
        raise argparse.ArgumentTypeError('ROI timeout must be a positive integer in seconds')
    return int(value)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--pkg-dir', required=True, type=Path)
    parser.add_argument('--harts', required=True, type=positive_harts)
    parser.add_argument('--workload-name', required=True, type=workload_name)
    parser.add_argument('--mode', choices=('copies', 'shared', 'parallel'), default='copies')
    parser.add_argument('--entry', default='run.sh', type=workload_name)
    parser.add_argument('--copies-root-env', default='')
    parser.add_argument('--copies-entry-roi', action='store_true')
    parser.add_argument('--profiling', type=int, choices=(0, 1), default=0)
    parser.add_argument('--roi-mode', choices=('none', 'broadcast', 'barrier', 'pre-launch'), default='none')
    parser.add_argument('--roi-timeout', type=positive_timeout, default=300)
    parser.add_argument('--trap-path', default='/bin/nemu-trap')
    parser.add_argument('--trap-root', default='/')
    args = parser.parse_args()
    trap = Path(args.trap_path)
    if not trap.is_absolute() or '..' in trap.parts:
        parser.error('trap path must be an absolute guest path without ..')
    if args.copies_root_env and not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', args.copies_root_env):
        parser.error('copies root environment variable must be a shell identifier')
    if args.mode == 'copies':
        transform(args.pkg_dir, args.harts, args.workload_name, args.copies_root_env, args.copies_entry_roi, args.entry)
    else:
        transform_shared(args.pkg_dir, args.harts, args.workload_name, args.mode, args.entry,
                         args.roi_mode, args.roi_timeout, args.trap_path, args.trap_root, args.profiling)


if __name__ == '__main__':
    try:
        main()
    except (ValueError, RuntimeError) as exc:
        raise SystemExit(str(exc))
