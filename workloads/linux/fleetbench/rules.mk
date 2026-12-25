FLEETBENCH_WORKLOAD_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
FLEETBENCH_REPO_ROOT := $(abspath $(FLEETBENCH_WORKLOAD_DIR)/../../..)
FLEETBENCH_SCRIPTS_DIR := $(FLEETBENCH_REPO_ROOT)/scripts
include $(FLEETBENCH_SCRIPTS_DIR)/workload-multihart.mk
FLEETBENCH_DTS_DIR := $(FLEETBENCH_REPO_ROOT)/build/generated-dts
FLEETBENCH_BUILD_DIR ?= $(FLEETBENCH_REPO_ROOT)/build/linux-workloads/fleetbench
FLEETBENCH_IMAGE_DIR ?= $(FLEETBENCH_REPO_ROOT)/build/images/fleetbench
FLEETBENCH_CASES := proto swissmap tcmalloc stl-cord

# Follow the common Linux workload convention. Profiling remains enabled by
# default; set PROFILING=0 (or FLEETBENCH_PROFILING=0) to omit the begin marker.
FLEETBENCH_PROFILING ?= $(if $(PROFILING),$(PROFILING),1)
FLEETBENCH_WARMUP_ITERS ?=
FLEETBENCH_MEASURE_ITERS ?=
FLEETBENCH_COLD_BATCHES ?=

# Steady-state iteration counts. SwissMap's measurement primary loop is hot
# batches paired with FLEETBENCH_COLD_BATCHES cold batches.
FLEETBENCH_DEFAULT_WARMUP_proto := 2
FLEETBENCH_DEFAULT_MEASURE_proto := 29
FLEETBENCH_DEFAULT_WARMUP_swissmap := 1
FLEETBENCH_DEFAULT_MEASURE_swissmap := 42
FLEETBENCH_DEFAULT_COLD_swissmap := 134000
FLEETBENCH_DEFAULT_WARMUP_tcmalloc := 2
FLEETBENCH_DEFAULT_MEASURE_tcmalloc := 176
FLEETBENCH_DEFAULT_WARMUP_stl-cord := 32
FLEETBENCH_DEFAULT_MEASURE_stl-cord := 100000

FLEETBENCH_DEFAULT_DTB ?= $(call workload_default_dtb,xiangshan-fpga-noAIA-mem8g-novec)
FLEETBENCH_DTB_MIN_MEMORY_BYTES ?= 8589934592
FLEETBENCH_BUILDROOT_DIR ?= $(abspath $(if $(BUILDROOT_DIR),$(BUILDROOT_DIR),$(FLEETBENCH_REPO_ROOT)/build/buildroot))
FLEETBENCH_CROSS_COMPILE ?= $(if $(CROSS_COMPILE),$(CROSS_COMPILE),$(FLEETBENCH_BUILDROOT_DIR)/output/host/bin/riscv64-linux-)
# In a cold tree, the Buildroot toolchain wrapper must be built before the
# shared Fleetbench build runs. Do not pull in the local Buildroot toolchain
# when an external CROSS_COMPILE or FLEETBENCH_BUILDROOT_DIR is selected.
FLEETBENCH_TOOLCHAIN_WRAPPER_DEP :=
ifeq ($(strip $(CROSS_COMPILE)),)
ifeq ($(filter command line environment,$(origin FLEETBENCH_CROSS_COMPILE)),)
ifneq ($(strip $(BUILDROOT_DIR)),)
ifeq ($(abspath $(FLEETBENCH_BUILDROOT_DIR)),$(abspath $(BUILDROOT_DIR)))
FLEETBENCH_TOOLCHAIN_WRAPPER_DEP := $(TOOLCHAIN_WRAPPER)
endif
endif
endif
endif
FLEETBENCH_LINUX_IMAGE ?= $(if $(LINUX_IMAGE),$(LINUX_IMAGE),$(FLEETBENCH_BUILDROOT_DIR)/output/images/Image)
FLEETBENCH_GCPT_BIN ?= $(WORKLOAD_GCPT_BIN)
FLEETBENCH_SBI_BUILD_DIR ?= $(WORKLOAD_SBI_BUILD_DIR)
FLEETBENCH_SBI_BIN ?= $(if $(SBI_BIN),$(SBI_BIN),$(FLEETBENCH_SBI_BUILD_DIR)/build/platform/generic/firmware/fw_jump.bin)
FLEETBENCH_SYSROOT_DIR ?= $(SYSROOT_DIR)
FLEETBENCH_MARCH ?= rv64gc_zba_zbb_zbc_zbs
FLEETBENCH_MABI ?= lp64d
FLEETBENCH_OPT_FLAGS ?= -O3 -fno-tree-vectorize
FLEETBENCH_DTC ?= $(FLEETBENCH_BUILDROOT_DIR)/output/host/bin/dtc
FLEETBENCH_COMMON_STAMP := $(FLEETBENCH_BUILD_DIR)/common.stamp
FLEETBENCH_PACKAGE_HELPER := $(FLEETBENCH_WORKLOAD_DIR)/package-case.sh
FLEETBENCH_INITTAB := $(FLEETBENCH_WORKLOAD_DIR)/inittab
FLEETBENCH_DTS_SOURCES := $(FLEETBENCH_REPO_ROOT)/dts/generate-nemu-board-dts.py $(FLEETBENCH_REPO_ROOT)/dts/generate-workload-builder-dts.py \
	$(FLEETBENCH_REPO_ROOT)/dts/DTSGen.py $(FLEETBENCH_REPO_ROOT)/dts/workload-builder-profiles.json \
	$(wildcard $(FLEETBENCH_REPO_ROOT)/dts/$(FLEETBENCH_DEFAULT_DTB).dts.in)
