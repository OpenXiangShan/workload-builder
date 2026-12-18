#!/usr/bin/env python3
"""Build and describe Host/Guest pairs for virtual workload inputs."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shlex
import shutil
import stat
import struct
import subprocess
import tempfile
from pathlib import Path
from typing import Any


MEMORY_RE = re.compile(r"[1-9][0-9]*[KMGTkmgt]")
HARTS_RE = re.compile(r"[1-9][0-9]*")
WORKLOAD_INIT_ACTIONS = {"sysinit", "wait", "once"}
HOST_FIRMWARE_NAMES = {"nemu": "fw_payload.bin", "qemu": "fw_payload.qemu.bin"}
HOST_ENTROPY_SEED = hashlib.sha256(
    b"workload-builder virt host deterministic seed v1"
).digest()
FDT_MAGIC = 0xD00DFEED
FDT_BEGIN_NODE = 1
FDT_END_NODE = 2
FDT_PROP = 3
FDT_NOP = 4
FDT_END = 9
RISCV_IMAGE_MAGIC = b"RSC\x05"


class InputKind:
    LINUX = "linux"
    BAREMETAL = "baremetal"


def read_be32(data: bytes, offset: int) -> int:
    return int.from_bytes(data[offset : offset + 4], "big")


def read_be_cells(data: bytes, offset: int, cells: int) -> int:
    end = offset + cells * 4
    if end > len(data):
        raise ValueError("truncated FDT cell array")
    value = 0
    for index in range(cells):
        value = (value << 32) | read_be32(data, offset + index * 4)
    return value


def fdt_strings(data: bytes, offset: int, size: int) -> bytes:
    end = offset + size
    if offset < 0 or end > len(data):
        raise ValueError("truncated FDT strings block")
    return data[offset:end]


def fdt_string(strings: bytes, offset: int) -> str:
    if offset < 0 or offset >= len(strings):
        raise ValueError("invalid FDT property name offset")
    end = strings.find(b"\0", offset)
    if end < 0:
        raise ValueError("unterminated FDT property name")
    return strings[offset:end].decode("ascii")


def parse_fdt(data: bytes, offset: int) -> dict[str, int] | None:
    if offset < 0 or offset + 40 > len(data) or read_be32(data, offset) != FDT_MAGIC:
        return None
    totalsize = read_be32(data, offset + 4)
    struct_offset = read_be32(data, offset + 8)
    strings_offset = read_be32(data, offset + 12)
    version = read_be32(data, offset + 20)
    struct_size = read_be32(data, offset + 36)
    strings_size = read_be32(data, offset + 32)
    if version < 16 or totalsize < 40 or offset + totalsize > len(data):
        return None
    strings = fdt_strings(data, offset + strings_offset, strings_size)
    struct_start = offset + struct_offset
    struct_end = struct_start + struct_size
    if struct_start < offset or struct_end > offset + totalsize:
        return None

    stack: list[str] = []
    address_cells = 2
    size_cells = 2
    memory_base = None
    memory_size = None
    initrd_start = None
    initrd_end = None
    cursor = struct_start
    try:
        while cursor < struct_end:
            token = read_be32(data, cursor)
            cursor += 4
            if token == FDT_BEGIN_NODE:
                end = data.find(b"\0", cursor, struct_end)
                if end < 0:
                    return None
                stack.append(data[cursor:end].decode("ascii"))
                cursor = (end + 4) & ~3
            elif token == FDT_END_NODE:
                if not stack:
                    return None
                stack.pop()
            elif token == FDT_PROP:
                if cursor + 8 > struct_end:
                    return None
                length = read_be32(data, cursor)
                name_offset = read_be32(data, cursor + 4)
                cursor += 8
                value_end = cursor + length
                if value_end > struct_end:
                    return None
                name = fdt_string(strings, name_offset)
                path = "/" + "/".join(part for part in stack if part)
                if path == "/" and name == "#address-cells" and length >= 4:
                    address_cells = read_be32(data, cursor)
                elif path == "/" and name == "#size-cells" and length >= 4:
                    size_cells = read_be32(data, cursor)
                elif path == "/chosen" and name == "linux,initrd-start":
                    initrd_start = read_be_cells(data, cursor, length // 4)
                elif path == "/chosen" and name == "linux,initrd-end":
                    initrd_end = read_be_cells(data, cursor, length // 4)
                elif stack and stack[-1].startswith("memory@") and name == "reg":
                    if length >= (address_cells + size_cells) * 4:
                        memory_base = read_be_cells(data, cursor, address_cells)
                        memory_size = read_be_cells(
                            data, cursor + address_cells * 4, size_cells
                        )
                cursor = (value_end + 3) & ~3
            elif token == FDT_NOP:
                continue
            elif token == FDT_END:
                break
            else:
                return None
    except (UnicodeDecodeError, ValueError):
        return None
    if None in (memory_base, memory_size, initrd_start, initrd_end):
        return None
    if initrd_end <= initrd_start or memory_size <= 0:
        return None
    return {
        "dtb_offset": offset,
        "dtb_size": totalsize,
        "memory_base": int(memory_base),
        "memory_size": int(memory_size),
        "initrd_start": int(initrd_start),
        "initrd_end": int(initrd_end),
    }


def find_linux_layout(firmware: Path) -> dict[str, int] | None:
    data = firmware.read_bytes()
    images: list[tuple[int, int]] = []
    cursor = 0
    while True:
        marker = data.find(RISCV_IMAGE_MAGIC, cursor)
        if marker < 0:
            break
        if marker < 56:
            cursor = marker + 4
            continue
        image_offset = marker - 56
        if image_offset + 64 <= len(data):
            image_size = int.from_bytes(data[image_offset + 16 : image_offset + 24], "little")
            if image_size > 0 and image_offset + image_size <= len(data):
                images.append((image_offset, image_size))
        cursor = marker + 4
    candidates: list[dict[str, int]] = []
    marker = FDT_MAGIC.to_bytes(4, "big")
    offset = data.find(marker)
    while offset >= 0:
        fdt = parse_fdt(data, offset)
        if fdt is not None:
            initrd_start = fdt["initrd_start"] - fdt["memory_base"]
            initrd_end = fdt["initrd_end"] - fdt["memory_base"]
            if 0 <= initrd_start < initrd_end <= len(data):
                for image_offset, image_size in images:
                    if image_offset < initrd_start <= len(data) and image_offset + image_size <= initrd_start:
                        candidates.append(
                            {
                                **fdt,
                                "image_offset": image_offset,
                                "image_size": image_size,
                                "initrd_offset": initrd_start,
                                "initrd_size": initrd_end - initrd_start,
                            }
                        )
        offset = data.find(marker, offset + 4)
    if len(candidates) != 1:
        return None
    return candidates[0]


def resolve_input_elf(bin_path: Path, explicit: Path | None = None) -> Path | None:
    case = bin_path.name
    for suffix in (".fw_payload.qemu.bin", ".fw_payload.bin", ".bin"):
        if case.endswith(suffix):
            case = case[: -len(suffix)]
            break
    if case in {"fw_payload", "fw_payload.qemu"}:
        case = bin_path.parent.name
    candidates = []
    if explicit is not None:
        candidates.append(explicit)
    else:
        candidates.extend(
            (
                bin_path.parent / "elf" / f"{case}.elf",
                bin_path.parent.parent / "elf" / f"{case}.elf",
            )
        )
    elf = next((candidate for candidate in candidates if candidate.is_file() and candidate.stat().st_size), None)
    if elf is None:
        return None
    header = subprocess.check_output(["readelf", "-h", str(elf)], text=True)
    if "Machine:" not in header or "RISC-V" not in header:
        raise ValueError(f"input ELF is not RISC-V: {elf}")
    return elf


def classify_input(
    bin_path: Path, elf: Path | None = None
) -> tuple[str, Path | None, dict[str, int] | None]:
    require_file(bin_path)
    layout = find_linux_layout(bin_path)
    if layout is not None:
        resolved_elf = resolve_input_elf(bin_path, elf)
        return InputKind.LINUX, resolved_elf, layout
    if bin_path.read_bytes().find(RISCV_IMAGE_MAGIC) >= 0:
        raise ValueError(
            f"Linux Image marker found but no unique DTB/initrd layout was found: {bin_path}"
        )
    if bin_path.suffix == ".bin":
        resolved_elf = resolve_input_elf(bin_path, elf)
        return InputKind.BAREMETAL, resolved_elf, None
    raise ValueError(
        f"input is neither a recognized Linux firmware nor a bare-metal .bin: {bin_path}"
    )


def run(command: list[str], **kwargs: Any) -> subprocess.CompletedProcess[Any]:
    return subprocess.run(command, check=True, **kwargs)


def make_raw_bin_elf(binary: Path, destination: Path) -> None:
    data_size = binary.stat().st_size
    file_offset = 0x1000
    ident = b"\x7fELF" + bytes((2, 1, 1, 0)) + bytes(8)
    elf_header = struct.pack(
        "<16sHHIQQQIHHHHHH",
        ident,
        2,
        0xF3,
        1,
        0x80000000,
        64,
        0,
        0,
        64,
        56,
        1,
        0,
        0,
        0,
    )
    program_header = struct.pack(
        "<IIQQQQQQ",
        1,
        7,
        file_offset,
        0x80000000,
        0x80000000,
        data_size,
        data_size,
        0x1000,
    )
    with destination.open("wb") as output, binary.open("rb") as source:
        output.write(elf_header)
        output.write(program_header)
        output.write(bytes(file_offset - output.tell()))
        shutil.copyfileobj(source, output)


def extract_cpio(archive: Path, destination: Path) -> None:
    destination.mkdir(parents=True, exist_ok=True)
    with archive.open("rb") as source:
        run(
            ["cpio", "-idmu", "--no-absolute-filenames"],
            cwd=destination,
            stdin=source,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )


def pack_cpio(source: Path, archive: Path) -> None:
    archive.parent.mkdir(parents=True, exist_ok=True)
    temporary = archive.with_name(f".{archive.name}.tmp")
    with temporary.open("wb") as output:
        run(
            [
                "sh",
                "-c",
                "find . -print0 | cpio --null -o -H newc --owner=0:0",
            ],
            cwd=source,
            stdout=output,
            stderr=subprocess.PIPE,
        )
    os.replace(temporary, archive)


def validate_resources(guest_harts: str | int, guest_memory: str) -> tuple[int, str]:
    harts = str(guest_harts)
    if not HARTS_RE.fullmatch(harts):
        raise ValueError("VIRT_GUEST_HARTS must be a positive integer")
    if not MEMORY_RE.fullmatch(guest_memory):
        raise ValueError(
            "VIRT_GUEST_MEMORY must be a positive size such as 512M, 8G, or 1T"
        )
    return int(harts), guest_memory.upper()


def validate_qemu_start_timeout(timeout: str | int) -> int:
    value = str(timeout)
    if not re.fullmatch(r"[1-9][0-9]*", value):
        raise ValueError(
            "VIRT_QEMU_START_TIMEOUT must be a positive integer number of seconds"
        )
    return int(value)


def install_guest_console(root: Path) -> None:
    """Provide the early kernel console before devtmpfs is mounted."""
    console = root / "dev" / "console"
    console.parent.mkdir(parents=True, exist_ok=True)
    if os.path.lexists(console):
        metadata = console.lstat()
        if stat.S_ISCHR(metadata.st_mode) and metadata.st_rdev == os.makedev(5, 1):
            return
        if console.is_dir():
            raise ValueError(f"Guest console path is a directory: {console}")
        console.unlink()
    os.mknod(console, stat.S_IFCHR | 0o600, os.makedev(5, 1))


def workload_commands(inittab: Path) -> list[str]:
    commands: list[str] = []
    for line_number, line in enumerate(
        inittab.read_text(encoding="utf-8").splitlines(), start=1
    ):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        fields = line.split(":", 3)
        if len(fields) != 4:
            raise ValueError(f"invalid Guest inittab line {line_number}: {line}")
        action = fields[2]
        if action not in WORKLOAD_INIT_ACTIONS:
            raise ValueError(
                f"unsupported Guest inittab action {action!r} on line {line_number}"
            )
        command = fields[3].strip()
        if not command:
            raise ValueError(f"empty Guest command on inittab line {line_number}")
        commands.append(command)
    if not commands:
        raise ValueError(f"Guest inittab has no workload actions: {inittab}")
    return commands


def guest_command_script(commands: list[str]) -> str:
    lines = ["#!/bin/sh", *commands]
    lines.extend(["status=$?", 'exit "$status"', ""])
    return "\n".join(lines)


def patch_guest_traps(root: Path) -> None:
    # Change only executable ELF sections in the packaged copy. The replacement
    # is an illegal custom opcode handled by virt-guest-run through ptrace.
    for path in root.rglob("*"):
        if path.is_symlink() or not path.is_file():
            continue
        with path.open("rb") as stream:
            header = stream.read(64)
        if header[:6] != b"\x7fELF\x02\x01" or len(header) < 64:
            continue
        if struct.unpack_from("<H", header, 18)[0] != 243:
            continue
        data = bytearray(path.read_bytes())
        section_offset = struct.unpack_from("<Q", header, 40)[0]
        section_size, section_count = struct.unpack_from("<HH", header, 58)
        changed = False
        for index in range(section_count):
            section = section_offset + index * section_size
            flags, _, offset, size = struct.unpack_from("<QQQQ", data, section + 8)
            if not flags & 4:  # SHF_EXECINSTR
                continue
            cursor = offset
            while cursor + 2 <= offset + size:
                length = 2 if data[cursor] & 3 != 3 else 4
                if data[cursor:cursor + 4] in (b"\x6b\x00\x05\x00", b"\x6b\x00\x00\x00"):
                    data[cursor] = 0x0b
                    changed = True
                cursor += length
        if changed:
            path.write_bytes(data)


def install_guest_exit_adapter(root: Path, launcher: Path) -> None:
    direct_init = root / "init"
    if direct_init.is_file() and not direct_init.is_symlink():
        workload_init = root / "sbin" / "virt-workload-init"
        os.replace(direct_init, workload_init)
        commands = ["/sbin/virt-workload-init"]
    else:
        commands = workload_commands(root / "etc" / "inittab")
    command_file = root / "etc" / "virt-workload-command"
    command_file.write_text(guest_command_script(commands), encoding="utf-8")
    # nemu-exec uses waitpid's encoded status; preserve the shell exit code
    # instead so an exit status of 1 cannot be confused with marker 256.
    executor = root / "bin" / "nemu-exec"
    executor.write_text(
        '#!/bin/sh\n/bin/nemu-trap 256\n/bin/nemu-trap 257\n'
        '\"$@\"\n/bin/nemu-trap \"$?\"\n', encoding="utf-8"
    )
    executor.chmod(0o755)
    patch_guest_traps(root)
    copy_file(launcher, root / "sbin" / "virt-guest-run")
    if direct_init.is_symlink():
        direct_init.unlink()
    direct_init.write_text(
        "#!/bin/sh\n"
        "mount -t proc proc /proc\n"
        "mount -t sysfs sysfs /sys\n"
        "mount -t devtmpfs devtmpfs /dev\n"
        "exec /sbin/virt-guest-run /bin/sh /etc/virt-workload-command\n",
        encoding="utf-8",
    )
    direct_init.chmod(0o755)


def assemble_guest_rootfs(
    destination: Path, workload_rootfs: Path, buildroot_output: Path, launcher: Path
) -> None:
    target = buildroot_output / "target"
    if not target.is_dir():
        raise FileNotFoundError(target)
    shutil.copytree(target, destination, symlinks=True)
    extract_cpio(workload_rootfs, destination)
    install_guest_console(destination)
    install_guest_exit_adapter(destination, launcher)


def qemu_argv(
    guest_harts: int, guest_memory: str, baremetal: bool = False
) -> list[str]:
    argv = [
        "/usr/bin/qemu-system-riscv64",
        "-machine",
        "virt,aia=none",
        "-bios",
        "none",
        "-accel",
        "kvm",
        "-cpu",
        "host",
        "-smp",
        str(guest_harts),
        "-m",
        guest_memory,
        "-display",
        "none",
        "-monitor",
        "none",
        "-serial",
        "stdio",
        "-no-reboot",
        "-kernel",
        "/guest/Image",
    ]
    if not baremetal:
        argv.extend(
            [
                "-initrd",
                "/guest/rootfs.cpio",
                "-append",
                "console=ttyS0 earlycon=sbi panic=1",
            ]
        )
    return argv


def host_init_script(
    guest_harts: int,
    guest_memory: str,
    start_timeout: int = 120,
    baremetal: bool = False,
) -> str:
    qemu_arguments = " ".join(
        shlex.quote(arg)
        for arg in qemu_argv(guest_harts, guest_memory, baremetal)[1:]
    )
    return "\n".join(
        [
            "#!/bin/sh",
            "set -u",
            "run_dir=/run",
            "kmsg_dev=/dev/kmsg",
            "qemu_bin=/usr/bin/qemu-system-riscv64",
            "nemu_trap=/bin/nemu-trap",
            "mkdir -p \"$run_dir\"",
            "kmsg() { printf '%s\\n' \"$1\" >> \"$kmsg_dev\"; }",
            "kmsg 'VIRT_HOST: launching KVM guest'",
            "rm -f \"$run_dir/virt-qemu.pipe\" \"$run_dir/virt-qemu.log\" \"$run_dir/virt-qemu.start-timeout\" \"$run_dir/virt-qemu.started\" \"$run_dir/virt-qemu.completed\"",
            ": > \"$run_dir/virt-qemu.log\"",
            "mkfifo \"$run_dir/virt-qemu.pipe\"",
            f"start_timeout=${{VIRT_QEMU_START_TIMEOUT:-{start_timeout}}}",
            "cr=$(printf '\\r')",
            f'"$qemu_bin" {qemu_arguments} </dev/null > "$run_dir/virt-qemu.pipe" 2>&1 &',
            "qemu_pid=$!",
            "(",
            "    marker_count=0",
            "    workload_status=",
            "    while IFS= read -r line || [ -n \"$line\" ]; do",
            "        line=${line%\"$cr\"}",
            "        printf '%s\\n' \"$line\" >> \"$run_dir/virt-qemu.log\"",
            "        printf '%s\\n' \"$line\" >> \"$kmsg_dev\"",
            "        printf '%s\\n' 1 > \"$run_dir/virt-qemu.started\"",
            "        case \"$line\" in",
            "            VIRT_WORKLOAD_EXIT=[0-9]|VIRT_WORKLOAD_EXIT=[0-9][0-9]|VIRT_WORKLOAD_EXIT=[0-9][0-9][0-9])",
            "                marker_count=$((marker_count + 1))",
            "                workload_status=${line#VIRT_WORKLOAD_EXIT=}",
            "                if [ \"$marker_count\" -eq 1 ]; then",
            "                    printf '%s\\n' 1 > \"$run_dir/virt-qemu.completed\"",
            "                    kill -9 \"$qemu_pid\" 2>/dev/null || true",
            "                fi",
            "                ;;",
            "        esac",
            "    done < \"$run_dir/virt-qemu.pipe\"",
            "    result=1",
            "    if [ -s \"$run_dir/virt-qemu.start-timeout\" ]; then",
            "        kmsg \"VIRT_HOST: QEMU/KVM produced no output within ${start_timeout}s\"",
            "    elif [ \"$marker_count\" -ne 1 ]; then",
            "        kmsg \"VIRT_HOST: expected one Guest exit marker, found $marker_count\"",
            "    elif [ -z \"$workload_status\" ] || [ \"$workload_status\" -gt 255 ] 2>/dev/null; then",
            "        kmsg 'VIRT_HOST: invalid Guest exit marker'",
            "    else",
            "        result=$workload_status",
            "    fi",
            "    kmsg \"VIRT_HOST: workload exit $result\"",
            "    exec \"$nemu_trap\" \"$result\"",
            ") &",
            "reader_pid=$!",
            "(",
            "    remaining=$start_timeout",
            "    while [ \"$remaining\" -gt 0 ] && [ ! -s \"$run_dir/virt-qemu.started\" ]; do",
            "        sleep 1",
            "        if [ -s \"$run_dir/virt-qemu.completed\" ] || ! kill -0 \"$qemu_pid\" 2>/dev/null; then exit 0; fi",
            "        remaining=$((remaining - 1))",
            "    done",
            "    if [ ! -s \"$run_dir/virt-qemu.started\" ] && kill -0 \"$qemu_pid\" 2>/dev/null; then",
            "        printf '%s\\n' 1 > \"$run_dir/virt-qemu.start-timeout\"",
            "        kill \"$qemu_pid\" 2>/dev/null || true",
            "        sleep 1",
            "        kill -9 \"$qemu_pid\" 2>/dev/null || true",
            "    fi",
            ") &",
            "watchdog_pid=$!",
            "wait \"$qemu_pid\" 2>/dev/null || true",
            "kill \"$watchdog_pid\" 2>/dev/null || true",
            "wait \"$watchdog_pid\" 2>/dev/null || true",
            "wait \"$reader_pid\" 2>/dev/null",
            "rm -f \"$run_dir/virt-qemu.pipe\"",
            "while :; do sleep 1; done",
            "",
        ]
    )


def find_vmlinux(output_dir: Path) -> Path:
    matches = sorted((output_dir / "build").glob("linux-*/vmlinux"))
    if len(matches) != 1:
        raise ValueError(f"expected one vmlinux under {output_dir}, found {matches}")
    return matches[0]


def require_file(path: Path) -> None:
    if not path.is_file() or path.stat().st_size == 0:
        raise FileNotFoundError(path)


def copy_file(source: Path, destination: Path) -> None:
    require_file(source)
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary = destination.with_name(f".{destination.name}.tmp")
    shutil.copy2(source, temporary)
    os.replace(temporary, destination)


def package(args: argparse.Namespace) -> None:
    guest_harts, guest_memory = validate_resources(args.guest_harts, args.guest_memory)
    start_timeout = validate_qemu_start_timeout(args.qemu_start_timeout)
    for path in (
        args.guest_rootfs,
        args.host_rootfs,
        args.guest_image,
        args.host_image,
    ):
        require_file(path)

    output = args.out_dir
    guest_dir = output / "guest"
    host_dir = output / "host"
    guest_dir.mkdir(parents=True, exist_ok=True)
    host_dir.mkdir(parents=True, exist_ok=True)

    copy_file(args.guest_image, guest_dir / "Image")
    copy_file(find_vmlinux(args.guest_buildroot_output), guest_dir / "vmlinux")
    copy_file(args.host_image, host_dir / "Image")
    copy_file(find_vmlinux(args.host_buildroot_output), host_dir / "vmlinux")

    with tempfile.TemporaryDirectory(prefix="virt-guest-") as temp:
        guest_root = Path(temp) / "rootfs"
        assemble_guest_rootfs(
            guest_root, args.guest_rootfs, args.guest_buildroot_output, args.guest_launcher
        )
        pack_cpio(guest_root, guest_dir / "rootfs.cpio")

    with tempfile.TemporaryDirectory(prefix="virt-host-") as temp:
        host_root = Path(temp) / "rootfs"
        extract_cpio(args.host_rootfs, host_root)
        qemu = host_root / "usr" / "bin" / "qemu-system-riscv64"
        require_file(qemu)
        seed = host_root / "var" / "lib" / "seedrng" / "seed.credit"
        seed.parent.mkdir(parents=True, exist_ok=True)
        seed.write_bytes(HOST_ENTROPY_SEED)
        seed.chmod(0o400)
        guest = host_root / "guest"
        guest.mkdir(parents=True, exist_ok=True)
        copy_file(guest_dir / "Image", guest / "Image")
        copy_file(guest_dir / "rootfs.cpio", guest / "rootfs.cpio")
        init_script = host_root / "etc" / "init.d" / "S99virt-workload"
        init_script.parent.mkdir(parents=True, exist_ok=True)
        init_script.write_text(
            host_init_script(guest_harts, guest_memory, start_timeout), encoding="utf-8"
        )
        init_script.chmod(0o755)
        pack_cpio(host_root, host_dir / "rootfs.cpio")


def package_input(args: argparse.Namespace) -> None:
    kind, workload_elf, layout = classify_input(args.input_bin, args.input_elf)
    if kind == InputKind.BAREMETAL:
        if workload_elf is None:
            with tempfile.TemporaryDirectory(prefix="virt-raw-elf-") as temp:
                workload_elf = Path(temp) / "workload.elf"
                make_raw_bin_elf(args.input_bin, workload_elf)
                package_baremetal(args, workload_elf)
                copy_file(workload_elf, args.out_dir / "guest" / "workload.elf")
        else:
            package_baremetal(args, workload_elf)
            copy_file(workload_elf, args.out_dir / "guest" / "workload.elf")
        (args.out_dir / "input.json").write_text(
            json.dumps(
                {
                    "kind": kind,
                    "bin": str(args.input_bin),
                    "bin_sha256": sha256(args.input_bin),
                    "elf": str(args.out_dir / "guest" / "workload.elf"),
                    "elf_sha256": sha256(args.out_dir / "guest" / "workload.elf"),
                },
                indent=2,
                sort_keys=True,
            )
            + "\n",
            encoding="utf-8",
        )
        return
    assert layout is not None
    firmware_data = args.input_bin.read_bytes()
    with tempfile.TemporaryDirectory(prefix="virt-input-") as temp:
        temp_root = Path(temp)
        guest_image = temp_root / "Image"
        guest_rootfs = temp_root / "rootfs.cpio"
        guest_image.write_bytes(
            firmware_data[layout["image_offset"] : layout["image_offset"] + layout["image_size"]]
        )
        guest_rootfs.write_bytes(
            firmware_data[layout["initrd_offset"] : layout["initrd_offset"] + layout["initrd_size"]]
        )
        package(
            argparse.Namespace(
                guest_launcher=args.guest_launcher,
                guest_rootfs=guest_rootfs,
                host_rootfs=args.host_rootfs,
                guest_image=guest_image,
                host_image=args.host_image,
                guest_buildroot_output=args.guest_buildroot_output,
                host_buildroot_output=args.host_buildroot_output,
                out_dir=args.out_dir,
                guest_harts=args.guest_harts,
                guest_memory=args.guest_memory,
                qemu_start_timeout=args.qemu_start_timeout,
            )
        )
    if workload_elf is not None:
        copy_file(workload_elf, args.out_dir / "guest" / "workload.elf")
    (args.out_dir / "input.json").write_text(
        json.dumps(
            {
                "kind": kind,
                "bin": str(args.input_bin),
                "elf": str(workload_elf) if workload_elf else None,
                "layout": layout,
                "bin_sha256": sha256(args.input_bin),
                "elf_sha256": sha256(workload_elf) if workload_elf else None,
            },
            indent=2,
            sort_keys=True,
        )
        + "\n",
        encoding="utf-8",
    )


def package_baremetal(args: argparse.Namespace, guest_image: Path) -> None:
    guest_harts, guest_memory = validate_resources(args.guest_harts, args.guest_memory)
    start_timeout = validate_qemu_start_timeout(args.qemu_start_timeout)
    for path in (guest_image, args.host_rootfs, args.host_image):
        require_file(path)

    output = args.out_dir
    guest_dir = output / "guest"
    host_dir = output / "host"
    guest_dir.mkdir(parents=True, exist_ok=True)
    host_dir.mkdir(parents=True, exist_ok=True)
    copy_file(guest_image, guest_dir / "Image")
    copy_file(args.host_image, host_dir / "Image")
    copy_file(find_vmlinux(args.host_buildroot_output), host_dir / "vmlinux")

    with tempfile.TemporaryDirectory(prefix="virt-host-") as temp:
        host_root = Path(temp) / "rootfs"
        extract_cpio(args.host_rootfs, host_root)
        qemu = host_root / "usr" / "bin" / "qemu-system-riscv64"
        require_file(qemu)
        seed = host_root / "var" / "lib" / "seedrng" / "seed.credit"
        seed.parent.mkdir(parents=True, exist_ok=True)
        seed.write_bytes(HOST_ENTROPY_SEED)
        seed.chmod(0o400)
        guest = host_root / "guest"
        guest.mkdir(parents=True, exist_ok=True)
        copy_file(guest_dir / "Image", guest / "Image")
        init_script = host_root / "etc" / "init.d" / "S99virt-workload"
        init_script.parent.mkdir(parents=True, exist_ok=True)
        init_script.write_text(
            host_init_script(guest_harts, guest_memory, start_timeout, baremetal=True),
            encoding="utf-8",
        )
        init_script.chmod(0o755)
        pack_cpio(host_root, host_dir / "rootfs.cpio")


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def component(path: Path, relative: str) -> dict[str, str | int]:
    require_file(path)
    return {"path": relative, "bytes": path.stat().st_size, "sha256": sha256(path)}


def parse_needed(elf: Path) -> list[str]:
    output = subprocess.check_output(["readelf", "-d", str(elf)], text=True)
    return re.findall(r"Shared library: \[([^]]+)]", output)


def validate_qemu_root(root: Path) -> dict[str, Any]:
    qemu = root / "usr" / "bin" / "qemu-system-riscv64"
    require_file(qemu)
    header = subprocess.check_output(["readelf", "-h", str(qemu)], text=True)
    if "Machine:" not in header or "RISC-V" not in header:
        raise ValueError(f"Host QEMU is not a RISC-V ELF: {qemu}")
    program_headers = subprocess.check_output(["readelf", "-l", str(qemu)], text=True)
    if "Requesting program interpreter" not in program_headers:
        raise ValueError(f"Host QEMU is not dynamically linked: {qemu}")

    roots = [qemu]
    seen: set[str] = set()
    resolved: dict[str, Path] = {}
    while roots:
        current = roots.pop()
        for name in parse_needed(current):
            if name in seen:
                continue
            seen.add(name)
            candidates = [
                path
                for prefix in (root / "lib", root / "usr" / "lib")
                for path in prefix.glob(f"**/{name}")
            ]
            if not candidates:
                raise ValueError(f"missing dynamic dependency {name} for {current}")
            dependency = candidates[0]
            resolved[name] = dependency
            roots.append(dependency)
    return {
        "sha256": sha256(qemu),
        "needed": sorted(resolved),
        "library_hashes": {name: sha256(path) for name, path in sorted(resolved.items())},
    }


def directory_version(output_dir: Path, prefix: str) -> str:
    matches = sorted(path.name.removeprefix(prefix) for path in (output_dir / "build").glob(f"{prefix}*"))
    if len(matches) != 1:
        raise ValueError(f"expected one {prefix} version under {output_dir}, found {matches}")
    return matches[0]


def config_record(path: Path) -> dict[str, str]:
    require_file(path)
    return {"path": str(path.resolve()), "sha256": sha256(path)}


def source_record(path: Path, revision: str) -> dict[str, str | int]:
    if path.is_dir():
        record: dict[str, str | int] = {"path": str(path)}
    else:
        record = component(path, str(path))
    record["revision"] = revision
    return record


def buildroot_config(output_dir: Path) -> Path:
    """Resolve both Buildroot O= and the repository's in-tree output layout."""
    candidates = (output_dir / ".config", output_dir.parent / ".config")
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    raise ValueError(f"Buildroot configuration not found near {output_dir}")


