VIRT_BUILD ?= 0

ifeq ($(filter 1,$(VIRT_BUILD)),1)
ifneq ($(filter 1,$(MULTIHART)),)
$(error VIRT_BUILD=1 does not accept MULTIHART=1; use VIRT_GUEST_HARTS)
endif
endif

ifeq ($(VIRT_BUILD),1)
virt: virt-inner
else
virt:
	@test -n "$(bin)" || { echo 'Usage: make virt bin=<input.bin-or-directory>' >&2; exit 2; }
	@if test -d "$(bin)"; then \
		found=0; \
		for input in "$(abspath $(bin))"/*.bin; do \
			test -f "$$input" || continue; \
			found=1; \
			$(MAKE) --no-print-directory VIRT_BUILD=1 bin="$$input" virt-inner || exit $$?; \
		done; \
		test "$$found" -eq 1 || { echo "No .bin inputs found in $(bin)" >&2; exit 2; }; \
	elif test -f "$(bin)"; then \
		$(MAKE) --no-print-directory VIRT_BUILD=1 bin="$(abspath $(bin))" $(if $(elf),elf="$(abspath $(elf))") virt-inner; \
	else \
		echo "Input is not a regular file or directory: $(bin)" >&2; \
		exit 2; \
	fi
endif

IMAGE_DIR ?= build/images/spec2006
VIRT_DIR ?= build/virt
VIRT_IMAGE_DIR ?= $(IMAGE_DIR)-virt
virt-images:
	@python3 scripts/merge-virt-image-dir.py --image-dir "$(IMAGE_DIR)" --virt-dir "$(VIRT_DIR)" --output-dir "$(VIRT_IMAGE_DIR)"

.PHONY: virt virt-images

ifeq ($(VIRT_BUILD),1)
VIRT_GUEST_HARTS ?= 1
VIRT_GUEST_MEMORY ?= 8G
VIRT_QEMU_START_TIMEOUT ?= 120
VIRT_HOST_BUILDROOT_DIR ?= build/buildroot-virt-host
VIRT_HOST_CONFIG := $(VIRT_HOST_BUILDROOT_DIR)/.config
VIRT_HOST_DEFCONFIG := br2-external/configs/xiangshan_virt_host_defconfig
VIRT_HOST_LINUX_CONFIG := br2-external/board/openxiangshan/nemu/linux-virt-host.config
ifeq ($(filter qemu,$(PLATFORM)),qemu)
VIRT_HOST_DTB ?= xiangshan-qemu-nemu-mem16g
else
VIRT_HOST_DTB ?= xiangshan-fpga-noAIA-mem16g-novec
endif
VIRT_HOST_FIRMWARE := $(LINUX_FIRMWARE_FILENAME)
VIRT_HOST_MIN_MEMORY_BYTES ?= $(if $(filter xiangshan-qemu-nemu-mem16g xiangshan-fpga-noAIA-mem16g-novec,$(VIRT_HOST_DTB)),17179869184,)
VIRT_HOST_BUILD_STAMP := $(VIRT_HOST_BUILDROOT_DIR)/.build-complete.stamp
VIRT_HOST_IMAGE := $(VIRT_HOST_BUILDROOT_DIR)/images/Image
VIRT_HOST_ROOTFS := $(VIRT_HOST_BUILDROOT_DIR)/images/rootfs.cpio
VIRT_HOST_QEMU := $(VIRT_HOST_BUILDROOT_DIR)/target/usr/bin/qemu-system-riscv64
VIRT_GUEST_LAUNCHER := build/virt-guest-run
VIRT_FAKEROOT := $(VIRT_HOST_BUILDROOT_DIR)/host/bin/fakeroot
VIRT_GCPT_BUILD_DIR := build/LibCheckpointAlpha-virt
VIRT_GCPT_BIN := $(VIRT_GCPT_BUILD_DIR)/build/gcpt.bin
VIRT_SBI_BUILD_DIR := build/opensbi-virt
VIRT_SBI_BIN := $(VIRT_SBI_BUILD_DIR)/build/platform/generic/firmware/fw_jump.bin
VIRT_GCPT_SOURCES := $(shell find bootloader/LibCheckpointAlpha -path '*/.git' -prune -o -type f -print 2>/dev/null)
VIRT_GCPT_DTS_SOURCES := dts/generate-nemu-board-dts.py dts/generate-workload-builder-dts.py dts/DTSGen.py dts/workload-builder-profiles.json $(wildcard dts/$(VIRT_HOST_DTB).dts.in)
VIRT_GCPT_CONFIG_STAMP := build/LibCheckpointAlpha-virt-config/config.$(shell printf '%s\n' '$(VIRT_HOST_DTB)' | sha256sum | cut -d ' ' -f 1)
VIRT_BUILD_VARS_CONTENT := input=$(abspath $(bin))\nelf=$(if $(elf),$(abspath $(elf)))\nplatform=$(PLATFORM)\nguest_harts=$(VIRT_GUEST_HARTS)\nguest_memory=$(VIRT_GUEST_MEMORY)\nqemu_start_timeout=$(VIRT_QEMU_START_TIMEOUT)\nhost_dtb=$(VIRT_HOST_DTB)\nhost_min_memory=$(VIRT_HOST_MIN_MEMORY_BYTES)\ndts_isa_config=$(DTS_ISA_CONFIG)\ndts_bootargs=$(DTS_BOOTARGS)
VIRT_BUILD_VARS_HASH := $(shell printf '%b' '$(VIRT_BUILD_VARS_CONTENT)' | sha256sum | cut -d ' ' -f 1)