FLEETBENCH_NON_COMMON_INPUTS := $(FLEETBENCH_WORKLOAD_DIR)/multihart.conf \
	$(FLEETBENCH_WORKLOAD_DIR)/README.md $(FLEETBENCH_WORKLOAD_DIR)/links.txt $(FLEETBENCH_WORKLOAD_DIR)/rules.mk $(FLEETBENCH_PACKAGE_HELPER) $(FLEETBENCH_INITTAB)
FLEETBENCH_COMMON_INPUTS := $(filter-out $(FLEETBENCH_NON_COMMON_INPUTS),$(shell find $(FLEETBENCH_WORKLOAD_DIR) -type f 2>/dev/null))
FLEETBENCH_CASE_FIRMWARE := $(foreach case,$(FLEETBENCH_CASES),$(FLEETBENCH_BUILD_DIR)/$(case)/$(LINUX_FIRMWARE_FILENAME))
FLEETBENCH_BUILD_VARS_HASH := $(shell printf '%s\n' 'cross_compile=$(FLEETBENCH_CROSS_COMPILE)' 'sysroot=$(FLEETBENCH_SYSROOT_DIR)' 'march=$(FLEETBENCH_MARCH)' 'mabi=$(FLEETBENCH_MABI)' 'opt_flags=$(FLEETBENCH_OPT_FLAGS)' | sha256sum | cut -d ' ' -f 1)
FLEETBENCH_BUILD_VARS_STAMP := $(FLEETBENCH_BUILD_DIR)/fleetbench-build-vars.$(FLEETBENCH_BUILD_VARS_HASH).stamp
FLEETBENCH_FIRMWARE_VARS_HASH := $(shell printf '%s\n' $(if $(filter 1,$(MULTIHART)),'multihart=1' 'harts=$(HARTS)') 'default_dtb=$(FLEETBENCH_DEFAULT_DTB)' 'dtb_min_memory_bytes=$(FLEETBENCH_DTB_MIN_MEMORY_BYTES)' 'dts_isa_config=$(DTS_ISA_CONFIG)' $(if $(DTS_BOOTARGS),'dts_bootargs=$(DTS_BOOTARGS)') | sha256sum | cut -d ' ' -f 1)
FLEETBENCH_FIRMWARE_VARS_STAMP := $(FLEETBENCH_BUILD_DIR)/fleetbench-firmware-vars.$(FLEETBENCH_FIRMWARE_VARS_HASH).stamp

