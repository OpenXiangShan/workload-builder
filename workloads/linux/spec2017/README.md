# SPEC CPU2017 Linux workload

This workload prepares a writable SPEC workspace from `SPEC2017_ISO` first,
then builds cases against that local install.

Prepare the workspace:

```sh
make spec2017-prepare SPEC2017_ISO=/path/to/cpu2017.iso
```

Build one SPEC CPU2017 case:

```sh
make linux/spec2017 BENCH=mcf MODE=rate INPUT=ref SPEC2017_ISO=/path/to/cpu2017.iso -jN
make linux/spec2017 BENCH=mcf MODE=speed INPUT=ref SPEC2017_ISO=/path/to/cpu2017.iso -jN
```

On QEMU, rate and speed builds automatically select the QEMU-compatible 8 GiB
and 24 GiB DTS profiles respectively. Match the QEMU RAM size when running the
resulting firmware:

```sh
QEMU_MEMORY=8G bash scripts/run-qemu.sh build/linux-workloads/spec2017/mcf_rate_refrate/fw_payload.qemu.bin
QEMU_MEMORY=24G bash scripts/run-qemu.sh build/linux-workloads/spec2017/mcf_speed_refspeed/fw_payload.qemu.bin
```

`MODE=rate` selects `_r` benchmarks and maps `INPUT=ref` to `refrate`.
`MODE=speed` selects `_s` benchmarks and maps `INPUT=ref` to `refspeed`.
Full case names are also accepted:

```sh
make linux/spec2017 BENCH=mcf_rate_refrate SPEC2017_ISO=/path/to/cpu2017.iso -jN
```

## Build a multi-hart workload

Add `MULTIHART=1`, set `HARTS` to the checkpoint hart count, and select the
matching multi-hart DTS template explicitly:

```sh
make linux/spec2017 BENCH=mcf MODE=rate INPUT=ref \
  SPEC2017_ISO=/path/to/cpu2017.iso \
  MULTIHART=1 HARTS=2 \
  DEFAULT_DTB=xiangshan-fpga-noAIA-2hart-mem16g-novec -jN
```

The same options apply to split image exports:

```sh
make spec2017-images BENCH=mcf MODE=rate INPUT=ref \
  SPEC2017_ISO=/path/to/cpu2017.iso \
  MULTIHART=1 HARTS=2 \
  DEFAULT_DTB=xiangshan-fpga-noAIA-2hart-mem16g-novec -jN
```

The package step creates `/spec0` through `/spec<N-1>` and starts one copy on
each hart through `/spec_common/launch_multihart.sh`. Each hart uses its own
`SPEC_ROOT=/specX`; with `PROFILING=1` (the default and required for multi-hart
checkpoint generation), `run.sh` emits `nemu-trap 256` and `nemu-trap 257`
after preparation right before launching the profiling command. Each task
wrapper emits `/bin/nemu-trap 258` after the benchmark returns, while the launcher
reports the aggregate exit status.

`DEFAULT_DTB` is required for multi-hart builds and must be the complete DTS
basename without `.dts.in`. Its CPU count must match `HARTS`. Every multi-hart
SPEC2017 DTB must describe at least 16 GiB. The existing mode checks still
apply as well: rate cases require at least 8 GiB and speed cases require at
least 24 GiB. Thus `xiangshan-fpga-noAIA-2hart-mem16g` is valid for rate mode;
speed mode still needs a larger profile such as 24 GiB.

The ISO is extracted and installed through a temporary local staging directory,
then copied into the writable workspace
`build/linux-workloads/spec2017/spec-src`. Build output stays under:

```text
build/linux-workloads/spec2017/
```

Build ELF only:

```sh
make spec2017-elf BENCH=mcf MODE=rate INPUT=ref SPEC2017_ISO=/path/to/cpu2017.iso -jN
make spec2017-elf BENCH=mcf MODE=speed INPUT=ref SPEC2017_ISO=/path/to/cpu2017.iso -jN
make spec2017-elfs MODE=all INPUT=ref SPEC2017_ISO=/path/to/cpu2017.iso -jN
```