$(VIRT_HOST_CONFIG): $(BUILDROOT_DIR)/Makefile $(VIRT_HOST_DEFCONFIG) $(VIRT_HOST_LINUX_CONFIG)
	mkdir -p "$(VIRT_HOST_BUILDROOT_DIR)"
	@if test -f "$@"; then $(MAKE) -C $(BUILDROOT_DIR) O=$(abspath $(VIRT_HOST_BUILDROOT_DIR)) BR2_EXTERNAL=$(abspath br2-external) linux-dirclean qemu-dirclean; fi
	$(MAKE) -C $(BUILDROOT_DIR) O=$(abspath $(VIRT_HOST_BUILDROOT_DIR)) BR2_EXTERNAL=$(abspath br2-external) xiangshan_virt_host_defconfig

$(VIRT_HOST_BUILD_STAMP): $(VIRT_HOST_CONFIG) $(VIRT_HOST_DEFCONFIG) $(VIRT_HOST_LINUX_CONFIG)
	$(MAKE) -C $(BUILDROOT_DIR) O=$(abspath $(VIRT_HOST_BUILDROOT_DIR)) BR2_EXTERNAL=$(abspath br2-external)
	test -s "$(VIRT_HOST_IMAGE)"
	test -s "$(VIRT_HOST_ROOTFS)"
	test -x "$(VIRT_HOST_QEMU)"
	@host_kernel_config="$$(find "$(VIRT_HOST_BUILDROOT_DIR)/build" -path '*/linux-*/.config' -print -quit)"; test -n "$$host_kernel_config"; grep -qx 'CONFIG_VIRTUALIZATION=y' "$$host_kernel_config"; grep -qx 'CONFIG_KVM=y' "$$host_kernel_config"
	touch "$@"

$(VIRT_GCPT_CONFIG_STAMP):
	mkdir -p "$(@D)"
	rm -f "$(@D)"/config.*
	touch "$@"

$(VIRT_GCPT_BIN): scripts/build-gcpt.sh scripts/dts-config.sh $(TOOLCHAIN_WRAPPER) $(VIRT_GCPT_CONFIG_STAMP) $(VIRT_GCPT_SOURCES) $(VIRT_GCPT_DTS_SOURCES)
	CROSS_COMPILE="$(abspath $(BUILDROOT_DIR)/output/host/bin)/riscv64-linux-" GCPT_IMPLEMENTATION=alpha DEFAULT_DTB="$(VIRT_HOST_DTB)" DTS_TEMPLATE_DIR="$(abspath $(DTS_DIR))" bash scripts/build-gcpt.sh bootloader/LibCheckpointAlpha $(VIRT_GCPT_BUILD_DIR)

$(VIRT_SBI_BIN): scripts/build-sbi.sh scripts/dts-config.sh $(VIRT_GCPT_DTS_SOURCES) bootloader/opensbi.config $(TOOLCHAIN_WRAPPER) $(VIRT_GCPT_CONFIG_STAMP)
	CROSS_COMPILE="$(abspath $(BUILDROOT_DIR)/output/host/bin)/riscv64-linux-" MULTIHART=0 DEFAULT_DTB="$(VIRT_HOST_DTB)" DTS_TEMPLATE_DIR="$(abspath $(DTS_DIR))" bash scripts/build-sbi.sh bootloader/opensbi $(VIRT_SBI_BUILD_DIR)