def source_record_from_buildroot(output_dir: Path, revision: str) -> dict[str, str | int]:
    matches = sorted((output_dir / "build").glob("linux-*/Makefile"))
    if len(matches) != 1:
        raise ValueError(f"expected one Linux source under {output_dir}, found {matches}")
    return {"path": str(matches[0].parent), "revision": revision}


def buildroot_version(source: Path) -> str:
    makefile = (source / "Makefile").read_text(encoding="utf-8")
    match = re.search(r"^(?:export\s+)?BR2_VERSION\s*:?=\s*(.+)$", makefile, re.MULTILINE)
    return match.group(1).strip() if match else "unknown"


def write_manifest(args: argparse.Namespace) -> None:
    guest_harts, guest_memory = validate_resources(args.guest_harts, args.guest_memory)
    start_timeout = validate_qemu_start_timeout(args.qemu_start_timeout)
    output = args.out_dir
    guest = output / "guest"
    host = output / "host"
    input_metadata = output / "input.json"
    input_data = (
        json.loads(input_metadata.read_text(encoding="utf-8"))
        if input_metadata.is_file()
        else None
    )
    baremetal = input_data is not None and input_data.get("kind") == InputKind.BAREMETAL
    dtb = host / "dt" / f"{args.host_dtb}.dtb"
    firmware_name = HOST_FIRMWARE_NAMES[args.platform]
    host_kernel_config = find_vmlinux(args.host_buildroot_output).parent / ".config"
    guest_kernel_config = None
    guest_buildroot_config = None
    if not baremetal:
        guest_kernel_config = find_vmlinux(args.guest_buildroot_output).parent / ".config"
        guest_buildroot_config = buildroot_config(args.guest_buildroot_output)
    host_buildroot_config = buildroot_config(args.host_buildroot_output)
    opensbi_root = args.opensbi.parents[4]
    opensbi_config = opensbi_root / "platform" / "generic" / "configs" / "defconfig"

    with tempfile.TemporaryDirectory(prefix="virt-manifest-") as temp:
        host_root = Path(temp) / "rootfs"
        extract_cpio(host / "rootfs.cpio", host_root)
        qemu = validate_qemu_root(host_root)

    qemu_version = directory_version(args.host_buildroot_output, "qemu-")

    argv = qemu_argv(guest_harts, guest_memory, baremetal)
    guest_data: dict[str, Any] = {
        "harts": guest_harts,
        "memory": guest_memory,
        "Image": component(guest / "Image", "guest/Image"),
    }
    if baremetal:
        guest_data["kind"] = InputKind.BAREMETAL
        guest_data["workload_elf"] = component(guest / "workload.elf", "guest/workload.elf")
    else:
        assert guest_kernel_config is not None and guest_buildroot_config is not None
        guest_data.update(
            {
                "vmlinux": component(guest / "vmlinux", "guest/vmlinux"),
                "rootfs": component(guest / "rootfs.cpio", "guest/rootfs.cpio"),
                "buildroot_config": config_record(guest_buildroot_config),
                "kernel_config": config_record(guest_kernel_config),
            }
        )
    data = {
        "schema_version": 2,
        "workload": args.workload_name,
        "platform": args.platform,
        "guest": guest_data,
        "host": {
            "dtb_name": args.host_dtb,
            "minimum_memory_bytes": int(args.host_min_memory_bytes),
            "Image": component(host / "Image", "host/Image"),
            "vmlinux": component(host / "vmlinux", "host/vmlinux"),
            "rootfs": component(host / "rootfs.cpio", "host/rootfs.cpio"),
            "firmware": component(
                host / firmware_name, f"host/{firmware_name}"
            ),
            "dtb": component(dtb, f"host/dt/{args.host_dtb}.dtb"),
            "gcpt": component(args.gcpt, str(args.gcpt.resolve())),
            "opensbi": component(args.opensbi, str(args.opensbi.resolve())),
            "opensbi_config": config_record(opensbi_config),
            "defconfig": config_record(args.host_defconfig),
            "linux_config": config_record(args.host_linux_config),
            "buildroot_config": config_record(host_buildroot_config),
            "kernel_config": config_record(host_kernel_config),
            "linux_source": source_record_from_buildroot(
                args.host_buildroot_output, args.host_linux_revision
            ),
            "opensbi_source": source_record(
                args.opensbi_source, args.opensbi_revision
            ),
        },
        "qemu": {
            "binary": "/usr/bin/qemu-system-riscv64",
            "version": qemu_version,
            "dtb_mode": "qemu-generated",
            "argv": argv,
            "startup_timeout_seconds": start_timeout,
            **qemu,
        },
        "buildroot": {
            "version": buildroot_version(args.buildroot_source),
            "source": str(args.buildroot_source),
        },
    }
    workload_elf = guest / "workload.elf"
    if workload_elf.is_file():
        data["guest"]["workload_elf"] = component(workload_elf, "guest/workload.elf")
    input_metadata = output / "input.json"
    if input_metadata.is_file():
        data["input"] = json.loads(input_metadata.read_text(encoding="utf-8"))
    if args.platform == "qemu":
        data["outer_qemu"] = {
            "harts": 1,
            "memory": "16G",
            "firmware": component(
                host / firmware_name, f"host/{firmware_name}"
            ),
            "dtb_name": args.host_dtb,
            "dtb": component(dtb, f"host/dt/{args.host_dtb}.dtb"),
            "argv": [
                "env",
                "HARTS=1",
                "QEMU_MEMORY=16G",
                "bash",
                str(Path(__file__).with_name("run-qemu.sh").resolve()),
                f"host/{firmware_name}",
            ],
        }
    manifest = output / "manifest.json"
    temporary = manifest.with_name(".manifest.json.tmp")
    temporary.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(temporary, manifest)


