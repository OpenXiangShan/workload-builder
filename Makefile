all: workloads

include scripts/workload-multihart.mk
DTS_ISA_CONFIG ?= kunminghu-v3
DTS_DIR := build/generated-dts
export DTS_ISA_CONFIG

ifeq ($(filter $(DTS_ISA_CONFIG),kunminghu-v2 kunminghu-v3),)
$(error DTS_ISA_CONFIG must be either kunminghu-v2 or kunminghu-v3)
endif

LINUX_DEFAULT_DTB := $(if $(DEFAULT_DTB),$(DEFAULT_DTB),$(if $(filter 1,$(MULTIHART)),,$(if $(filter qemu,$(PLATFORM)),$(QEMU_DEFAULT_DTB),)))
LINUX_ROOTFS_BUILD_VARS_HASH := $(shell printf '%s\n' \
	'multihart=$(if $(filter 1,$(MULTIHART)),1,0)' \
	'harts=$(if $(filter 1,$(MULTIHART)),$(HARTS),1)' \
	$(if $(filter 1,$(MULTIHART)),'roi_timeout=$(MULTIHART_ROI_TIMEOUT_SEC)' 'profiling=$(or $(PROFILING),0)') \
	$(if $(WORKLOAD_POLICY_ENABLED),'policy=$(WORKLOAD_POLICY_VARS)') | sha256sum | cut -d ' ' -f 1)
linux_firmware_vars_hash = $(shell printf '%s\n' \
	'multihart=$(if $(filter 1,$(MULTIHART)),1,0)' \
	'harts=$(if $(filter 1,$(MULTIHART)),$(HARTS),1)' \
	'default_dtb=$(or $(LINUX_DEFAULT_DTB),$(1),xiangshan)' \
	'dts_isa_config=$(DTS_ISA_CONFIG)' \
	'dts_bootargs=$(DTS_BOOTARGS)' | sha256sum | cut -d ' ' -f 1)

# Download buildroot
#
# BUILDROOT_VERSION is the single place this is pinned. CI derives its cache key
# from it through the print-buildroot-version target, so a bump here is enough.
BUILDROOT_VERSION := 2026.08
BUILDROOT_DIR := build/buildroot
# Select the board's userspace and kernel configuration.
BUILDROOT_DEFCONFIG := $(if $(filter boom boom-%,$(DEFAULT_DTB)),boom_defconfig,$(if $(filter nutshell nutshell-%,$(DEFAULT_DTB)),nutshell_defconfig,xiangshan_defconfig))
BUILDROOT_CONFIG_STAMP := build/buildroot-config/$(BUILDROOT_DEFCONFIG)
$(BUILDROOT_DIR)/Makefile:
	mkdir -p build
	wget https://buildroot.org/downloads/buildroot-$(BUILDROOT_VERSION).tar.gz -O build/buildroot.tar.gz
	tar -xf build/buildroot.tar.gz -C build
	mv build/buildroot-$(BUILDROOT_VERSION) $(BUILDROOT_DIR)

print-buildroot-version:
	@echo $(BUILDROOT_VERSION)

