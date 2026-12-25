# NEMU/QEMU Workload Builder

This repository serves as an automated build system to build workloads for
NEMU and the QEMU NEMU machine. It supports two types of workloads:

1. **Linux workloads**: Traditional Linux-based workloads that run on top of the Linux kernel with initramfs
2. **AM workloads**: Bare-metal applications that run directly on the Abstract Machine (AM) abstraction layer

## Get Started

Simply run `make` under the repository. The Linux kernel, the workloads and the loadable images will be built automatically. The resulting files will end up in the `build` directory:

For Linux workloads:

- `build/linux-workloads/workload_name/fw_payload.bin` (NEMU) or `fw_payload.qemu.bin` (QEMU): The all-in-one image that can be directly loaded by the selected machine.
- `build/linux-workloads/workload_name/rootfs.cpio`: The initramfs overlay of the workload.
- `build/linux-workloads/workload_name/dt/`: The selected device tree source and binary.

For AM workloads:

- `build/am-workloads/workload_name/package/`: Directory containing the compiled binaries.

You can also build a single workload with:

- `make linux/workload_name` for a Linux workload.
- `make am/workload_name` for an AM workload.

Package an existing Linux firmware as a nested KVM Guest with the independent
`virt` target. Build the regular workload first, then supply its firmware:

```shell
make linux/hello
make virt bin=build/linux-workloads/hello/fw_payload.bin
make virt bin=build/images/spec2006/bin
```

A directory processes each direct child `*.bin` separately. For Linux inputs,
the packager extracts the kernel and workload overlay using the embedded FDT.
It uses the local Buildroot target as the base Guest filesystem, so build the
input and virtual package with the same Buildroot configuration. An optional
matching workload ELF is copied for debugging; `elf=path/to/workload.elf`
selects it explicitly.

The Guest's packaged ELF copies replace NEMU trap instructions with an illegal
custom opcode. A small `ptrace` launcher handles these instructions across
forks, forwards profiling markers 256/257, and reports the terminal status
through serial as `VIRT_WORKLOAD_EXIT=<status>`. The Host runs RISC-V QEMU with
KVM, consumes that marker, and calls `nemu-trap` with the workload status. The
input files and existing workload sources stay unchanged. The Host uses the
Buildroot QEMU version and requires the outer simulator to support the RISC-V
hypervisor extension. The launcher introduces overhead at process creation
and marker handling; account for this when interpreting measurements. The Host
has one hart; multiple Guest vCPUs do not preserve per-hart profiling markers.

Run the QEMU Host with the existing runner and matching memory size:

```shell
make virt bin=build/linux-workloads/hello/fw_payload.bin PLATFORM=qemu
QEMU_BIN=path/to/qemu-system-riscv64 QEMU_MEMORY=16G \
  bash scripts/run-qemu.sh build/virt/hello/host/fw_payload.qemu.bin
```

Outputs are written to `build/virt/<case>/`: `guest/` holds the adapted Guest,
`host/` holds the Host firmware and components, and `manifest.json` describes
them. Inputs with the same case name share an output directory.
`PLATFORM=nemu` selects `xiangshan-fpga-noAIA-mem16g-novec` for the Host;
`PLATFORM=qemu` selects `xiangshan-qemu-nemu-mem16g`. Override the DTB with
`VIRT_HOST_DTB`; Guest resources default to `VIRT_GUEST_HARTS=1` and
`VIRT_GUEST_MEMORY=8G`. A Guest that produces no serial output within
`VIRT_QEMU_START_TIMEOUT=120` seconds fails the run.

A bare-metal `.bin` must already target QEMU `virt` and print its own
`VIRT_WORKLOAD_EXIT=<0..255>` line. It is loaded at `0x80000000`, using a
matching ELF if available, and receives no Linux exit adaptation.

To combine a regular image export with the matching virtual packages:

```shell
make virt-images IMAGE_DIR=build/images/spec2006 VIRT_DIR=build/virt \
  VIRT_IMAGE_DIR=build/images/spec2006-virt
```

The output directory must not exist. The merger copies the original export,
replaces matching cases with Host artifacts, and retains workload debug files.
It writes manifests under `manifest/` and leaves both sources unchanged.

