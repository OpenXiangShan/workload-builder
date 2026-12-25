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
import sys
import tempfile
from pathlib import Path
from typing import Any


MEMORY_RE = re.compile(r"[1-9][0-9]*[KMGTkmgt]")
POS_INT_RE = re.compile(r"[1-9][0-9]*")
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
    strings_size = read_be32(data, offset + 32)
    struct_size = read_be32(data, offset + 36)
    if version < 16 or totalsize < 40 or offset + totalsize > len(data):
        return None
    strings_start = offset + strings_offset
    strings_end = strings_start + strings_size
    struct_start = offset + struct_offset
    struct_end = struct_start + struct_size
    if (
        strings_start < offset
        or strings_end > offset + totalsize
        or struct_start < offset
        or struct_end > offset + totalsize
    ):
        return None
    strings = data[strings_start:strings_end]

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


def find_linux_layout(data: bytes) -> dict[str, int] | None:
    images: list[tuple[int, int]] = []
    cursor = 0
    while True:
        marker = data.find(RISCV_IMAGE_MAGIC, cursor)
        if marker < 0:
            break
        image_offset = marker - 56
        if image_offset >= 0 and image_offset + 64 <= len(data):
            image_size = int.from_bytes(
                data[image_offset + 16 : image_offset + 24], "little"
            )
            if image_size > 0 and image_offset + image_size <= len(data):
                images.append((image_offset, image_size))
        cursor = marker + 4

    candidates: list[dict[str, int]] = []
    fdt_marker = FDT_MAGIC.to_bytes(4, "big")
    offset = data.find(fdt_marker)
    while offset >= 0:
        fdt = parse_fdt(data, offset)
        if fdt is not None:
            initrd_start = fdt["initrd_start"] - fdt["memory_base"]
            initrd_end = fdt["initrd_end"] - fdt["memory_base"]
            if 0 <= initrd_start < initrd_end <= len(data):
                for image_offset, image_size in images:
                    if image_offset + image_size <= initrd_start:
                        candidates.append(
                            {
                                **fdt,
                                "image_offset": image_offset,
                                "image_size": image_size,
                                "initrd_offset": initrd_start,
                                "initrd_size": initrd_end - initrd_start,
                            }
                        )
        offset = data.find(fdt_marker, offset + 4)
    return candidates[0] if len(candidates) == 1 else None


def resolve_input_elf(bin_path: Path, explicit: Path | None = None) -> Path | None:
    case = bin_path.name
    for suffix in (".fw_payload.qemu.bin", ".fw_payload.bin", ".bin"):
        if case.endswith(suffix):
            case = case[: -len(suffix)]
            break
    if case in {"fw_payload", "fw_payload.qemu"}:
        case = bin_path.parent.name
    candidates = (
        [explicit]
        if explicit is not None
        else [
            bin_path.parent / "elf" / f"{case}.elf",
            bin_path.parent.parent / "elf" / f"{case}.elf",
        ]
    )
    elf = next(
        (c for c in candidates if c.is_file() and c.stat().st_size > 0), None
    )
    if elf is None:
        return None
    header = subprocess.check_output(["readelf", "-h", str(elf)], text=True)
    if "Machine:" not in header or "RISC-V" not in header:
        raise ValueError(f"input ELF is not RISC-V: {elf}")
    return elf


def classify_input(
    bin_path: Path, data: bytes, elf: Path | None = None
) -> tuple[str, Path | None, dict[str, int] | None]:
    layout = find_linux_layout(data)
    if layout is not None:
        return "linux", resolve_input_elf(bin_path, elf), layout
    if data.find(RISCV_IMAGE_MAGIC) >= 0:
        raise ValueError(
            f"Linux Image marker found but no unique DTB/initrd layout was found: {bin_path}"
        )
    if bin_path.suffix == ".bin":
        return "baremetal", resolve_input_elf(bin_path, elf), None
    raise ValueError(
        f"input is neither a recognized Linux firmware nor a bare-metal .bin: {bin_path}"
    )