VIRT_INPUT_NAME := $(notdir $(bin))
VIRT_INPUT_CASE := $(if $(filter fw_payload.bin fw_payload.qemu.bin,$(VIRT_INPUT_NAME)),$(notdir $(patsubst %/,%,$(dir $(bin)))),$(if $(filter %.fw_payload.qemu.bin,$(VIRT_INPUT_NAME)),$(patsubst %.fw_payload.qemu.bin,%,$(VIRT_INPUT_NAME)),$(if $(filter %.fw_payload.bin,$(VIRT_INPUT_NAME)),$(patsubst %.fw_payload.bin,%,$(VIRT_INPUT_NAME)),$(patsubst %.bin,%,$(VIRT_INPUT_NAME)))))
VIRT_INPUT_DIR := build/virt/$(VIRT_INPUT_CASE)
VIRT_INPUT_VARS := $(VIRT_INPUT_DIR)/vars.$(VIRT_BUILD_VARS_HASH).stamp
VIRT_INPUT_PACKAGE := $(VIRT_INPUT_DIR)/package.stamp
VIRT_INPUT_FIRMWARE := $(VIRT_INPUT_DIR)/host/$(VIRT_HOST_FIRMWARE)

$(VIRT_INPUT_VARS):
	@mkdir -p "$(@D)"
	@rm -f "$(@D)"/vars.*.stamp
	@printf '%b\n' '$(VIRT_BUILD_VARS_CONTENT)' > "$@"

$(VIRT_GUEST_LAUNCHER): scripts/virt-guest-run.c $(TOOLCHAIN_WRAPPER)
	$(BUILDROOT_DIR)/output/host/bin/riscv64-linux-gcc -O2 -Wall -Wextra -static $< -o $@

$(VIRT_INPUT_PACKAGE): $(LINUX_IMAGE) $(VIRT_GUEST_LAUNCHER) $(bin) $(if $(elf),$(abspath $(elf))) $(VIRT_HOST_BUILD_STAMP) $(VIRT_INPUT_VARS) scripts/build-virtual-workload.py
	@test -n "$(bin)" || { echo 'Usage: make virt bin=<input.bin>' >&2; exit 2; }
	@mkdir -p "$(VIRT_INPUT_DIR)"
	@$(VIRT_FAKEROOT) -- python3 scripts/build-virtual-workload.py input-package --guest-launcher "$(VIRT_GUEST_LAUNCHER)" --input-bin "$(abspath $(bin))" $(if $(elf),--input-elf "$(abspath $(elf))") --host-rootfs "$(VIRT_HOST_ROOTFS)" --host-image "$(VIRT_HOST_IMAGE)" --guest-buildroot-output "$(BUILDROOT_DIR)/output" --host-buildroot-output "$(VIRT_HOST_BUILDROOT_DIR)" --out-dir "$(VIRT_INPUT_DIR)" --guest-harts "$(VIRT_GUEST_HARTS)" --guest-memory "$(VIRT_GUEST_MEMORY)" --qemu-start-timeout "$(VIRT_QEMU_START_TIMEOUT)"
	@touch "$@"

$(VIRT_INPUT_FIRMWARE): $(VIRT_INPUT_PACKAGE) $(VIRT_GCPT_BIN) $(VIRT_SBI_BIN) $(VIRT_GCPT_DTS_SOURCES) scripts/build-firmware-linux.sh scripts/dts-config.sh
	@CROSS_COMPILE="$(abspath $(BUILDROOT_DIR)/output/host/bin)/riscv64-linux-" DTC="$(abspath $(BUILDROOT_DIR)/output/host/bin/dtc)" DEFAULT_DTB="$(VIRT_HOST_DTB)" DTB_MIN_MEMORY_BYTES="$(VIRT_HOST_MIN_MEMORY_BYTES)" INITRAMFS_OFFSET_ALIGNMENT_MB=2 MULTIHART=0 HARTS=1 FIRMWARE_OUTPUT="$@" bash scripts/build-firmware-linux.sh "$(VIRT_GCPT_BIN)" "$(VIRT_SBI_BUILD_DIR)" "$(DTS_DIR)" "$(VIRT_INPUT_DIR)/host/Image" "$(VIRT_INPUT_DIR)/host"

$(VIRT_INPUT_DIR)/manifest.json: $(VIRT_INPUT_PACKAGE) $(VIRT_INPUT_FIRMWARE) scripts/build-virtual-workload.py
	@python3 scripts/build-virtual-workload.py manifest --out-dir "$(VIRT_INPUT_DIR)" --workload-name "$(VIRT_INPUT_CASE)" --platform "$(PLATFORM)" --guest-harts "$(VIRT_GUEST_HARTS)" --guest-memory "$(VIRT_GUEST_MEMORY)" --qemu-start-timeout "$(VIRT_QEMU_START_TIMEOUT)" --host-dtb "$(VIRT_HOST_DTB)" --gcpt "$(VIRT_GCPT_BIN)" --opensbi "$(VIRT_SBI_BIN)" --host-buildroot-output "$(VIRT_HOST_BUILDROOT_DIR)"

.PHONY: virt-inner
virt-inner: $(VIRT_INPUT_DIR)/manifest.json
	@printf '[virt] Output written to %s\n' "$(abspath $(VIRT_INPUT_DIR))"
endif
