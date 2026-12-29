POSTGRES_BENCHBASE_WORKLOAD_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
POSTGRES_BENCHBASE_REPO_ROOT := $(abspath $(POSTGRES_BENCHBASE_WORKLOAD_DIR)/../../..)
POSTGRES_BENCHBASE_SCRIPTS_DIR := $(POSTGRES_BENCHBASE_REPO_ROOT)/scripts
include $(POSTGRES_BENCHBASE_SCRIPTS_DIR)/workload-multihart.mk

# This suite is a deterministic single-hart count-driven workload. Suite
# parameter validation is deferred to postgres-benchbase-check-params so that
# including this rules.mk never rejects unrelated workloads during parsing.

POSTGRES_BENCHBASE_DTS_DIR := $(POSTGRES_BENCHBASE_REPO_ROOT)/build/generated-dts
POSTGRES_BENCHBASE_BUILD_DIR ?= $(POSTGRES_BENCHBASE_REPO_ROOT)/build/linux-workloads/postgres-benchbase
POSTGRES_BENCHBASE_IMAGE_DIR ?= $(POSTGRES_BENCHBASE_REPO_ROOT)/build/images/postgres-benchbase
POSTGRES_BENCHBASE_CASES := smallbank sibench twitter ycsb
# Per-case scale and quickack defaults live in gen_benchbase_xml.py. Non-empty
# values below override the defaults for every case.
POSTGRES_BENCHBASE_WARMUP_TXNS ?= 1000
POSTGRES_BENCHBASE_ROI_TXNS ?= 1000
POSTGRES_BENCHBASE_SCALE ?=
POSTGRES_BENCHBASE_SEED ?= 20261226
POSTGRES_BENCHBASE_LO_QUICKACK ?=
# Follow the common Linux workload convention. Profiling remains enabled by
# default; set PROFILING=0 (or POSTGRES_BENCHBASE_PROFILING=0) to omit the
# begin marker (nemu-trap 257) while still emitting the final GOOD TRAP.
POSTGRES_BENCHBASE_PROFILING ?= $(if $(PROFILING),$(PROFILING),1)
POSTGRES_BENCHBASE_DIST_TGZ ?=
POSTGRES_BENCHBASE_SEED_TAR ?=
POSTGRES_BENCHBASE_DEFAULT_DTB ?= $(call workload_default_dtb,xiangshan-fpga-noAIA-mem16g-novec)
POSTGRES_BENCHBASE_DTB_MIN_MEMORY_BYTES ?= 17179869184
POSTGRES_BENCHBASE_BUILDROOT_DIR ?= $(if $(BUILDROOT_DIR),$(BUILDROOT_DIR),$(POSTGRES_BENCHBASE_REPO_ROOT)/build/buildroot)
POSTGRES_BENCHBASE_LINUX_IMAGE ?= $(if $(LINUX_IMAGE),$(LINUX_IMAGE),$(POSTGRES_BENCHBASE_BUILDROOT_DIR)/output/images/Image)
POSTGRES_BENCHBASE_GCPT_BIN ?= $(WORKLOAD_GCPT_BIN)
POSTGRES_BENCHBASE_SBI_BUILD_DIR ?= $(WORKLOAD_SBI_BUILD_DIR)
POSTGRES_BENCHBASE_SBI_BIN ?= $(if $(SBI_BIN),$(SBI_BIN),$(POSTGRES_BENCHBASE_SBI_BUILD_DIR)/build/platform/generic/firmware/fw_jump.bin)
POSTGRES_BENCHBASE_CROSS_COMPILE ?= $(if $(CROSS_COMPILE),$(CROSS_COMPILE),$(POSTGRES_BENCHBASE_BUILDROOT_DIR)/output/host/bin/riscv64-linux-)
POSTGRES_BENCHBASE_DTC ?= $(if $(DTC),$(DTC),$(POSTGRES_BENCHBASE_BUILDROOT_DIR)/output/host/bin/dtc)
POSTGRES_BENCHBASE_COMMON_STAMP := $(POSTGRES_BENCHBASE_BUILD_DIR)/common.stamp
POSTGRES_BENCHBASE_COMMON_ARCHIVE := $(POSTGRES_BENCHBASE_BUILD_DIR)/common-package.tar
POSTGRES_BENCHBASE_PACKAGE_HELPER := $(POSTGRES_BENCHBASE_WORKLOAD_DIR)/package-case.sh
POSTGRES_BENCHBASE_XML_GENERATOR := $(POSTGRES_BENCHBASE_WORKLOAD_DIR)/gen_benchbase_xml.py
POSTGRES_BENCHBASE_DTS_SOURCES := $(POSTGRES_BENCHBASE_REPO_ROOT)/dts/generate-nemu-board-dts.py $(POSTGRES_BENCHBASE_REPO_ROOT)/dts/generate-workload-builder-dts.py \
	$(POSTGRES_BENCHBASE_REPO_ROOT)/dts/DTSGen.py $(POSTGRES_BENCHBASE_REPO_ROOT)/dts/workload-builder-profiles.json \
	$(wildcard $(POSTGRES_BENCHBASE_REPO_ROOT)/dts/$(POSTGRES_BENCHBASE_DEFAULT_DTB).dts.in)