def make_raw_bin_elf(binary: Path, destination: Path) -> None:
    data_size = binary.stat().st_size
    file_offset = 0x1000
    ident = b"\x7fELF" + bytes((2, 1, 1, 0)) + bytes(8)
    elf_header = struct.pack(
        "<16sHHIQQQIHHHHHH",
        ident, 2, 0xF3, 1, 0x80000000, 64, 0, 0, 64, 56, 1, 0, 0, 0,
    )
    program_header = struct.pack(
        "<IIQQQQQQ",
        1, 7, file_offset, 0x80000000, 0x80000000, data_size, data_size, 0x1000,
    )
    with destination.open("wb") as output, binary.open("rb") as source:
        output.write(elf_header)
        output.write(program_header)
        output.write(bytes(file_offset - output.tell()))
        shutil.copyfileobj(source, output)


def extract_cpio(archive: Path, destination: Path) -> None:
    destination.mkdir(parents=True, exist_ok=True)
    with archive.open("rb") as source:
        subprocess.run(
            ["cpio", "-idmu", "--no-absolute-filenames"],
            cwd=destination,
            stdin=source,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            check=True,
        )


def pack_cpio(source: Path, archive: Path) -> None:
    archive.parent.mkdir(parents=True, exist_ok=True)
    temporary = archive.with_name(f".{archive.name}.tmp")
    with temporary.open("wb") as output:
        subprocess.run(
            ["sh", "-c", "find . -print0 | cpio --null -o -H newc --owner=0:0"],
            cwd=source,
            stdout=output,
            stderr=subprocess.PIPE,
            check=True,
        )
    os.replace(temporary, archive)


def validate_resources(
    guest_harts: str | int, guest_memory: str, timeout: str | int
) -> tuple[int, str, int]:
    harts = str(guest_harts)
    if not POS_INT_RE.fullmatch(harts):
        raise ValueError("VIRT_GUEST_HARTS must be a positive integer")
    if not MEMORY_RE.fullmatch(guest_memory):
        raise ValueError(
            "VIRT_GUEST_MEMORY must be a positive size such as 512M, 8G, or 1T"
        )
    timeout_str = str(timeout)
    if not POS_INT_RE.fullmatch(timeout_str):
        raise ValueError(
            "VIRT_QEMU_START_TIMEOUT must be a positive integer number of seconds"
        )
    return int(harts), guest_memory.upper(), int(timeout_str)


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


def patch_guest_traps(root: Path) -> None:
    # Patch executable ELF sections in the packaged copy so NEMU traps raise
    # SIGILL and are handled by virt-guest-run through ptrace.
    for path in root.rglob("*"):
        if path.is_symlink() or not path.is_file():
            continue
        with path.open("rb") as stream:
            header = stream.read(64)
        if len(header) < 64 or header[:6] != b"\x7fELF\x02\x01":
            continue
        if struct.unpack_from("<H", header, 18)[0] != 243:
            continue
        raw = path.read_bytes()
        if b"\x6b\x00\x05\x00" not in raw and b"\x6b\x00\x00\x00" not in raw:
            continue
        data = bytearray(raw)
        section_offset = struct.unpack_from("<Q", header, 40)[0]
        section_size, section_count = struct.unpack_from("<HH", header, 58)
        if not section_count or section_size < 40:
            continue
        changed = False
        for index in range(section_count):
            section = section_offset + index * section_size
            if section + 40 > len(data):
                break
            flags, _, offset, size = struct.unpack_from("<QQQQ", data, section + 8)
            if not (flags & 4) or offset + size > len(data):  # SHF_EXECINSTR
                continue
            cursor = offset
            end = offset + size
            while cursor + 2 <= end:
                length = 2 if data[cursor] & 3 != 3 else 4
                if data[cursor : cursor + 4] in (
                    b"\x6b\x00\x05\x00",
                    b"\x6b\x00\x00\x00",
                ):
                    data[cursor] = 0x0B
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
    command_file.write_text(
        "\n".join(["#!/bin/sh", *commands, "status=$?", 'exit "$status"', ""]),
        encoding="utf-8",
    )
    # nemu-exec uses waitpid's encoded status; preserve the shell exit code so
    # an exit status of 1 cannot be confused with profiling marker 256.
    executor = root / "bin" / "nemu-exec"
    executor.write_text(
        '#!/bin/sh\n/bin/nemu-trap 256\n/bin/nemu-trap 257\n'
        '"$@"\n/bin/nemu-trap "$?"\n',
        encoding="utf-8",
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
        "mount -t devtmpfs devtmpfs /dev 2>/dev/null || true\n"
        "exec /sbin/virt-guest-run /bin/sh /etc/virt-workload-command\n",
        encoding="utf-8",
    )
    direct_init.chmod(0o755)