Single-core workloads default to NEMU. QEMU support covers CoreMark, SPEC
CPU2006, and SPEC CPU2017, which can be assembled with `PLATFORM=qemu`:

```shell
make linux/coremark PLATFORM=qemu -jN
make linux/spec2006 PLATFORM=qemu BENCH=astar INPUT=biglakes \
  SPEC2006_ISO=/path/to/cpu2006.iso -jN
```

QEMU firmware is written beside the NEMU image as `fw_payload.qemu.bin`, so
switching platforms does not overwrite `fw_payload.bin` or rebuild the shared
benchmark/rootfs unnecessarily. Run the completed workload with:

```shell
QEMU_BIN=/path/to/qemu-system-riscv64 \
  bash scripts/run-qemu.sh \
  build/linux-workloads/coremark/fw_payload.qemu.bin
QEMU_BIN=/path/to/qemu-system-riscv64 \
  bash scripts/run-qemu.sh \
  build/linux-workloads/spec2006/astar_biglakes/fw_payload.qemu.bin
```

Building does not require a QEMU installation. The verified baseline is
OpenXiangShan/qemu commit `d6ef1ba720` from `fix/nemu-uart16550`; the runner
requires `QEMU_BIN` and checks for the equivalent `nemu` machine device contract
before booting. It uses TCG and treats only `Hit GOOD TRAP` as success. It
defaults to 2 GiB of RAM; set `QEMU_MEMORY` to match the selected multi-hart DTS
when needed.

CoreMark, SPEC CPU2006, and SPEC CPU2017 also support multi-hart QEMU rootfs images:

```shell
make linux/coremark MULTIHART=1 HARTS=2 \
  DEFAULT_DTB=xiangshan-fpga-noAIA-2hart-mem8g-novec -jN

make linux/spec2006 BENCH=astar INPUT=biglakes \
  SPEC2006_ISO=/path/to/cpu2006.iso \
  MULTIHART=1 HARTS=2 \
  DEFAULT_DTB=xiangshan-fpga-noAIA-2hart-mem8g-novec -jN
```

`MULTIHART=1` automatically selects `PLATFORM=qemu`; explicitly combining it
with `PLATFORM=nemu` is rejected. It creates per-hart workload directories,
uses `/bin/nemu-trap` to send codes 256 and 257 before each benchmark copy and
code 258 after it returns, and requires `DEFAULT_DTB` to be set to the complete
DTS basename. Recognized basenames are generated into `build/generated-dts`;
an unsupported basename can be supplied explicitly as `dts/<name>.dts.in`.
The build still fails rather than guessing an omitted hart or memory profile.
Other Linux workload targets remain NEMU-only.

SPECjbb2015 can be built from locally supplied licensed media and an RV64 JDK:

```sh
make linux/specjbb2015 \
  SPECJBB_INPUT=/path/to/SPECjbb2015-1.03.iso \
  SPECJBB_RV_JDK_INPUT=/path/to/jdk25 \
  MULTIHART=1 HARTS=2 \
  DEFAULT_DTB=xiangshan-fpga-noAIA-2hart-mem8g-novec -jN
```

The workload uses one multithreaded JVM across all guest harts. See
`workloads/linux/specjbb2015/README.md` for heap and mode options. The ISO and
JDK are local inputs and are not redistributed by this repository.

SPECjbb2015 can be built from locally supplied licensed media and an RV64 JDK:

```sh
make linux/specjbb2015 \
  SPECJBB_INPUT=/path/to/SPECjbb2015-1.03.iso \
  SPECJBB_RV_JDK_INPUT=/path/to/jdk25 \
  MULTIHART=1 HARTS=2 \
  DEFAULT_DTB=xiangshan-fpga-noAIA-2hart-mem8g-novec -jN
```

The workload uses one multithreaded JVM across all guest harts. See
`workloads/linux/specjbb2015/README.md` for heap and mode options. The ISO and
JDK are local inputs and are not redistributed by this repository.