POSTGRES_BENCHBASE_NON_COMMON_INPUTS := $(POSTGRES_BENCHBASE_WORKLOAD_DIR)/package-case.sh \
	$(POSTGRES_BENCHBASE_WORKLOAD_DIR)/gen_benchbase_xml.py \
	$(POSTGRES_BENCHBASE_WORKLOAD_DIR)/README.md $(POSTGRES_BENCHBASE_WORKLOAD_DIR)/links.txt \
	$(POSTGRES_BENCHBASE_WORKLOAD_DIR)/rules.mk
POSTGRES_BENCHBASE_COMMON_INPUTS := $(filter-out $(POSTGRES_BENCHBASE_NON_COMMON_INPUTS),$(shell find $(POSTGRES_BENCHBASE_WORKLOAD_DIR) -type f 2>/dev/null))
POSTGRES_BENCHBASE_DIST_TGZ_ABS := $(if $(strip $(POSTGRES_BENCHBASE_DIST_TGZ)),$(abspath $(POSTGRES_BENCHBASE_DIST_TGZ)),)
POSTGRES_BENCHBASE_SEED_TAR_ABS := $(if $(strip $(POSTGRES_BENCHBASE_SEED_TAR)),$(abspath $(POSTGRES_BENCHBASE_SEED_TAR)),)
POSTGRES_BENCHBASE_CASE_FIRMWARE := $(foreach case,$(POSTGRES_BENCHBASE_CASES),$(POSTGRES_BENCHBASE_BUILD_DIR)/$(case)/$(LINUX_FIRMWARE_FILENAME))
POSTGRES_BENCHBASE_FIRMWARE_INPUTS := $(POSTGRES_BENCHBASE_GCPT_BIN) $(POSTGRES_BENCHBASE_SBI_BIN) $(POSTGRES_BENCHBASE_LINUX_IMAGE) \
	$(POSTGRES_BENCHBASE_SCRIPTS_DIR)/build-firmware-linux.sh $(POSTGRES_BENCHBASE_SCRIPTS_DIR)/dts-config.sh