def add_resource_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--guest-harts", default="1")
    parser.add_argument("--guest-memory", default="8G")
    parser.add_argument("--qemu-start-timeout", default="120")


def add_package_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--guest-launcher", type=Path, required=True)
    parser.add_argument("--host-rootfs", type=Path, required=True)
    parser.add_argument("--host-image", type=Path, required=True)
    parser.add_argument("--guest-buildroot-output", type=Path, required=True)
    parser.add_argument("--host-buildroot-output", type=Path, required=True)
    parser.add_argument("--out-dir", type=Path, required=True)
    add_resource_args(parser)


def main() -> int:
    parser = argparse.ArgumentParser()
    subparsers = parser.add_subparsers(dest="action", required=True)

    input_parser = subparsers.add_parser("input-package")
    input_parser.add_argument("--input-bin", type=Path, required=True)
    input_parser.add_argument("--input-elf", type=Path)
    add_package_args(input_parser)

    manifest_parser = subparsers.add_parser("manifest")
    manifest_parser.add_argument("--out-dir", type=Path, required=True)
    manifest_parser.add_argument("--workload-name", required=True)
    manifest_parser.add_argument("--platform", choices=("nemu", "qemu"), required=True)
    manifest_parser.add_argument("--host-dtb", required=True)
    manifest_parser.add_argument("--host-min-memory-bytes", required=True)
    manifest_parser.add_argument("--gcpt", type=Path, required=True)
    manifest_parser.add_argument("--opensbi", type=Path, required=True)
    manifest_parser.add_argument("--host-linux-revision", required=True)
    manifest_parser.add_argument("--opensbi-source", type=Path, required=True)
    manifest_parser.add_argument("--opensbi-revision", required=True)
    manifest_parser.add_argument("--host-defconfig", type=Path, required=True)
    manifest_parser.add_argument("--host-linux-config", type=Path, required=True)
    manifest_parser.add_argument("--guest-buildroot-output", type=Path, required=True)
    manifest_parser.add_argument("--host-buildroot-output", type=Path, required=True)
    manifest_parser.add_argument("--buildroot-source", type=Path, required=True)
    add_resource_args(manifest_parser)

    args = parser.parse_args()
    try:
        if args.action == "input-package":
            package_input(args)
        else:
            write_manifest(args)
    except (FileNotFoundError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"error: {exc}", file=os.sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