$(BUILDROOT_CONFIG_STAMP): br2-external/configs/$(BUILDROOT_DEFCONFIG) $(BUILDROOT_DIR)/Makefile
	mkdir -p "$(@D)"
	rm -f build/buildroot-config/*
	touch $@

# Prepare buildroot SDK
TOOLCHAIN_WRAPPER := $(BUILDROOT_DIR)/output/host/bin/toolchain-wrapper
$(TOOLCHAIN_WRAPPER): $(BUILDROOT_CONFIG_STAMP)
	$(MAKE) -C $(BUILDROOT_DIR) BR2_EXTERNAL=$(abspath br2-external) $(BUILDROOT_DEFCONFIG)
	$(MAKE) -C $(BUILDROOT_DIR) BR2_EXTERNAL=$(abspath br2-external) prepare-sdk
	touch $(TOOLCHAIN_WRAPPER)

# Minimal single-hart firmware for short RTL simulations with a host cross compiler.
NHV50_BUILD_DIR ?= build/nhv50
.PHONY: nhv50-hello
nhv50-hello:
	bash scripts/build-nhv50-hello.sh "$(NHV50_BUILD_DIR)"

# Build Linux kernel
LINUX_IMAGE := $(BUILDROOT_DIR)/output/images/Image
$(LINUX_IMAGE): $(TOOLCHAIN_WRAPPER) $(BUILDROOT_CONFIG_STAMP) br2-external/board/openxiangshan/nemu/linux.config $(if $(filter nutshell_defconfig,$(BUILDROOT_DEFCONFIG)),br2-external/board/openxiangshan/nemu/linux-nutshell.fragment) $(if $(filter boom_defconfig,$(BUILDROOT_DEFCONFIG)),br2-external/board/openxiangshan/nemu/linux-boom.fragment)
	$(MAKE) -C $(BUILDROOT_DIR) BR2_EXTERNAL=$(abspath br2-external) $(BUILDROOT_DEFCONFIG)
	$(MAKE) -C $(BUILDROOT_DIR) BR2_EXTERNAL=$(abspath br2-external)

include scripts/virt.mk

# Build GCPT. Single-core firmware keeps LibCheckpointAlpha; LibCheckpoint is
# used for the QEMU multi-hart checkpoint format.
SBI_BUILD_DIR := $(if $(filter 1,$(MULTIHART)),build/opensbi-multihart,build/opensbi)
SBI_BIN := $(SBI_BUILD_DIR)/build/platform/generic/firmware/fw_jump.bin

GCPT_IMPLEMENTATION := $(if $(filter 1,$(MULTIHART)),libcheckpoint,alpha)
GCPT_SOURCE_DIR := $(if $(filter 1,$(MULTIHART)),bootloader/LibCheckpoint,bootloader/LibCheckpointAlpha)
GCPT_BUILD_DIR := $(if $(filter 1,$(MULTIHART)),build/LibCheckpoint,build/LibCheckpointAlpha)
GCPT_BIN := $(GCPT_BUILD_DIR)/build/gcpt.bin
GCPT_DEFAULT_DTB ?= $(if $(DEFAULT_DTB),$(DEFAULT_DTB),$(if $(filter qemu,$(PLATFORM)),$(QEMU_DEFAULT_DTB),xiangshan))
GCPT_CONFIGURE_MODE := $(if $(filter 1,$(MULTIHART)),dual_core,normal)
GCPT_SERIAL_PORT ?= $(if $(filter 1,$(MULTIHART)),0x310b0000,)
GCPT_DTB_CONFIG_HASH := $(shell printf '%s\n' "$(GCPT_DEFAULT_DTB)" | sha256sum | cut -d ' ' -f 1)
GCPT_CONFIG_STAMP := $(if $(filter 1,$(MULTIHART)),build/LibCheckpoint-config/mode.$(GCPT_CONFIGURE_MODE).serial-port.$(GCPT_SERIAL_PORT),build/LibCheckpointAlpha-config/dtb.$(GCPT_DTB_CONFIG_HASH))
GCPT_SOURCES := $(if $(filter 1,$(MULTIHART)),$(shell find $(GCPT_SOURCE_DIR) -path '*/.git' -prune -o -path '*/tests' -prune -o -type f -print 2>/dev/null),$(shell find $(GCPT_SOURCE_DIR) -path '*/.git' -prune -o -type f -print 2>/dev/null))
GCPT_DTS_SOURCES := dts/generate-nemu-board-dts.py dts/generate-workload-builder-dts.py \
	dts/DTSGen.py dts/workload-builder-profiles.json \
	$(wildcard dts/$(GCPT_DEFAULT_DTB).dts.in)
$(GCPT_CONFIG_STAMP):
	mkdir -p "$(@D)"
	rm -f $(if $(filter 1,$(MULTIHART)),build/LibCheckpoint-config/mode.*,build/LibCheckpointAlpha-config/dtb.*)
	touch "$@"