# Content SHA-256 fingerprints (empty placeholder when unset or missing) so
# replacing a prebuilt archive with identical size/second timestamp still
# invalidates the cached runtime and firmware stamps.
POSTGRES_BENCHBASE_DIST_TGZ_SHA256 := $(shell if [ -n "$(POSTGRES_BENCHBASE_DIST_TGZ_ABS)" ] && [ -f "$(POSTGRES_BENCHBASE_DIST_TGZ_ABS)" ]; then sha256sum "$(POSTGRES_BENCHBASE_DIST_TGZ_ABS)" 2>/dev/null | cut -d ' ' -f 1; fi)
POSTGRES_BENCHBASE_SEED_TAR_SHA256 := $(shell if [ -n "$(POSTGRES_BENCHBASE_SEED_TAR_ABS)" ] && [ -f "$(POSTGRES_BENCHBASE_SEED_TAR_ABS)" ]; then sha256sum "$(POSTGRES_BENCHBASE_SEED_TAR_ABS)" 2>/dev/null | cut -d ' ' -f 1; fi)
POSTGRES_BENCHBASE_BUILD_VARS_HASH := $(shell printf '%s\n' 'cross_compile=$(POSTGRES_BENCHBASE_CROSS_COMPILE)' 'dist_tgz=$(POSTGRES_BENCHBASE_DIST_TGZ_ABS):$(POSTGRES_BENCHBASE_DIST_TGZ_SHA256)' 'seed_tar=$(POSTGRES_BENCHBASE_SEED_TAR_ABS):$(POSTGRES_BENCHBASE_SEED_TAR_SHA256)' 'random_seed=$(POSTGRES_BENCHBASE_SEED)' | sha256sum | cut -d ' ' -f 1)
POSTGRES_BENCHBASE_BUILD_VARS_STAMP := $(POSTGRES_BENCHBASE_BUILD_DIR)/postgres-benchbase-build-vars.$(POSTGRES_BENCHBASE_BUILD_VARS_HASH).stamp
# In a cold tree the default Buildroot cross compiler must exist before build.sh
# compiles nemu-trap; explicit external toolchain overrides skip this dependency.
POSTGRES_BENCHBASE_DEFAULT_TOOLCHAIN_DEP :=
ifeq ($(strip $(CROSS_COMPILE)),)
ifeq ($(origin POSTGRES_BENCHBASE_CROSS_COMPILE),file)
ifeq ($(abspath $(POSTGRES_BENCHBASE_BUILDROOT_DIR)),$(abspath $(BUILDROOT_DIR)))
ifneq ($(strip $(TOOLCHAIN_WRAPPER)),)
POSTGRES_BENCHBASE_DEFAULT_TOOLCHAIN_DEP := $(TOOLCHAIN_WRAPPER)
endif
endif
endif
endif
POSTGRES_BENCHBASE_FIRMWARE_VARS_HASH := $(shell printf '%s\n' 'default_dtb=$(POSTGRES_BENCHBASE_DEFAULT_DTB)' 'dts_isa_config=$(DTS_ISA_CONFIG)' $(if $(DTS_BOOTARGS),'dts_bootargs=$(DTS_BOOTARGS)') 'dtb_min_memory_bytes=$(POSTGRES_BENCHBASE_DTB_MIN_MEMORY_BYTES)' 'linux_image=$(POSTGRES_BENCHBASE_LINUX_IMAGE)' 'gcpt_bin=$(POSTGRES_BENCHBASE_GCPT_BIN)' 'sbi_bin=$(POSTGRES_BENCHBASE_SBI_BIN)' 'dtc=$(POSTGRES_BENCHBASE_DTC)' | sha256sum | cut -d ' ' -f 1)
POSTGRES_BENCHBASE_FIRMWARE_VARS_STAMP := $(POSTGRES_BENCHBASE_BUILD_DIR)/postgres-benchbase-firmware-vars.$(POSTGRES_BENCHBASE_FIRMWARE_VARS_HASH).stamp
postgres_benchbase_case_seeded = $(if $(strip $(POSTGRES_BENCHBASE_SEED_TAR_ABS)),1,0)
postgres_benchbase_case_quickack = $(if $(strip $(POSTGRES_BENCHBASE_LO_QUICKACK)),$(POSTGRES_BENCHBASE_LO_QUICKACK),$(if $(filter ycsb,$(1)),1,0))
postgres_benchbase_run_vars_hash = $(shell printf '%s\n' 'case=$(1)' 'warmup_txns=$(POSTGRES_BENCHBASE_WARMUP_TXNS)' 'roi_txns=$(POSTGRES_BENCHBASE_ROI_TXNS)' 'scale=$(POSTGRES_BENCHBASE_SCALE)' 'profiling=$(POSTGRES_BENCHBASE_PROFILING)' 'seeded=$(call postgres_benchbase_case_seeded,$(1))' 'lo_quickack=$(call postgres_benchbase_case_quickack,$(1))' 'random_seed=$(POSTGRES_BENCHBASE_SEED)' | sha256sum | cut -d ' ' -f 1)