def qemu_argv(
    guest_harts: int, guest_memory: str, baremetal: bool = False
) -> list[str]:
    argv = [
        "/usr/bin/qemu-system-riscv64",
        "-machine", "virt,aia=none",
        "-bios", "none",
        "-accel", "kvm",
        "-cpu", "host",
        "-smp", str(guest_harts),
        "-m", guest_memory,
        "-display", "none",
        "-monitor", "none",
        "-serial", "stdio",
        "-no-reboot",
        "-kernel", "/guest/Image",
    ]
    if not baremetal:
        argv.extend(
            [
                "-initrd", "/guest/rootfs.cpio",
                "-append", "console=ttyS0 earlycon=sbi panic=1",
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
            'mkdir -p "$run_dir"',
            'kmsg() { printf '"'"'%s\n'"'"' "$1" >> "$kmsg_dev"; }',
            "kmsg 'VIRT_HOST: launching KVM guest'",
            'rm -f "$run_dir/virt-qemu.pipe" "$run_dir/virt-qemu.start-timeout" "$run_dir/virt-qemu.started" "$run_dir/virt-qemu.completed"',
            'mkfifo "$run_dir/virt-qemu.pipe"',
            f"start_timeout=${{VIRT_QEMU_START_TIMEOUT:-{start_timeout}}}",
            "cr=$(printf '\r')",
            f'"$qemu_bin" {qemu_arguments} </dev/null > "$run_dir/virt-qemu.pipe" 2>&1 &',
            "qemu_pid=$!",
            "(",
            "    started=0",
            "    marker_count=0",
            "    workload_status=",
            '    while IFS= read -r line || [ -n "$line" ]; do',
            '        line=${line%"$cr"}',
            '        printf '"'"'%s\n'"'"' "$line" >> "$kmsg_dev"',
            '        if [ "$started" -eq 0 ]; then',
            "            started=1",
            '            printf '"'"'1\n'"'"' > "$run_dir/virt-qemu.started"',
            "        fi",
            '        case "$line" in',
            "            VIRT_WORKLOAD_EXIT=[0-9]|VIRT_WORKLOAD_EXIT=[0-9][0-9]|VIRT_WORKLOAD_EXIT=[0-9][0-9][0-9])",
            "                marker_count=$((marker_count + 1))",
            "                workload_status=${line#VIRT_WORKLOAD_EXIT=}",
            '                if [ "$marker_count" -eq 1 ]; then',
            '                    printf '"'"'1\n'"'"' > "$run_dir/virt-qemu.completed"',
            '                    kill -9 "$qemu_pid" 2>/dev/null || true',
            "                fi",
            "                ;;",
            "        esac",
            '    done < "$run_dir/virt-qemu.pipe"',
            "    result=1",
            '    if [ -s "$run_dir/virt-qemu.start-timeout" ]; then',
            '        kmsg "VIRT_HOST: QEMU/KVM produced no output within ${start_timeout}s"',
            '    elif [ "$marker_count" -ne 1 ]; then',
            '        kmsg "VIRT_HOST: expected one Guest exit marker, found $marker_count"',
            '    elif [ -z "$workload_status" ] || [ "$workload_status" -gt 255 ] 2>/dev/null; then',
            "        kmsg 'VIRT_HOST: invalid Guest exit marker'",
            "    else",
            "        result=$workload_status",
            "    fi",
            '    kmsg "VIRT_HOST: workload exit $result"',
            '    exec "$nemu_trap" "$result"',
            ") &",
            "reader_pid=$!",
            "(",
            "    remaining=$start_timeout",
            '    while [ "$remaining" -gt 0 ] && [ ! -s "$run_dir/virt-qemu.started" ]; do',
            "        sleep 1",
            '        if [ -s "$run_dir/virt-qemu.completed" ] || ! kill -0 "$qemu_pid" 2>/dev/null; then exit 0; fi',
            "        remaining=$((remaining - 1))",
            "    done",
            '    if [ ! -s "$run_dir/virt-qemu.started" ] && kill -0 "$qemu_pid" 2>/dev/null; then',
            '        printf '"'"'1\n'"'"' > "$run_dir/virt-qemu.start-timeout"',
            '        kill "$qemu_pid" 2>/dev/null || true',
            "        sleep 1",
            '        kill -9 "$qemu_pid" 2>/dev/null || true',
            "    fi",
            ") &",
            "watchdog_pid=$!",
            'wait "$qemu_pid" 2>/dev/null || true',
            'kill "$watchdog_pid" 2>/dev/null || true',
            'wait "$watchdog_pid" 2>/dev/null || true',
            'wait "$reader_pid" 2>/dev/null',
            'rm -f "$run_dir/virt-qemu.pipe"',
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


def build_host_rootfs(
    host_rootfs: Path,
    guest_dir: Path,
    host_dir: Path,
    guest_harts: int,
    guest_memory: str,
    start_timeout: int,
    baremetal: bool,
) -> None:
    with tempfile.TemporaryDirectory(prefix="virt-host-") as temp:
        host_root = Path(temp) / "rootfs"
        extract_cpio(host_rootfs, host_root)
        require_file(host_root / "usr" / "bin" / "qemu-system-riscv64")
        seed = host_root / "var" / "lib" / "seedrng" / "seed.credit"
        seed.parent.mkdir(parents=True, exist_ok=True)
        seed.write_bytes(HOST_ENTROPY_SEED)
        seed.chmod(0o400)
        guest = host_root / "guest"
        guest.mkdir(parents=True, exist_ok=True)
        copy_file(guest_dir / "Image", guest / "Image")
        if not baremetal:
            copy_file(guest_dir / "rootfs.cpio", guest / "rootfs.cpio")
        init_script = host_root / "etc" / "init.d" / "S99virt-workload"
        init_script.parent.mkdir(parents=True, exist_ok=True)
        init_script.write_text(
            host_init_script(guest_harts, guest_memory, start_timeout, baremetal),
            encoding="utf-8",
        )
        init_script.chmod(0o755)
        pack_cpio(host_root, host_dir / "rootfs.cpio")


def package_input(args: argparse.Namespace) -> None:
    guest_harts, guest_memory, start_timeout = validate_resources(
        args.guest_harts, args.guest_memory, args.qemu_start_timeout
    )
    require_file(args.input_bin)
    require_file(args.host_rootfs)
    require_file(args.host_image)
    firmware_data = args.input_bin.read_bytes()
    kind, workload_elf, layout = classify_input(
        args.input_bin, firmware_data, args.input_elf
    )

    output = args.out_dir
    guest_dir = output / "guest"
    host_dir = output / "host"
    guest_dir.mkdir(parents=True, exist_ok=True)
    host_dir.mkdir(parents=True, exist_ok=True)
    copy_file(args.host_image, host_dir / "Image")
    copy_file(find_vmlinux(args.host_buildroot_output), host_dir / "vmlinux")

    if kind == "baremetal":
        if workload_elf is None:
            with tempfile.TemporaryDirectory(prefix="virt-raw-elf-") as temp:
                generated = Path(temp) / "workload.elf"
                make_raw_bin_elf(args.input_bin, generated)
                copy_file(generated, guest_dir / "Image")
                copy_file(generated, guest_dir / "workload.elf")
        else:
            copy_file(workload_elf, guest_dir / "Image")
            copy_file(workload_elf, guest_dir / "workload.elf")
        build_host_rootfs(
            args.host_rootfs, guest_dir, host_dir,
            guest_harts, guest_memory, start_timeout, baremetal=True,
        )
        input_record: dict[str, Any] = {
            "kind": kind,
            "bin": str(args.input_bin),
            "bin_sha256": hashlib.sha256(firmware_data).hexdigest(),
            "elf": str(guest_dir / "workload.elf"),
            "elf_sha256": sha256(guest_dir / "workload.elf"),
        }
    else:
        assert layout is not None
        target = args.guest_buildroot_output / "target"
        if not target.is_dir():
            raise FileNotFoundError(target)
        copy_file(find_vmlinux(args.guest_buildroot_output), guest_dir / "vmlinux")
        with tempfile.TemporaryDirectory(prefix="virt-input-") as temp:
            temp_root = Path(temp)
            guest_image = temp_root / "Image"
            guest_rootfs_cpio = temp_root / "rootfs.cpio"
            guest_image.write_bytes(
                firmware_data[
                    layout["image_offset"] : layout["image_offset"] + layout["image_size"]
                ]
            )
            guest_rootfs_cpio.write_bytes(
                firmware_data[
                    layout["initrd_offset"] : layout["initrd_offset"] + layout["initrd_size"]
                ]
            )
            copy_file(guest_image, guest_dir / "Image")
            guest_root = temp_root / "guest-rootfs"
            shutil.copytree(target, guest_root, symlinks=True)
            extract_cpio(guest_rootfs_cpio, guest_root)
            install_guest_console(guest_root)
            install_guest_exit_adapter(guest_root, args.guest_launcher)
            pack_cpio(guest_root, guest_dir / "rootfs.cpio")
        build_host_rootfs(
            args.host_rootfs, guest_dir, host_dir,
            guest_harts, guest_memory, start_timeout, baremetal=False,
        )
        if workload_elf is not None:
            copy_file(workload_elf, guest_dir / "workload.elf")
        input_record = {
            "kind": kind,
            "bin": str(args.input_bin),
            "bin_sha256": hashlib.sha256(firmware_data).hexdigest(),
            "elf": str(workload_elf) if workload_elf else None,
            "elf_sha256": sha256(workload_elf) if workload_elf else None,
            "layout": layout,
        }

    (output / "input.json").write_text(
        json.dumps(input_record, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def component(path: Path, relative: str) -> dict[str, str | int]:
    require_file(path)
    return {"path": relative, "bytes": path.stat().st_size, "sha256": sha256(path)}


def write_manifest(args: argparse.Namespace) -> None:
    guest_harts, guest_memory, start_timeout = validate_resources(
        args.guest_harts, args.guest_memory, args.qemu_start_timeout
    )
    output = args.out_dir
    guest = output / "guest"
    host = output / "host"
    input_metadata = output / "input.json"
    input_data = (
        json.loads(input_metadata.read_text(encoding="utf-8"))
        if input_metadata.is_file()
        else None
    )
    baremetal = input_data is not None and input_data.get("kind") == "baremetal"
    dtb = host / "dt" / f"{args.host_dtb}.dtb"
    firmware_name = HOST_FIRMWARE_NAMES[args.platform]
    host_kernel_config = find_vmlinux(args.host_buildroot_output).parent / ".config"
    require_file(host_kernel_config)
    opensbi_config = args.opensbi.parents[4] / "platform" / "generic" / "configs" / "defconfig"
    require_file(opensbi_config)

    guest_data: dict[str, Any] = {
        "harts": guest_harts,
        "memory": guest_memory,
        "Image": component(guest / "Image", "guest/Image"),
    }
    if baremetal:
        guest_data["kind"] = "baremetal"
    else:
        guest_data["vmlinux"] = component(guest / "vmlinux", "guest/vmlinux")
        guest_data["rootfs"] = component(guest / "rootfs.cpio", "guest/rootfs.cpio")
    workload_elf = guest / "workload.elf"
    if workload_elf.is_file():
        guest_data["workload_elf"] = component(workload_elf, "guest/workload.elf")

    data: dict[str, Any] = {
        "schema_version": 2,
        "workload": args.workload_name,
        "platform": args.platform,
        "guest": guest_data,
        "host": {
            "dtb_name": args.host_dtb,
            "Image": component(host / "Image", "host/Image"),
            "vmlinux": component(host / "vmlinux", "host/vmlinux"),
            "rootfs": component(host / "rootfs.cpio", "host/rootfs.cpio"),
            "firmware": component(host / firmware_name, f"host/{firmware_name}"),
            "dtb": component(dtb, f"host/dt/{args.host_dtb}.dtb"),
            "gcpt": component(args.gcpt, str(args.gcpt.resolve())),
            "opensbi": component(args.opensbi, str(args.opensbi.resolve())),
            "opensbi_config": {"path": str(opensbi_config.resolve())},
            "kernel_config": {"path": str(host_kernel_config.resolve())},
        },
        "qemu": {
            "binary": "/usr/bin/qemu-system-riscv64",
            "argv": qemu_argv(guest_harts, guest_memory, baremetal),
            "startup_timeout_seconds": start_timeout,
        },
    }
    if input_data is not None:
        data["input"] = input_data

    manifest = output / "manifest.json"
    temporary = manifest.with_name(".manifest.json.tmp")
    temporary.write_text(
        json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    os.replace(temporary, manifest)


def add_resource_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--guest-harts", default="1")
    parser.add_argument("--guest-memory", default="8G")
    parser.add_argument("--qemu-start-timeout", default="120")


def main() -> int:
    parser = argparse.ArgumentParser()
    subparsers = parser.add_subparsers(dest="action", required=True)

    input_parser = subparsers.add_parser("input-package")
    input_parser.add_argument("--input-bin", type=Path, required=True)
    input_parser.add_argument("--input-elf", type=Path)
    input_parser.add_argument("--guest-launcher", type=Path, required=True)
    input_parser.add_argument("--host-rootfs", type=Path, required=True)
    input_parser.add_argument("--host-image", type=Path, required=True)
    input_parser.add_argument("--guest-buildroot-output", type=Path, required=True)
    input_parser.add_argument("--host-buildroot-output", type=Path, required=True)
    input_parser.add_argument("--out-dir", type=Path, required=True)
    add_resource_args(input_parser)

    manifest_parser = subparsers.add_parser("manifest")
    manifest_parser.add_argument("--out-dir", type=Path, required=True)
    manifest_parser.add_argument("--workload-name", required=True)
    manifest_parser.add_argument("--platform", choices=("nemu", "qemu"), required=True)
    manifest_parser.add_argument("--host-dtb", required=True)
    manifest_parser.add_argument("--gcpt", type=Path, required=True)
    manifest_parser.add_argument("--opensbi", type=Path, required=True)
    manifest_parser.add_argument("--host-buildroot-output", type=Path, required=True)
    add_resource_args(manifest_parser)

    args = parser.parse_args()
    try:
        if args.action == "input-package":
            package_input(args)
        else:
            write_manifest(args)
    except (FileNotFoundError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