ELF output is written to:

```text
build/linux-workloads/spec2017/<case>/elf/<case>.elf
```

Export reference rate images. `MODE=rate` is the default:

```sh
make spec2017-images SPEC2017_ISO=/path/to/cpu2017.iso -jN
```

Export reference speed images:

```sh
make spec2017-images SPEC2017_ISO=/path/to/cpu2017.iso MODE=speed -jN
```

By default, rate images are exported under `build/images/spec2017rate/` and
speed images under `build/images/spec2017speed/`. `SPEC2017_IMAGE_MODE=all`
keeps the combined export under `build/images/spec2017/`.

The export tree is:

```text
build/images/<mode>/
  bin/<variant>.fw_payload.bin
  kernel/<variant>.vmlinux
  kernel/<variant>.System.map
  kernel/<variant>.config
  elf/<case>.elf
  cmd/<variant>.run.sh
  rootfs/<variant>.rootfs.cpio
  dt/<variant>.dtb
  dt/<variant>.dts
  gcpt/gcpt.elf
  gcpt/gcpt.bin
  opensbi/fw_jump.elf
  opensbi/defconfig
  manifest/<variant>.json
  cfg/riscv-gcc16-rva23u64-novec.cfg
```

`<mode>` is `spec2017rate` for rate and `spec2017speed` for speed.

`bin/` is the directly loadable firmware image and `rootfs/` is its initramfs.
`kernel/` contains the ELF kernel plus its symbol map and configuration for
debugging; `dt/` contains the exact DTB and generated DTS used by each variant.
`manifest/` records component hashes and load addresses. `gcpt/`, `cfg/`, and
`opensbi/` are shared by the export tree.

When SPEC generates multiple run commands for a case, `spec2017-images` exports
one firmware image, one rootfs, and one `cmd/<variant>.run.sh` per command,
plus one shared ELF for the base case. Variants are named with the base case,
the official SPEC benchmark number, command index, and output label, for example:

```text
500.perlbench_rate_refrate_00_checkspam.2500.5.25.11.150.1.1.1.1.fw_payload.bin
```

Useful selectors:

```sh
make spec2017-images BENCH=mcf MODE=rate INPUT=test SPEC2017_ISO=/path/to/cpu2017.iso -jN
make spec2017-images BENCH=mcf MODE=speed INPUT=test SPEC2017_ISO=/path/to/cpu2017.iso -jN
make spec2017-images SPEC2017_ISO=/path/to/cpu2017.iso SPEC2017_IMAGE_INPUT=test -jN
make spec2017-images SPEC2017_ISO=/path/to/cpu2017.iso SPEC2017_IMAGE_INPUT=all -jN
make spec2017-images SPEC2017_ISO=/path/to/cpu2017.iso SPEC2017_IMAGE_MODE=rate -jN
make spec2017-images SPEC2017_ISO=/path/to/cpu2017.iso SPEC2017_IMAGE_MODE=all -jN
```

`SPEC2017_IMAGE_MODE=all` exports both rate and speed images.

For single-hart images, the generated run script emits NEMU profiling traps by
default:

```text
echo "CMD: ..."
nemu-trap 256
nemu-trap 257
<benchmark command>
nemu-trap <status>
```

Disable the begin profiling traps with:

```sh
PROFILING=0 make spec2017-images SPEC2017_ISO=/path/to/cpu2017.iso -jN
```

The final `nemu-trap <status>` is always emitted for single-hart images.
Multi-hart images use the per-hart task wrappers and aggregate launcher
described above instead.

The repository provides static DTS templates for the SPEC2017 memory profiles
used by default. NEMU uses the `xiangshan-fpga-noAIA-novec` family and QEMU uses
the `xiangshan-qemu-nemu` family. The embedded DTB is selected per case:

```text
rate  -> 8g
speed -> 24g
```

SPEC CPU2017 documents 16 GiB as the minimum system memory for SPECspeed, while
SPECrate only needs 2 GiB per 64-bit copy. This workload also stores benchmark
inputs in initramfs; the largest ref rate input currently needs more than 4 GiB
to unpack and start cleanly, so the default keeps extra headroom for rate too.
Override the selected profile with the available DTS profiles:

```sh
make spec2017-images SPEC2017_ISO=/path/to/cpu2017.iso SPEC2017_DTB_MEMORY=8g -jN
make spec2017-images SPEC2017_ISO=/path/to/cpu2017.iso SPEC2017_RATE_DTB_MEMORY=8g SPEC2017_SPEED_DTB_MEMORY=24g -jN
```

Alternatively, pass a specific DTB basename with `DEFAULT_DTB`. In that mode the
profile suffix is not added automatically, and the firmware script checks that
the selected DTS memory is large enough for the case:

```sh
make linux/spec2017 BENCH=x264 MODE=rate INPUT=ref \
  DEFAULT_DTB=xiangshan-fpga-noAIA-mem8g-novec \
  SPEC2017_ISO=/path/to/cpu2017.iso -jN
make linux/spec2017 BENCH=x264 MODE=speed INPUT=ref \
  DEFAULT_DTB=xiangshan-fpga-noAIA-mem24g-novec \
  SPEC2017_ISO=/path/to/cpu2017.iso -jN
```

The mode-specific minimum is 8 GiB for rate cases and 24 GiB for speed cases.
Multi-hart builds additionally require at least 16 GiB, so both checks must
pass.

The generated templates are written to:

```text
build/generated-dts/xiangshan-fpga-noAIA-mem8g-novec.dts.in
build/generated-dts/xiangshan-fpga-noAIA-mem24g-novec.dts.in
build/generated-dts/xiangshan-qemu-nemu-mem8g.dts.in
build/generated-dts/xiangshan-qemu-nemu-mem24g.dts.in
```

They are compiled into each case's `dt/` directory during firmware assembly.

## Configuration

By default, rate cases use the GCC 16 RVA23U64 no-vector configuration:

```text
workloads/linux/spec2017/configs/riscv-gcc16-rva23u64-novec.cfg
```

Speed cases use the same GCC 16 RVA23U64 no-vector configuration:

```text
workloads/linux/spec2017/configs/riscv-gcc16-rva23u64-novec.cfg
```

Override both modes with `SPEC2017_CFG=/path/to/config.cfg`, or override the
mode-specific defaults with `SPEC2017_RATE_CFG` and `SPEC2017_SPEED_CFG`.

GCC 15 and GCC 16 RVA23U64 vector configurations are available for LMUL 1,
2, 4, 8, and dynamic:

```text
workloads/linux/spec2017/configs/riscv-gcc15-rva23u64-lmul{1,2,4,8,dyn}.cfg
workloads/linux/spec2017/configs/riscv-gcc16-rva23u64-lmul{1,2,4,8,dyn}.cfg
```

Select one with `SPEC2017_CFG` and use the matching cross compiler. These
configs enable RVV auto-vectorization with `-mrvv-max-lmul=mN` for fixed
limits or `-mrvv-max-lmul=dynamic` to let GCC choose LMUL for each loop.
Both use `-mrvv-vector-bits=zvl`; selecting one also chooses the vector-capable
`xiangshan-fpga-noAIA` DTB by default.

`spec2017-prepare` only checks `SPEC2017_ISO` and prepares the local workspace;
it does not depend on benchmark cfg selection. Installation staging uses a
temporary local filesystem; override `SPEC2017_PREPARE_TMPDIR` if `/tmp` is not
suitable. `xorriso` is required for this step.