# Evaluated lazily when a PostgreSQL target's order-only prerequisite runs (and
# also during make -n recipe expansion), so other workloads never see these
# errors during Makefile parsing.
postgres_benchbase_is_positive_int = $(shell printf '%s' '$(1)' | grep -Eq '^[1-9][0-9]*$$' && echo 1)
postgres_benchbase_seed_in_range = $(shell printf '%s' '$(1)' | grep -Eq '^[0-9]+$$' && printf '%s' '$(1)' | awk '{ exit !($$1 + 0 <= 2147483647) }' && echo 1)

.PHONY: postgres-benchbase-check-params
postgres-benchbase-check-params:
	$(if $(filter 1,$(MULTIHART)),$(error postgres-benchbase supports single-hart builds only; MULTIHART=1 is not supported))
	$(if $(strip $(WORKLOAD_CPUS)),$(error postgres-benchbase does not support WORKLOAD_CPUS; use single-hart builds without affinity policy))
	$(if $(filter-out off,$(WORKLOAD_RT_POLICY)),$(error postgres-benchbase does not support WORKLOAD_RT_POLICY; use WORKLOAD_RT_POLICY=off))
	$(if $(filter 0 1,$(POSTGRES_BENCHBASE_PROFILING)),,$(error POSTGRES_BENCHBASE_PROFILING/PROFILING must be 0 or 1))
	$(if $(filter 0 1,$(if $(strip $(POSTGRES_BENCHBASE_LO_QUICKACK)),$(POSTGRES_BENCHBASE_LO_QUICKACK),0)),,$(error POSTGRES_BENCHBASE_LO_QUICKACK must be 0, 1, or empty))
	$(if $(call postgres_benchbase_is_positive_int,$(POSTGRES_BENCHBASE_WARMUP_TXNS)),,$(error POSTGRES_BENCHBASE_WARMUP_TXNS must be a positive integer))
	$(if $(call postgres_benchbase_is_positive_int,$(POSTGRES_BENCHBASE_ROI_TXNS)),,$(error POSTGRES_BENCHBASE_ROI_TXNS must be a positive integer))
	$(if $(call postgres_benchbase_seed_in_range,$(POSTGRES_BENCHBASE_SEED)),,$(error POSTGRES_BENCHBASE_SEED must be an integer in the range 0..2147483647))
	@:

WORKLOAD_DIRS += $(POSTGRES_BENCHBASE_BUILD_DIR)

$(POSTGRES_BENCHBASE_BUILD_DIR)/download/sentinel: | postgres-benchbase-check-params
$(POSTGRES_BENCHBASE_BUILD_DIR)/download/sentinel: $(POSTGRES_BENCHBASE_WORKLOAD_DIR)/links.txt $(POSTGRES_BENCHBASE_SCRIPTS_DIR)/download-files.sh
	@mkdir -p "$(@D)"
	@bash "$(POSTGRES_BENCHBASE_SCRIPTS_DIR)/download-files.sh" "$(POSTGRES_BENCHBASE_WORKLOAD_DIR)" "$(POSTGRES_BENCHBASE_BUILD_DIR)/download"

$(POSTGRES_BENCHBASE_BUILD_VARS_STAMP): | postgres-benchbase-check-params
	@mkdir -p "$(@D)"
	@rm -f "$(@D)"/postgres-benchbase-build-vars.*.stamp
	@touch "$@"