Single-core firmware uses LibCheckpointAlpha. Multi-core firmware uses
LibCheckpoint to restore QEMU multi-hart checkpoints. Set `HARTS` to match
the checkpoint and the selected device-tree template; supported multi-hart
counts are 2 through 128. All multi-hart images reserve the 131 MiB checkpoint
window `[0x80300000, 0x88600000)` and load Linux at `0x88600000`. Multi-hart
builds default `GCPT_SERIAL_PORT` to the QEMU 16550A TX register at
`0x310b0000`; the build passes it to LibCheckpoint as `CONFIG_SERIAL_PORT`.

DaCapo, Renaissance and MySQL BenchBase share one process tree across harts;
Fleetbench, Verilator and DPDK run one CPU-pinned task per hart. Their
`multihart.conf` selects `MULTIHART_MODE=shared|parallel`, optional
`MULTIHART_ENTRY` (default `run.sh`), and `MULTIHART_ROI_MODE`:

- `broadcast` (DaCapo, Renaissance, MySQL BenchBase) forwards the application
  marker to harts 1 through HARTS−1, then hart 0. QEMU counts BBV and SimPoint
  checkpoint intervals on hart 0. This does not synchronize application threads.
- `barrier` (Fleetbench) waits for all tasks after warmup. Hart 0 marks last.
  Shell helpers poll files every 50 ms. Polling, wakeup skew and helper exit
  can enter the first interval, especially for short runs.
- `pre-launch` (DPDK, Verilator) marks all harts before starting tasks.
  Use it only for profiles that include application initialization.

`MULTIHART_TRAP_PATH` and `MULTIHART_TRAP_ROOT` locate chroot trap helpers.
`MULTIHART_ROI_TIMEOUT_SEC=300` bounds barrier arrival from task launch.
Timeout returns 124. Task failure or loss of a supervisor before it reports
its status terminates peer process groups and fails the run.
Profiling disabled by a suite disables additional ROI synchronization.
Parallel tasks use `WORKLOAD_CPU` and `/run/workload` for private state.
Shared JVM concurrency uses `WORKLOAD_HARTS`. Single-hart packages retain
their original commands and install no multi-hart helper.

The legacy `copies` mode takes `MULTIHART_COPIES_ROOT_ENV` and
`MULTIHART_COPIES_ENTRY_ROI` from workload rules, preserving SPEC's scripts
without workload-name dispatch.

### Optional scheduling

The six suites accept `WORKLOAD_CPUS` (a guest CPU list, empty by default)
and `WORKLOAD_RT_POLICY=off|fifo|rr` (default `off`). FIFO and RR use
`WORKLOAD_RT_PRIORITY=50` by default and accept explicit priorities 1..99.
`WORKLOAD_POLICY_DEBUG=1` reports the effective settings when scheduling is
enabled. Application threads inherit the policy at exec. Unconfigured images
install no scheduling helpers and execute the original commands directly.
Single-hart Verilator retains its original `nemu-exec` entry by default and
uses `nemu-exec` to start the scheduling script when configured.

Packaging checks affinity against the guest hart count. For multi-hart
profiling, an explicit CPU list must include hart 0, the QEMU BBV and
SimPoint reference. Shared workloads may omit it with `PROFILING=0`.
Parallel workloads always need every hart in the list because each task
stays on its assigned hart. A four-hart build can use
`WORKLOAD_CPUS=0-3 WORKLOAD_RT_POLICY=fifo`.

MySQL also accepts `MYSQL_BENCHBASE_SERVER_CPUS=0`,
`MYSQL_BENCHBASE_CLIENT_CPUS=1-3` and `MYSQL_BENCHBASE_TERMINALS` (1..128).
Role masks must be disjoint subsets of the guest CPU pool allowed by
`WORKLOAD_CPUS`. Their union must include hart 0 during multi-hart profiling.
Client CPU count sets JVM concurrency and multi-hart terminals. Single-hart
case defaults are preserved.
The packager installs helpers in the declared `MULTIHART_TRAP_ROOT` and
reuses Buildroot BusyBox for `chrt` inside a chroot. Set
`WORKLOAD_CHRT_BUSYBOX` to override the executable. The kernel RT bandwidth
budget is unchanged.

## Workload Compatibility

Not all workloads can run on all NEMU or QEMU configurations. QEMU support is
available for `linux/coremark`, `linux/spec2006`, `linux/spec2017`, and the six
suites listed above. RVV workloads require the vector ISA extension, and
hypervisor workloads require the hypervisor ISA extension.