$(GCPT_BIN): scripts/build-gcpt.sh scripts/dts-config.sh $(TOOLCHAIN_WRAPPER) $(GCPT_SOURCES) $(GCPT_DTS_SOURCES) $(GCPT_CONFIG_STAMP) $(if $(filter 1,$(MULTIHART)),$(SBI_BIN),)
	CROSS_COMPILE="$(abspath $(BUILDROOT_DIR)/output/host/bin)/riscv64-linux-" \
	GCPT_IMPLEMENTATION="$(GCPT_IMPLEMENTATION)" \
	GCPT_CONFIGURE_MODE="$(GCPT_CONFIGURE_MODE)" \
	GCPT_PAYLOAD_PATH="$(if $(filter 1,$(MULTIHART)),$(abspath $(SBI_BIN)),)" \
	GCPT_SERIAL_PORT="$(GCPT_SERIAL_PORT)" \
	DEFAULT_DTB="$(GCPT_DEFAULT_DTB)" \
	DTS_TEMPLATE_DIR="$(abspath $(DTS_DIR))" \
	bash scripts/build-gcpt.sh $(GCPT_SOURCE_DIR) $(GCPT_BUILD_DIR)

# Build OpenSBI
SBI_CONFIG_STAMP := $(SBI_BUILD_DIR)-config/$(if $(filter 1,$(MULTIHART)),multihart-fixed,dtb.$(GCPT_DTB_CONFIG_HASH))
$(SBI_CONFIG_STAMP):
	mkdir -p "$(@D)"
	rm -f "$(@D)"/dtb.* "$(@D)"/multihart-fixed
	touch "$@"
$(SBI_BIN): scripts/build-sbi.sh scripts/dts-config.sh $(GCPT_DTS_SOURCES) bootloader/opensbi.config $(TOOLCHAIN_WRAPPER) $(SBI_CONFIG_STAMP)
	CROSS_COMPILE="$(abspath $(BUILDROOT_DIR)/output/host/bin)/riscv64-linux-" \
	MULTIHART="$(MULTIHART)" \
	DEFAULT_DTB="$(GCPT_DEFAULT_DTB)" \
	DTS_TEMPLATE_DIR="$(abspath $(DTS_DIR))" \
	bash scripts/build-sbi.sh bootloader/opensbi $(SBI_BUILD_DIR)

linux_build_output = $(if $(wildcard workloads/linux/$(1)/multihart.conf),common.stamp,rootfs.cpio)

# The optional second argument selects a workload-specific default device tree.
define add_workload_linux
# Download files
build/linux-workloads/$(1)/download/sentinel: $$(shell find $$(abspath workloads/linux/$(1)) -iname 'links.txt')
	mkdir -p build/linux-workloads/$(1)/
	bash scripts/download-files.sh workloads/linux/$(1) build/linux-workloads/$(1)/download

# Build and pack workload
build/linux-workloads/$(1)/rootfs-vars.$(LINUX_ROOTFS_BUILD_VARS_HASH).stamp:
	mkdir -p "$$(@D)"
	rm -f "$$(@D)"/rootfs-vars.*.stamp
	touch "$$@"

# Keep an unmodified application tree for changes to the launch declaration.
build/linux-workloads/$(1)/rootfs.cpio: $(WORKLOAD_MULTIHART_INPUTS)
ifeq ($(call linux_build_output,$(1)),common.stamp)
build/linux-workloads/$(1)/rootfs.cpio: build/linux-workloads/$(1)/common.stamp workloads/linux/$(1)/multihart.conf
	bash scripts/build-workload-linux.sh workloads/linux/$(1) $$(@D) --package
endif

build/linux-workloads/$(1)/$(call linux_build_output,$(1)): \
		$$(shell find $$(abspath workloads/linux/$(1)) ! -path $$(abspath workloads/linux/$(1)/multihart.conf)) $(TOOLCHAIN_WRAPPER) \
		build/linux-workloads/$(1)/download/sentinel scripts/build-workload-linux.sh build/linux-workloads/$(1)/rootfs-vars.$(LINUX_ROOTFS_BUILD_VARS_HASH).stamp
	CROSS_COMPILE="$$(abspath $(BUILDROOT_DIR)/output/host/bin)/riscv64-linux-" \
	SYSROOT_DIR="$$(abspath $(BUILDROOT_DIR)/output/staging)" \
	BUILDROOT_DIR="$$(abspath $(BUILDROOT_DIR))" \
	MULTIHART="$$(MULTIHART)" \
	HARTS="$$(HARTS)" \
	bash scripts/build-workload-linux.sh workloads/linux/$(1) $$(@D) $$(if $$(filter common.stamp,$$(@F)),--stage)