fleetbench_case_warmup_iters = $(if $(strip $(FLEETBENCH_WARMUP_ITERS)),$(FLEETBENCH_WARMUP_ITERS),$(FLEETBENCH_DEFAULT_WARMUP_$(1)))
fleetbench_case_measure_iters = $(if $(strip $(FLEETBENCH_MEASURE_ITERS)),$(FLEETBENCH_MEASURE_ITERS),$(FLEETBENCH_DEFAULT_MEASURE_$(1)))
fleetbench_case_cold_batches = $(if $(strip $(FLEETBENCH_COLD_BATCHES)),$(FLEETBENCH_COLD_BATCHES),$(FLEETBENCH_DEFAULT_COLD_$(1)))
fleetbench_run_vars_hash = $(shell printf '%s\n' $(if $(WORKLOAD_MULTIHART_VARS),'multihart_config=$(WORKLOAD_MULTIHART_VARS)') 'warmup_iters=$(call fleetbench_case_warmup_iters,$(1))' 'measure_iters=$(call fleetbench_case_measure_iters,$(1))' 'cold_batches=$(call fleetbench_case_cold_batches,$(1))' 'profiling=$(FLEETBENCH_PROFILING)' | sha256sum | cut -d ' ' -f 1)

ifeq ($(filter 0 1,$(FLEETBENCH_PROFILING)),)
$(error FLEETBENCH_PROFILING/PROFILING must be 0 or 1)
endif

WORKLOAD_DIRS += $(FLEETBENCH_BUILD_DIR)

$(FLEETBENCH_BUILD_DIR)/download/sentinel: $(FLEETBENCH_WORKLOAD_DIR)/links.txt $(FLEETBENCH_SCRIPTS_DIR)/download-files.sh
	@mkdir -p "$(@D)"
	@bash "$(FLEETBENCH_SCRIPTS_DIR)/download-files.sh" "$(FLEETBENCH_WORKLOAD_DIR)" "$(FLEETBENCH_BUILD_DIR)/download"

$(FLEETBENCH_BUILD_VARS_STAMP):
	@mkdir -p "$(@D)"
	@rm -f "$(@D)"/fleetbench-build-vars.*.stamp
	@touch "$@"

$(FLEETBENCH_COMMON_STAMP): $(FLEETBENCH_COMMON_INPUTS) $(FLEETBENCH_BUILD_VARS_STAMP) $(FLEETBENCH_BUILD_DIR)/download/sentinel $(FLEETBENCH_SCRIPTS_DIR)/build-workload-linux.sh $(FLEETBENCH_TOOLCHAIN_WRAPPER_DEP)
	@printf '[fleetbench] Building shared Fleetbench binaries\n'
	@MULTIHART=0 WORKLOAD_CPUS= WORKLOAD_RT_POLICY=off CROSS_COMPILE="$(FLEETBENCH_CROSS_COMPILE)" \
	SYSROOT_DIR="$(FLEETBENCH_SYSROOT_DIR)" \
	FLEETBENCH_MARCH="$(FLEETBENCH_MARCH)" \
	FLEETBENCH_MABI="$(FLEETBENCH_MABI)" \
	FLEETBENCH_OPT_FLAGS="$(FLEETBENCH_OPT_FLAGS)" \
	bash "$(FLEETBENCH_SCRIPTS_DIR)/build-workload-linux.sh" "$(FLEETBENCH_WORKLOAD_DIR)" "$(FLEETBENCH_BUILD_DIR)"
	@touch "$@"

$(FLEETBENCH_FIRMWARE_VARS_STAMP):
	@mkdir -p "$(@D)"
	@rm -f "$(@D)"/fleetbench-firmware-vars.*.stamp
	@touch "$@"