$(POSTGRES_BENCHBASE_COMMON_STAMP): | postgres-benchbase-check-params
$(POSTGRES_BENCHBASE_COMMON_STAMP): $(POSTGRES_BENCHBASE_COMMON_INPUTS) $(POSTGRES_BENCHBASE_BUILD_VARS_STAMP) $(POSTGRES_BENCHBASE_BUILD_DIR)/download/sentinel $(POSTGRES_BENCHBASE_DEFAULT_TOOLCHAIN_DEP)
	@printf '[postgres-benchbase] Building shared PostgreSQL 17 + OpenJDK 21 runtime and BenchBase\n'
	@WORKLOAD_DIR="$(POSTGRES_BENCHBASE_WORKLOAD_DIR)" \
	WORKLOAD_BUILD_DIR="$(POSTGRES_BENCHBASE_BUILD_DIR)" \
	DOWNLOAD_DIR="$(POSTGRES_BENCHBASE_BUILD_DIR)/download" \
	COMMON_ARCHIVE="$(POSTGRES_BENCHBASE_COMMON_ARCHIVE)" \
	CROSS_COMPILE="$(POSTGRES_BENCHBASE_CROSS_COMPILE)" \
	POSTGRES_BENCHBASE_DIST_TGZ="$(POSTGRES_BENCHBASE_DIST_TGZ_ABS)" \
	POSTGRES_BENCHBASE_SEED_TAR="$(POSTGRES_BENCHBASE_SEED_TAR_ABS)" \
	POSTGRES_BENCHBASE_SEED="$(POSTGRES_BENCHBASE_SEED)" \
	bash "$(POSTGRES_BENCHBASE_WORKLOAD_DIR)/build.sh"
	@touch "$@"

$(POSTGRES_BENCHBASE_FIRMWARE_VARS_STAMP): | postgres-benchbase-check-params
	@mkdir -p "$(@D)"
	@rm -f "$(@D)"/postgres-benchbase-firmware-vars.*.stamp
	@touch "$@"

define add_postgres_benchbase_case
$(POSTGRES_BENCHBASE_BUILD_DIR)/$(1)/run-vars.$(call postgres_benchbase_run_vars_hash,$(1)).stamp: | postgres-benchbase-check-params
	@mkdir -p "$$(@D)"
	@rm -f "$$(@D)"/run-vars.*.stamp
	@printf '%s\n' \
		'case=$(1)' \
		'warmup_txns=$$(POSTGRES_BENCHBASE_WARMUP_TXNS)' \
		'roi_txns=$$(POSTGRES_BENCHBASE_ROI_TXNS)' \
		'scale=$$(POSTGRES_BENCHBASE_SCALE)' \
		'profiling=$$(POSTGRES_BENCHBASE_PROFILING)' \
		'seeded=$$(call postgres_benchbase_case_seeded,$(1))' \
		'lo_quickack=$$(call postgres_benchbase_case_quickack,$(1))' \
		'random_seed=$$(POSTGRES_BENCHBASE_SEED)' > "$$@"

$(POSTGRES_BENCHBASE_BUILD_DIR)/$(1)/rootfs.cpio: | postgres-benchbase-check-params
$(POSTGRES_BENCHBASE_BUILD_DIR)/$(1)/rootfs.cpio: $$(POSTGRES_BENCHBASE_COMMON_STAMP) \
		$$(POSTGRES_BENCHBASE_PACKAGE_HELPER) $$(POSTGRES_BENCHBASE_XML_GENERATOR) \
		$(POSTGRES_BENCHBASE_BUILD_DIR)/$(1)/run-vars.$(call postgres_benchbase_run_vars_hash,$(1)).stamp
	@printf '[postgres-benchbase] Packaging $(1)\n'
	@bash "$$(POSTGRES_BENCHBASE_PACKAGE_HELPER)" \
		"$$(POSTGRES_BENCHBASE_COMMON_ARCHIVE)" "$$(POSTGRES_BENCHBASE_BUILD_DIR)/$(1)" "$(1)" \
		"$$(POSTGRES_BENCHBASE_WARMUP_TXNS)" "$$(POSTGRES_BENCHBASE_ROI_TXNS)" "$$(POSTGRES_BENCHBASE_SCALE)" \
		"$$(POSTGRES_BENCHBASE_PROFILING)" "$$(call postgres_benchbase_case_seeded,$(1))" \
		"$$(call postgres_benchbase_case_quickack,$(1))" "$$(POSTGRES_BENCHBASE_SEED)"