# Build all-in-one firmware
LINUX_FIRMWARE_VARS_STAMP_$(1) := build/linux-workloads/$(1)/firmware-vars.$(call linux_firmware_vars_hash,$(2)).stamp
$$(LINUX_FIRMWARE_VARS_STAMP_$(1)):
	mkdir -p "$$(@D)"
	rm -f "$$(@D)"/firmware-vars.*.stamp
	touch "$$@"

build/linux-workloads/$(1)/$(LINUX_FIRMWARE_FILENAME): $(GCPT_DTS_SOURCES) $(GCPT_BIN) scripts/build-sbi.sh scripts/dts-config.sh scripts/build-firmware-linux.sh build/linux-workloads/$(1)/rootfs.cpio $(LINUX_IMAGE) $(SBI_BIN) $$(LINUX_FIRMWARE_VARS_STAMP_$(1))
	CROSS_COMPILE="$$(abspath $(BUILDROOT_DIR)/output/host/bin)/riscv64-linux-" \
	DTC="$$(abspath $(BUILDROOT_DIR)/output/host/bin)/dtc" \
	DEFAULT_DTB="$(or $(LINUX_DEFAULT_DTB),$(2))" \
	FIRMWARE_OUTPUT="$$(abspath $$@)" \
	MULTIHART="$$(MULTIHART)" \
	HARTS="$$(HARTS)" \
	bash scripts/build-firmware-linux.sh $(GCPT_BIN) $(SBI_BUILD_DIR) $(DTS_DIR) $(LINUX_IMAGE) build/linux-workloads/$(1)

linux/$(1): build/linux-workloads/$(1)/$(LINUX_FIRMWARE_FILENAME)

WORKLOAD_PHONY_TARGETS += linux/$(1)
WORKLOAD_DIRS += build/linux-workloads/$(1)
WORKLOADS_LINUX += build/linux-workloads/$(1)/$(LINUX_FIRMWARE_FILENAME)
ROOTFS += build/linux-workloads/$(1)/rootfs.cpio
DT_DIRS += build/linux-workloads/$(1)/dt
TARFLAGS += --transform='s|^build/linux-workloads/$(1)|workloads/linux/$(1)|'
endef

define add_workload_am
# Download files
build/am-workloads/$(1)/download/sentinel: $$(shell find $$(abspath workloads/am/$(1)) -iname 'links.txt')
	mkdir -p build/am-workloads/$(1)/
	bash scripts/download-files.sh workloads/am/$(1) build/am-workloads/$(1)/download

# Build and pack workload
build/am-workloads/$(1)/sentinel: $$(shell find $$(abspath workloads/am/$(1))) $(TOOLCHAIN_WRAPPER) build/am-workloads/$(1)/download/sentinel scripts/build-workload-am.sh
	CROSS_COMPILE="$$(abspath $(BUILDROOT_DIR)/output/host/bin)/riscv64-linux-" \
	SYSROOT_DIR="$$(abspath $(BUILDROOT_DIR)/output/staging)" \
	ARCH="$(ARCH)" \
	CPPFLAGS="$(CPPFLAGS)" \
	bash scripts/build-workload-am.sh workloads/am/$(1) build/am-workloads/$(1) nexus-am

am/$(1): build/am-workloads/$(1)/sentinel

WORKLOAD_PHONY_TARGETS += am/$(1)
WORKLOAD_DIRS += build/am-workloads/$(1)
WORKLOADS_AM += build/am-workloads/$(1)/package
WORKLOADS_AM_SENTINEL += build/am-workloads/$(1)/sentinel
TARFLAGS += --transform='s|^build/am-workloads/$(1)/package|workloads/am/$(1)|'
endef