define add_fleetbench_case
$(FLEETBENCH_BUILD_DIR)/$(1)/run-vars.$(call fleetbench_run_vars_hash,$(1)).stamp:
	@mkdir -p "$$(@D)"
	@rm -f "$$(@D)"/run-vars.*.stamp
	@printf '%s\n' \
		"case=$(1)" \
		"warmup_iters=$(call fleetbench_case_warmup_iters,$(1))" \
		"measure_iters=$(call fleetbench_case_measure_iters,$(1))" \
		"cold_batches=$(call fleetbench_case_cold_batches,$(1))" \
		"profiling=$$(FLEETBENCH_PROFILING)" > "$$@"

$(FLEETBENCH_BUILD_DIR)/$(1)/rootfs.cpio: $(WORKLOAD_MULTIHART_INPUTS) $(FLEETBENCH_WORKLOAD_DIR)/multihart.conf \
		$$(FLEETBENCH_COMMON_STAMP) $$(FLEETBENCH_PACKAGE_HELPER) $$(FLEETBENCH_INITTAB) $(FLEETBENCH_BUILD_DIR)/$(1)/run-vars.$(call fleetbench_run_vars_hash,$(1)).stamp
	@printf '[fleetbench] Packaging $(1)\n'
	@bash "$$(FLEETBENCH_PACKAGE_HELPER)" \
		"$$(FLEETBENCH_BUILD_DIR)/package" "$$(FLEETBENCH_BUILD_DIR)/$(1)" "$(1)" \
		"$(call fleetbench_case_warmup_iters,$(1))" "$(call fleetbench_case_measure_iters,$(1))" \
		"$(call fleetbench_case_cold_batches,$(1))" "$$(FLEETBENCH_PROFILING)"

$(FLEETBENCH_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME): $$(FLEETBENCH_DTS_SOURCES) $$(FLEETBENCH_FIRMWARE_VARS_STAMP) $$(FLEETBENCH_GCPT_BIN) $$(FLEETBENCH_SBI_BIN) $$(FLEETBENCH_LINUX_IMAGE) $(FLEETBENCH_BUILD_DIR)/$(1)/rootfs.cpio $$(FLEETBENCH_SCRIPTS_DIR)/build-firmware-linux.sh $$(FLEETBENCH_SCRIPTS_DIR)/dts-config.sh
	@printf '[fleetbench] Assembling firmware for $(1)\n'
	@CROSS_COMPILE="$$(FLEETBENCH_CROSS_COMPILE)" \
	DTC="$$(FLEETBENCH_DTC)" \
	DEFAULT_DTB="$$(FLEETBENCH_DEFAULT_DTB)" \
	DTB_MIN_MEMORY_BYTES="$$(FLEETBENCH_DTB_MIN_MEMORY_BYTES)" \
	FIRMWARE_OUTPUT="$$(abspath $$@)" \
	bash "$$(FLEETBENCH_SCRIPTS_DIR)/build-firmware-linux.sh" \
		"$$(FLEETBENCH_GCPT_BIN)" "$$(FLEETBENCH_SBI_BUILD_DIR)" "$$(FLEETBENCH_DTS_DIR)" \
		"$$(FLEETBENCH_LINUX_IMAGE)" "$(FLEETBENCH_BUILD_DIR)/$(1)"

linux/fleetbench-$(1): $(FLEETBENCH_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME)

$(FLEETBENCH_IMAGE_DIR)/bin/$(1).$(LINUX_FIRMWARE_FILENAME): $(FLEETBENCH_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME)
	@mkdir -p "$$(@D)"
	@cp "$$<" "$$@"

WORKLOAD_PHONY_TARGETS += linux/fleetbench-$(1)
endef

$(foreach case,$(FLEETBENCH_CASES),$(eval $(call add_fleetbench_case,$(case))))

linux/fleetbench: $(FLEETBENCH_CASE_FIRMWARE)

fleetbench-list:
	@echo $(FLEETBENCH_CASES)

fleetbench-images: $(foreach case,$(FLEETBENCH_CASES),$(FLEETBENCH_IMAGE_DIR)/bin/$(case).$(LINUX_FIRMWARE_FILENAME))
	@printf '[fleetbench] Output written to %s\n' "$(FLEETBENCH_IMAGE_DIR)"

WORKLOAD_PHONY_TARGETS += linux/fleetbench
.PHONY: fleetbench-list fleetbench-images