`xiangshan_defconfig` is the XiangShan/NEMU Buildroot tree. NutShell is RV64IMAC;
Linux images use `nutshell_defconfig` (lp64) when `DEFAULT_DTB` is `nutshell`,
`nutshell-mem2g`, or `nutshell-fpga`:

```sh
make linux/hello DEFAULT_DTB=nutshell
make linux/spec2006 BENCH=mcf DEFAULT_DTB=nutshell-mem2g SPEC2006_ISO=/path/to/cpu2006.iso
```

See the
[SPEC2006 configuration](workloads/linux/spec2006/README.md#configuration)
section for `riscv_gcc16_rv64imac_lp64.cfg`.

BOOM Linux images use `boom_defconfig`: RV64GC/lp64d userspace and a kernel
with V and KVM disabled. Choose the UART map through `DEFAULT_DTB`:

```sh
make linux/hello DEFAULT_DTB=boom-mem2g
make linux/hello DEFAULT_DTB=boom-fpga-mem2g
```

`boom-mem2g` uses the simulated UART at `0x10000000`;
`boom-fpga-mem2g` uses the FPGA UART16550 at `0x310b0000` with 32-bit
accesses and `reg-shift=2`. Both describe one hart and 2 GiB of DRAM.
The existing 256 MiB `boom` template also selects `boom_defconfig`.
Use a clean Buildroot output when switching board profiles so packages and
the kernel are rebuilt with the selected configuration.

SPEC2006 defaults to the GCC 16 RV64GC Zba/Zbb/Zbs config for BOOM.
For FPGA, disable startup profiling markers with `SPEC2006_PROFILING=0`
(the workload-specific form of `PROFILING=0`):

```sh
make linux/spec2006 BENCH=mcf DEFAULT_DTB=boom-fpga-mem2g \
  SPEC2006_PROFILING=0 SPEC2006_ISO=/path/to/cpu2006.iso -jN
```

## Build Requirements

Any modern Linux distributions should be okay. The build system of this project is using the toolchain provided by buildroot, so you do not have to set up the toolchains manually to build most workloads. Some workloads require additional toolchians not provided by buildroot. Please refer to the README file of each workload (`README.md` in the workload directory) for details.

To create a compressed tarball containing all built workloads, run `make tarball`. This will generate `build/workloads.tar.zstd` which contains all Linux firmware images, root filesystems, and AM workload binaries in a single archive file.

## TODO List

- [x] Add workload `kvmtool`.
- [ ] Add workload `Xvisor`.
- [x] Support for selectable device tree templates.
- [ ] Test Linux workloads with checkpoint functionalities of NEMU.

## Format of the Image

### Linux Workloads

For single-core Linux workloads, execution begins at the DRAM base from the
selected DTS, and the image is loaded into continuous memory starting there.
A single-core image contains:

| Offset  | Content                       |
|---------|-------------------------------|
| 0.0 MiB | LibCheckpointAlpha            |
| 1.0 MiB | OpenSBI                       |
| 2.0 MiB | device tree                   |
| 4.0 MiB | Linux kernel                  |
| --      | initramfs containing workload |

Single-core and multi-hart images place the DTB at 2 MiB (`0x80200000`). The
single-core kernel starts at 4 MiB (`0x80400000`) to keep it separate from the
DTB. This is an image-packing choice, not a fixed machine address. The
assembler checks both component sizes.

A multi-hart image uses the fixed QEMU checkpoint layout:

| Physical address range | Size | Content |
|------------------------|------|---------|
| `0x80000000–0x800fffff` | 1 MiB | LibCheckpoint recovery program |
| `0x80100000–0x802fffff` | 2 MiB | OpenSBI, with the DTB at `0x80200000` |
| `0x80300000–0x885fffff` | 131 MiB | Checkpoint state window (`no-map`) |
| `0x88600000+` | -- | Linux kernel, followed by the MiB-aligned initramfs |

For OpenSBI, the multi-hart image uses `FW_TEXT_START=0x80100000`,
`FW_JUMP_ADDR=0x88600000`, and `FW_JUMP_FDT_ADDR=0x80200000`.

The canonical DTS generator usage, DRAM profiles, and DTS selection examples
are in [dts/README.md](dts/README.md).

For single-core images, the selected DTS is generated by the bundled generator at build
time and is the source of truth for the DRAM
base used by GCPT, OpenSBI, the firmware packer, and the exported manifest, as
well as the CLINT address used by GCPT. Its generated DTS and DTB are placed in
the workload's `dt` directory and the DTB is embedded in the firmware image.

For DTS files used with gcpt, the beginning of RAM must be reserved with a `reserved-memory` node so Linux does not allocate or map the gcpt checkpoint buffer. The XiangShan FPGA DTS templates reserve the first 1 MiB of their declared DRAM for this purpose.

```shell
dd conv=notrunc bs=1024 seek=2048 if=dt/some_device.dtb of=fw_payload.bin
```

Use `fw_payload.qemu.bin` as the output file for a QEMU image. The supported
QEMU `nemu` machine exposes a no-IRQ 16550A UART at `0x310b0000`. Multi-hart
images must retain a matching multi-hart device tree.

OpenSBI is patched (see `bootloader/opensbi.patch`) to load the device tree from a fixed offset relative to the DRAM base. The initramfs is placed after the Linux kernel and aligned to 1 MiB.

### AM Workloads

For AM workloads, the image is a bare-metal binary that runs directly on the hardware. These workloads are built using the Abstract Machine (AM) framework and do not require a Linux kernel or initramfs.

## How is the Linux Kernel Built

The Linux kernel is built using buildroot for Linux workloads. The `br2-external` subdirectory is a br2-external tree used for building the kernel. The kernel is built with a built-in initramfs containing:

- A musl dynamic C library
- BusyBox-based init and core utilities
- `/bin/nemu-trap` for sending a debug call to NEMU
- `/bin/nemu-exec` as a workload launcher.

`xiangshan_defconfig` applies local kernel patches to optimize our checkpoint generation and simulation workflows, see `br2-external/board/openxiangshan/nemu/patches/linux`. These patches should not be used in production.

When called without arguments, `/bin/nemu-trap` stops NEMU with exit code 0. When called with arguments, it sends debug signal to NEMU using the code from the first argument, which must be a decimal integer.

`/bin/nemu-exec` should be called with arguments specifying the workload. It disables NEMU timer interrupt, makes NEMU to enter simpoint profiling mode, starts the workload, and stops NEMU with the exit code of the workload. `nemu-exec cmd arg1 arg2` is roughly equivalent with:

```shell
nemu-trap 256
nemu-trap 257
cmd arg1 arg2
nemu-trap $?
```

For more information about NEMU debug calls and simpoint, please refer to [Xiangshan Docs](https://docs.xiangshan.cc/zh-cn/latest/tools/simpoint/).

## How are Linux Workloads Built

Each Linux workload becomes a binary file that NEMU loads directly. This file contains the device tree, OpenSBI, the Linux kernel, and the workload. Each sub-directory of `workloads` is a "workload directory" defining how to build a workload. The build occurs in an ad hoc source directory, and the resulting files install into an ad hoc package directory. The package directory's content overlays the Linux kernel's built-in initramfs.

Each workload directory should contain:

- An optional `source` sub-directory, which should be a git submodule pointing to the workload's upstream repository or contain the workload's source code.
- An optional `links.txt` file with download links for files needed to build the workload, such as source tarballs or pre-built binaries. Each line in `links.txt` must follow the format: `file_name link sha256sum`.
- A `build.sh` script that builds the workload. After `build.sh` exits normally, the package directory must contain everything needed to run the workload, including the executable, dependencies, and an `/etc/inittab` that starts the workload and stops NEMU after it finishes.
- Any other necessary files, such as an `inittab` to start the workload, patches for building, or configuration files.

For each Linux workload, the build system follows these steps:

1. Copies the workload directory's `source` sub-directory to a temporary location as the source directory for an off-tree build. If `source` does not exist, an empty directory is created. If the source directory already exists, it is deleted first.
2. If `links.txt` exists, downloads each file listed in it to the ad hoc source directory.
3. Creates the package directory. If the package directory already exists, it is deleted first.
4. Invokes the corresponding `build.sh` to build the workload and install it into the package directory. After `build.sh` exits normally, the package directory must have a sub-directory `bin` containing all binaries images of this workload. It can optionally contain other sub-directories, for example, a sub-directory `elf` contaioning all images in the ELF format.
5. Packs the package directory into an initramfs cpio archive.
6. Assembles the OpenSBI binary, Linux kernel, and initramfs (containing the workload) into a single binary file that NEMU loads directly.

Each `build.sh` script must access build information through these environment variables:

- `WORKLOAD_DIR`: the workload directory. The build script should not modify anything here.
- `SRC_DIR`: the ad hoc source directory. The build script can write to this directory.
- `PKG_DIR`: the ad hoc package directory. The build script can write to this directory.
- `CROSS_COMPILE`: the cross-compilation toolchain prefix, for example, `riscv64-linux-gnu-`.
- `SYSROOT_DIR`: the directory of the sysroot used for building the workload.  The build script should not modify anything here.
- `BUILDROOT_DIR`: the buildroot directory. The build script should not modify anything here.

## How are AM Workloads Built

AM (Abstract Machine) workloads are bare-metal applications that run directly on the hardware abstraction layer. These workloads use the Nexus-AM framework and do not require a Linux kernel.

Each AM workload directory should contain:

- An optional `source` sub-directory, which should be a git submodule pointing to the workload's upstream repository or contain the workload's source code.
- An optional `links.txt` file with download links for files needed to build the workload.
- A `build.sh` script that builds the workload using the AM framework.

For each AM workload, the build system follows these steps:

1. Copies the AM framework to a dedicated temporary location for building this workload.
2. Copies the workload directory's `source` sub-directory to a temporary location as the source directory for an off-tree build.
3. If `links.txt` exists, downloads each file listed in it to the ad hoc source directory.
4. Creates the package directory. If the package directory already exists, it is deleted first.
5. Invokes the corresponding `build.sh` to build the workload and install it into the package directory.

Each AM `build.sh` script has access to these environment variables:

- `WORKLOAD_DIR`: the workload directory. The build script should not modify anything here.
- `SRC_DIR`: the ad hoc source directory. The build script can write to this directory.
- `PKG_DIR`: the ad hoc package directory. The build script can write to this directory.
- `CROSS_COMPILE`: the cross-compilation toolchain prefix, for example, `riscv64-linux-gnu-`.
- `AM_HOME`: the dedicated temporary location which the AM framework is copied to. The build script can write to this directory.

## Adding a Workload

You can add a workload with the following steps:

### Adding a Linux Workload

1. Add a workload subdirectory in `workloads/linux` as stated above for Linux workloads.
2. Add `$(eval $(call add_workload_linux,workload_name))` in the Makefile.

### Adding an AM Workload

1. Add a workload subdirectory in `workloads/am` as stated above for AM workloads.
2. Add `$(eval $(call add_workload_am,workload_name))` in the Makefile.

Then run `make` to build your new workload.

## Adding a Device Tree

Device trees are generated from the sources in [dts/README.md](dts/README.md).
Use `DEFAULT_DTB=device_name` to select a built-in generator profile; Make
writes the resulting template to `build/generated-dts` before compiling it.
To add a custom device tree, place `dts/device_name.dts.in` in the repository
and select it with the same `DEFAULT_DTB=device_name` interface.

For generated `xiangshan-fpga-noAIA*` and `xiangshan-qemu-nemu*` templates, the
default ISA declaration is Kunminghu V3. Select V2 with
`DTS_ISA_CONFIG=kunminghu-v2`; for QEMU `nemu`, this uses the intersection of
the QEMU and Kunminghu V2 ISA declarations. The DTB basename continues to
select hart count, memory size, and vector mode. See the DTS README for
generator options, validation, provenance, and contributors.

Currently, the memory location of the initramfs containing the workload is passed to the kernel by device tree. So for each workload, device tree files are generated from the template on the fly, because the size of the initramfs cannot be known in advance. You should use the parameters `INITRAMFS_BEGIN` and `INITRAMFS_END` in the device tree template. 

```dts
chosen {
    bootargs = "console=hvc0 earlycon=sbi";
    linux,initrd-start = <0x0 INITRAMFS_BEGIN>;
    linux,initrd-end = <0x0 INITRAMFS_END>;
};
```