$(POSTGRES_BENCHBASE_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME): | postgres-benchbase-check-params
$(POSTGRES_BENCHBASE_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME): $$(POSTGRES_BENCHBASE_DTS_SOURCES) $$(POSTGRES_BENCHBASE_FIRMWARE_VARS_STAMP) $$(POSTGRES_BENCHBASE_FIRMWARE_INPUTS) $(POSTGRES_BENCHBASE_BUILD_DIR)/$(1)/rootfs.cpio
	@printf '[postgres-benchbase] Assembling firmware for $(1)\n'
	@mkdir -p "$$(POSTGRES_BENCHBASE_BUILD_DIR)/$(1)/sbi/build/platform/generic/firmware"
	@rm -f "$$(POSTGRES_BENCHBASE_BUILD_DIR)/$(1)/sbi/build/platform/generic/firmware/fw_jump.bin"
	@cp "$$(abspath $$(POSTGRES_BENCHBASE_SBI_BIN))" "$$(POSTGRES_BENCHBASE_BUILD_DIR)/$(1)/sbi/build/platform/generic/firmware/fw_jump.bin"
	@CROSS_COMPILE="$$(POSTGRES_BENCHBASE_CROSS_COMPILE)" \
	DTC="$$(POSTGRES_BENCHBASE_DTC)" \
	DEFAULT_DTB="$$(POSTGRES_BENCHBASE_DEFAULT_DTB)" \
	DTB_MIN_MEMORY_BYTES="$$(POSTGRES_BENCHBASE_DTB_MIN_MEMORY_BYTES)" \
	FIRMWARE_OUTPUT="$$(abspath $$@)" \
	bash "$$(POSTGRES_BENCHBASE_SCRIPTS_DIR)/build-firmware-linux.sh" \
		"$$(abspath $$(POSTGRES_BENCHBASE_GCPT_BIN))" "$$(abspath $$(POSTGRES_BENCHBASE_BUILD_DIR)/$(1)/sbi)" "$$(abspath $$(POSTGRES_BENCHBASE_DTS_DIR))" \
		"$$(abspath $$(POSTGRES_BENCHBASE_LINUX_IMAGE))" "$$(abspath $$(POSTGRES_BENCHBASE_BUILD_DIR)/$(1))"

linux/postgres-benchbase-$(1): postgres-benchbase-check-params $(POSTGRES_BENCHBASE_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME)

$$(POSTGRES_BENCHBASE_IMAGE_DIR)/bin/$(1).$(LINUX_FIRMWARE_FILENAME): | postgres-benchbase-check-params
$$(POSTGRES_BENCHBASE_IMAGE_DIR)/bin/$(1).$(LINUX_FIRMWARE_FILENAME): $(POSTGRES_BENCHBASE_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME)
	@mkdir -p "$$(@D)"
	@cp "$$<" "$$@"

WORKLOAD_PHONY_TARGETS += linux/postgres-benchbase-$(1)
endef

$(foreach case,$(POSTGRES_BENCHBASE_CASES),$(eval $(call add_postgres_benchbase_case,$(case))))

linux/postgres-benchbase: postgres-benchbase-check-params $(POSTGRES_BENCHBASE_CASE_FIRMWARE)

postgres-benchbase-list:
	@echo $(POSTGRES_BENCHBASE_CASES)

postgres-benchbase-images: postgres-benchbase-check-params $(foreach case,$(POSTGRES_BENCHBASE_CASES),$(POSTGRES_BENCHBASE_IMAGE_DIR)/bin/$(case).$(LINUX_FIRMWARE_FILENAME))
	@printf '[postgres-benchbase] Output written to %s\n' "$(POSTGRES_BENCHBASE_IMAGE_DIR)"

WORKLOAD_PHONY_TARGETS += linux/postgres-benchbase
.PHONY: postgres-benchbase-list postgres-benchbase-images