# Auto-register simple workloads. Workloads that need custom targets can place
# a rules.mk in their own directory and manage their rules there.
LINUX_WORKLOAD_RULE_DIRS := $(patsubst workloads/linux/%/rules.mk,%,$(wildcard workloads/linux/*/rules.mk))
AM_WORKLOAD_RULE_DIRS := $(patsubst workloads/am/%/rules.mk,%,$(wildcard workloads/am/*/rules.mk))
LINUX_WORKLOAD_DIRS := $(patsubst workloads/linux/%/build.sh,%,$(wildcard workloads/linux/*/build.sh))
AM_WORKLOAD_DIRS := $(patsubst workloads/am/%/build.sh,%,$(wildcard workloads/am/*/build.sh))
LINUX_GENERIC_WORKLOADS := $(sort $(filter-out $(LINUX_WORKLOAD_RULE_DIRS),$(LINUX_WORKLOAD_DIRS)))
AM_GENERIC_WORKLOADS := $(sort $(filter-out $(AM_WORKLOAD_RULE_DIRS),$(AM_WORKLOAD_DIRS)))
# QEMU support covers the Linux workloads with QEMU-compatible firmware flows.
QEMU_SUPPORTED_LINUX_WORKLOADS := coremark spec2006 spec2017 $(patsubst workloads/linux/%/multihart.conf,%,$(wildcard workloads/linux/*/multihart.conf))
LINUX_ENABLED_GENERIC_WORKLOADS := $(if $(filter qemu,$(PLATFORM)),$(filter $(QEMU_SUPPORTED_LINUX_WORKLOADS),$(LINUX_GENERIC_WORKLOADS)),$(LINUX_GENERIC_WORKLOADS))
LINUX_WORKLOAD_RULE_FILES := $(if $(filter qemu,$(PLATFORM)),$(wildcard $(foreach workload,$(QEMU_SUPPORTED_LINUX_WORKLOADS),workloads/linux/$(workload)/rules.mk)),$(wildcard workloads/linux/*/rules.mk))

$(foreach workload,$(LINUX_ENABLED_GENERIC_WORKLOADS),$(eval $(call add_workload_linux,$(workload))))
$(foreach workload,$(AM_GENERIC_WORKLOADS),$(eval $(call add_workload_am,$(workload))))

# Include workload-specific make rules. A workload can add its own targets by
# placing rules.mk under its workload directory.
-include $(LINUX_WORKLOAD_RULE_FILES)
-include $(wildcard workloads/am/*/rules.mk)

# Pack all workloads
build/workloads.tar.zstd: $(WORKLOADS_LINUX) $(WORKLOADS_AM_SENTINEL)
	tar -c $(WORKLOADS_LINUX) $(ROOTFS) $(DT_DIRS) $(WORKLOADS_AM) $(TARFLAGS) | zstd -f -3 -T0 -o build/workloads.tar.zstd

# PHONY targets

init:
	git submodule update --init --recursive

# Prepare buildroot toolchain
prepare-sdk: $(TOOLCHAIN_WRAPPER)

# Download all source files needed by buildroot
source: $(BUILDROOT_DIR)/Makefile
	make -C $(BUILDROOT_DIR) BR2_EXTERNAL=$(abspath br2-external) $(BUILDROOT_DEFCONFIG)
	make -C $(BUILDROOT_DIR) BR2_EXTERNAL=$(abspath br2-external) source

# Build all all-in-one firmware images
workloads: $(WORKLOADS_LINUX) $(WORKLOADS_AM_SENTINEL)

# Build all rootfs
rootfs: $(ROOTFS)

# Pack images and rootfs
tarball: build/workloads.tar.zstd

# Remove the buildroot outputs (toolchain, stageing files and output files for building the kernel)
clean-kernel:
	rm -rf $(BUILDROOT_DIR)/output

# Remove all built workloads
clean-workloads:
	rm -rf $(WORKLOAD_DIRS) build/workloads.tar.zstd build/rootfs.tar.zstd

.PHONY: all $(WORKLOAD_PHONY_TARGETS) init prepare-sdk source workloads rootfs tarball clean-kernel clean-workloads print-buildroot-version
