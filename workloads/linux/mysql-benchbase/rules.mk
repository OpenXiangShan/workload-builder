MYSQL_BENCHBASE_WORKLOAD_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
MYSQL_BENCHBASE_REPO_ROOT := $(abspath $(MYSQL_BENCHBASE_WORKLOAD_DIR)/../../..)
MYSQL_BENCHBASE_SCRIPTS_DIR := $(MYSQL_BENCHBASE_REPO_ROOT)/scripts
include $(MYSQL_BENCHBASE_SCRIPTS_DIR)/workload-multihart.mk
# Database-specific partitioning is separate from the generic run policy.
MYSQL_BENCHBASE_SERVER_CPUS ?=
MYSQL_BENCHBASE_CLIENT_CPUS ?=
MYSQL_BENCHBASE_TERMINALS ?=
export MYSQL_BENCHBASE_SERVER_CPUS MYSQL_BENCHBASE_CLIENT_CPUS MYSQL_BENCHBASE_TERMINALS
MYSQL_BENCHBASE_SCHEDULING_VARS = $(if $(strip $(MYSQL_BENCHBASE_SERVER_CPUS)$(MYSQL_BENCHBASE_CLIENT_CPUS)$(MYSQL_BENCHBASE_TERMINALS)),server=$(MYSQL_BENCHBASE_SERVER_CPUS);client=$(MYSQL_BENCHBASE_CLIENT_CPUS);terminals=$(MYSQL_BENCHBASE_TERMINALS))
MYSQL_BENCHBASE_DTS_DIR := $(MYSQL_BENCHBASE_REPO_ROOT)/build/generated-dts
MYSQL_BENCHBASE_BUILD_DIR ?= $(MYSQL_BENCHBASE_REPO_ROOT)/build/linux-workloads/mysql-benchbase
MYSQL_BENCHBASE_IMAGE_DIR ?= $(MYSQL_BENCHBASE_REPO_ROOT)/build/images/mysql-benchbase
MYSQL_BENCHBASE_CASES := tpcc ycsb smallbank sibench tatp twitter voter wikipedia epinions seats
# Per-case warmup/ROI/scale defaults live in gen_benchbase_xml.py. Non-empty
# values below override the defaults for every case.
MYSQL_BENCHBASE_WARMUP_SEC ?=
MYSQL_BENCHBASE_ROI_SEC ?=
MYSQL_BENCHBASE_SCALE ?=
# Follow the common Linux workload convention. Profiling remains enabled by
# default; set PROFILING=0 (or MYSQL_BENCHBASE_PROFILING=0) to omit the begin marker.
MYSQL_BENCHBASE_PROFILING ?= $(if $(PROFILING),$(PROFILING),1)
MYSQL_BENCHBASE_DIST_TGZ ?=
MYSQL_BENCHBASE_SEED_TAR ?=
MYSQL_BENCHBASE_DEFAULT_DTB ?= $(call workload_default_dtb,xiangshan-fpga-noAIA-mem16g-novec)
MYSQL_BENCHBASE_DTB_MIN_MEMORY_BYTES ?= 17179869184
MYSQL_BENCHBASE_BUILDROOT_DIR ?= $(if $(BUILDROOT_DIR),$(BUILDROOT_DIR),$(MYSQL_BENCHBASE_REPO_ROOT)/build/buildroot)
MYSQL_BENCHBASE_LINUX_IMAGE ?= $(if $(LINUX_IMAGE),$(LINUX_IMAGE),$(MYSQL_BENCHBASE_BUILDROOT_DIR)/output/images/Image)
MYSQL_BENCHBASE_GCPT_BIN ?= $(WORKLOAD_GCPT_BIN)
MYSQL_BENCHBASE_SBI_BUILD_DIR ?= $(WORKLOAD_SBI_BUILD_DIR)
MYSQL_BENCHBASE_SBI_BIN ?= $(if $(SBI_BIN),$(SBI_BIN),$(MYSQL_BENCHBASE_SBI_BUILD_DIR)/build/platform/generic/firmware/fw_jump.bin)
MYSQL_BENCHBASE_CROSS_COMPILE ?= $(if $(CROSS_COMPILE),$(CROSS_COMPILE),$(MYSQL_BENCHBASE_BUILDROOT_DIR)/output/host/bin/riscv64-linux-)
MYSQL_BENCHBASE_DTC ?= $(MYSQL_BENCHBASE_BUILDROOT_DIR)/output/host/bin/dtc
MYSQL_BENCHBASE_COMMON_STAMP := $(MYSQL_BENCHBASE_BUILD_DIR)/common.stamp
MYSQL_BENCHBASE_COMMON_ARCHIVE := $(MYSQL_BENCHBASE_BUILD_DIR)/common-package.tar
MYSQL_BENCHBASE_PACKAGE_HELPER := $(MYSQL_BENCHBASE_WORKLOAD_DIR)/package-case.sh
MYSQL_BENCHBASE_XML_GENERATOR := $(MYSQL_BENCHBASE_WORKLOAD_DIR)/gen_benchbase_xml.py
MYSQL_BENCHBASE_DTS_SOURCES := $(MYSQL_BENCHBASE_REPO_ROOT)/dts/generate-nemu-board-dts.py $(MYSQL_BENCHBASE_REPO_ROOT)/dts/generate-workload-builder-dts.py \
	$(MYSQL_BENCHBASE_REPO_ROOT)/dts/DTSGen.py $(MYSQL_BENCHBASE_REPO_ROOT)/dts/workload-builder-profiles.json \
	$(wildcard $(MYSQL_BENCHBASE_REPO_ROOT)/dts/$(MYSQL_BENCHBASE_DEFAULT_DTB).dts.in)
MYSQL_BENCHBASE_NON_COMMON_INPUTS := $(MYSQL_BENCHBASE_WORKLOAD_DIR)/package-scheduling.py \
	$(MYSQL_BENCHBASE_WORKLOAD_DIR)/multihart.conf \
	$(MYSQL_BENCHBASE_WORKLOAD_DIR)/README.md $(MYSQL_BENCHBASE_WORKLOAD_DIR)/links.txt \
	$(MYSQL_BENCHBASE_WORKLOAD_DIR)/rules.mk $(MYSQL_BENCHBASE_PACKAGE_HELPER) $(MYSQL_BENCHBASE_XML_GENERATOR)
MYSQL_BENCHBASE_COMMON_INPUTS := $(filter-out $(MYSQL_BENCHBASE_NON_COMMON_INPUTS),$(shell find $(MYSQL_BENCHBASE_WORKLOAD_DIR) -type f 2>/dev/null))
MYSQL_BENCHBASE_DIST_TGZ_ABS := $(if $(strip $(MYSQL_BENCHBASE_DIST_TGZ)),$(abspath $(MYSQL_BENCHBASE_DIST_TGZ)),)
MYSQL_BENCHBASE_SEED_TAR_ABS := $(if $(strip $(MYSQL_BENCHBASE_SEED_TAR)),$(abspath $(MYSQL_BENCHBASE_SEED_TAR)),)
MYSQL_BENCHBASE_CASE_FIRMWARE := $(foreach case,$(MYSQL_BENCHBASE_CASES),$(MYSQL_BENCHBASE_BUILD_DIR)/$(case)/$(LINUX_FIRMWARE_FILENAME))
MYSQL_BENCHBASE_FIRMWARE_INPUTS := $(MYSQL_BENCHBASE_GCPT_BIN) $(MYSQL_BENCHBASE_SBI_BIN) $(MYSQL_BENCHBASE_LINUX_IMAGE) \
	$(MYSQL_BENCHBASE_SCRIPTS_DIR)/build-firmware-linux.sh $(MYSQL_BENCHBASE_SCRIPTS_DIR)/dts-config.sh
MYSQL_BENCHBASE_DIST_TGZ_ID := $(shell if [ -n "$(MYSQL_BENCHBASE_DIST_TGZ_ABS)" ]; then stat -L -c '%s:%Y' "$(MYSQL_BENCHBASE_DIST_TGZ_ABS)" 2>/dev/null || echo missing; else echo none; fi)
MYSQL_BENCHBASE_SEED_TAR_ID := $(shell if [ -n "$(MYSQL_BENCHBASE_SEED_TAR_ABS)" ]; then stat -L -c '%s:%Y' "$(MYSQL_BENCHBASE_SEED_TAR_ABS)" 2>/dev/null || echo missing; else echo none; fi)
MYSQL_BENCHBASE_BUILD_VARS_HASH := $(shell printf '%s\n' 'cross_compile=$(MYSQL_BENCHBASE_CROSS_COMPILE)' 'dist_tgz=$(MYSQL_BENCHBASE_DIST_TGZ_ABS):$(MYSQL_BENCHBASE_DIST_TGZ_ID)' 'seed_tar=$(MYSQL_BENCHBASE_SEED_TAR_ABS):$(MYSQL_BENCHBASE_SEED_TAR_ID)' | sha256sum | cut -d ' ' -f 1)
MYSQL_BENCHBASE_BUILD_VARS_STAMP := $(MYSQL_BENCHBASE_BUILD_DIR)/mysql-benchbase-build-vars.$(MYSQL_BENCHBASE_BUILD_VARS_HASH).stamp
# In a cold tree the default Buildroot cross compiler must exist before build.sh
# compiles nemu-trap; explicit external toolchain overrides skip this dependency.
MYSQL_BENCHBASE_DEFAULT_TOOLCHAIN_DEP :=
ifeq ($(strip $(CROSS_COMPILE)),)
ifeq ($(origin MYSQL_BENCHBASE_CROSS_COMPILE),file)
ifeq ($(abspath $(MYSQL_BENCHBASE_BUILDROOT_DIR)),$(abspath $(BUILDROOT_DIR)))
ifneq ($(strip $(TOOLCHAIN_WRAPPER)),)
MYSQL_BENCHBASE_DEFAULT_TOOLCHAIN_DEP := $(TOOLCHAIN_WRAPPER)
endif
endif
endif
endif
MYSQL_BENCHBASE_FIRMWARE_VARS_HASH := $(shell printf '%s\n' $(if $(filter 1,$(MULTIHART)),'multihart=1' 'harts=$(HARTS)') 'default_dtb=$(MYSQL_BENCHBASE_DEFAULT_DTB)' 'dts_isa_config=$(DTS_ISA_CONFIG)' $(if $(DTS_BOOTARGS),'dts_bootargs=$(DTS_BOOTARGS)') 'dtb_min_memory_bytes=$(MYSQL_BENCHBASE_DTB_MIN_MEMORY_BYTES)' | sha256sum | cut -d ' ' -f 1)
MYSQL_BENCHBASE_FIRMWARE_VARS_STAMP := $(MYSQL_BENCHBASE_BUILD_DIR)/mysql-benchbase-firmware-vars.$(MYSQL_BENCHBASE_FIRMWARE_VARS_HASH).stamp
mysql_benchbase_case_seeded = $(if $(strip $(MYSQL_BENCHBASE_SEED_TAR_ABS)),1,0)
mysql_benchbase_run_vars_hash = $(shell printf '%s\n' $(if $(WORKLOAD_MULTIHART_VARS),'multihart_config=$(WORKLOAD_MULTIHART_VARS)') $(if $(MYSQL_BENCHBASE_SCHEDULING_VARS),'mysql_scheduling=$(MYSQL_BENCHBASE_SCHEDULING_VARS)') 'case=$(1)' 'warmup_sec=$(MYSQL_BENCHBASE_WARMUP_SEC)' 'roi_sec=$(MYSQL_BENCHBASE_ROI_SEC)' 'scale=$(MYSQL_BENCHBASE_SCALE)' 'profiling=$(MYSQL_BENCHBASE_PROFILING)' 'seeded=$(call mysql_benchbase_case_seeded,$(1))' | sha256sum | cut -d ' ' -f 1)

ifeq ($(filter 0 1,$(MYSQL_BENCHBASE_PROFILING)),)
$(error MYSQL_BENCHBASE_PROFILING/PROFILING must be 0 or 1)
endif

WORKLOAD_DIRS += $(MYSQL_BENCHBASE_BUILD_DIR)

$(MYSQL_BENCHBASE_BUILD_DIR)/download/sentinel: $(MYSQL_BENCHBASE_WORKLOAD_DIR)/links.txt $(MYSQL_BENCHBASE_SCRIPTS_DIR)/download-files.sh
	@mkdir -p "$(@D)"
	@bash "$(MYSQL_BENCHBASE_SCRIPTS_DIR)/download-files.sh" "$(MYSQL_BENCHBASE_WORKLOAD_DIR)" "$(MYSQL_BENCHBASE_BUILD_DIR)/download"

$(MYSQL_BENCHBASE_BUILD_VARS_STAMP):
	@mkdir -p "$(@D)"
	@rm -f "$(@D)"/mysql-benchbase-build-vars.*.stamp
	@touch "$@"

$(MYSQL_BENCHBASE_COMMON_STAMP): $(MYSQL_BENCHBASE_COMMON_INPUTS) $(MYSQL_BENCHBASE_BUILD_VARS_STAMP) $(MYSQL_BENCHBASE_BUILD_DIR)/download/sentinel $(MYSQL_BENCHBASE_DEFAULT_TOOLCHAIN_DEP)
	@printf '[mysql-benchbase] Building shared MariaDB + OpenJDK runtime and BenchBase\n'
	@WORKLOAD_DIR="$(MYSQL_BENCHBASE_WORKLOAD_DIR)" \
	WORKLOAD_BUILD_DIR="$(MYSQL_BENCHBASE_BUILD_DIR)" \
	DOWNLOAD_DIR="$(MYSQL_BENCHBASE_BUILD_DIR)/download" \
	COMMON_ARCHIVE="$(MYSQL_BENCHBASE_COMMON_ARCHIVE)" \
	CROSS_COMPILE="$(MYSQL_BENCHBASE_CROSS_COMPILE)" \
	MYSQL_BENCHBASE_DIST_TGZ="$(MYSQL_BENCHBASE_DIST_TGZ_ABS)" \
	MYSQL_BENCHBASE_SEED_TAR="$(MYSQL_BENCHBASE_SEED_TAR_ABS)" \
	bash "$(MYSQL_BENCHBASE_WORKLOAD_DIR)/build.sh"
	@touch "$@"

$(MYSQL_BENCHBASE_FIRMWARE_VARS_STAMP):
	@mkdir -p "$(@D)"
	@rm -f "$(@D)"/mysql-benchbase-firmware-vars.*.stamp
	@touch "$@"

define add_mysql_benchbase_case
$(MYSQL_BENCHBASE_BUILD_DIR)/$(1)/run-vars.$(call mysql_benchbase_run_vars_hash,$(1)).stamp:
	@mkdir -p "$$(@D)"
	@rm -f "$$(@D)"/run-vars.*.stamp
	@printf '%s\n' \
		'case=$(1)' \
		'warmup_sec=$$(MYSQL_BENCHBASE_WARMUP_SEC)' \
		'roi_sec=$$(MYSQL_BENCHBASE_ROI_SEC)' \
		'scale=$$(MYSQL_BENCHBASE_SCALE)' \
		'profiling=$$(MYSQL_BENCHBASE_PROFILING)' \
		'seeded=$$(call mysql_benchbase_case_seeded,$(1))' > "$$@"

$(MYSQL_BENCHBASE_BUILD_DIR)/$(1)/rootfs.cpio: $(if $(MYSQL_BENCHBASE_SCHEDULING_VARS),$(WORKLOAD_POLICY_INPUTS)) $(MYSQL_BENCHBASE_WORKLOAD_DIR)/package-scheduling.py $(WORKLOAD_MULTIHART_INPUTS) $(MYSQL_BENCHBASE_WORKLOAD_DIR)/multihart.conf \
		$$(MYSQL_BENCHBASE_COMMON_STAMP) $$(MYSQL_BENCHBASE_PACKAGE_HELPER) $$(MYSQL_BENCHBASE_XML_GENERATOR) $(MYSQL_BENCHBASE_BUILD_DIR)/$(1)/run-vars.$(call mysql_benchbase_run_vars_hash,$(1)).stamp
	@printf '[mysql-benchbase] Packaging $(1)\n'
	@bash "$$(MYSQL_BENCHBASE_PACKAGE_HELPER)" \
		"$$(MYSQL_BENCHBASE_COMMON_ARCHIVE)" "$$(MYSQL_BENCHBASE_BUILD_DIR)/$(1)" "$(1)" \
		"$$(MYSQL_BENCHBASE_WARMUP_SEC)" "$$(MYSQL_BENCHBASE_ROI_SEC)" "$$(MYSQL_BENCHBASE_SCALE)" \
		"$$(MYSQL_BENCHBASE_PROFILING)" "$$(call mysql_benchbase_case_seeded,$(1))"

$(MYSQL_BENCHBASE_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME): $$(MYSQL_BENCHBASE_DTS_SOURCES) $$(MYSQL_BENCHBASE_FIRMWARE_VARS_STAMP) $$(MYSQL_BENCHBASE_FIRMWARE_INPUTS) $(MYSQL_BENCHBASE_BUILD_DIR)/$(1)/rootfs.cpio
	@printf '[mysql-benchbase] Assembling firmware for $(1)\n'
	@mkdir -p "$$(MYSQL_BENCHBASE_BUILD_DIR)/$(1)/sbi/build/platform/generic/firmware"
	@rm -f "$$(MYSQL_BENCHBASE_BUILD_DIR)/$(1)/sbi/build/platform/generic/firmware/fw_jump.bin"
	@cp "$$(abspath $$(MYSQL_BENCHBASE_SBI_BIN))" "$$(MYSQL_BENCHBASE_BUILD_DIR)/$(1)/sbi/build/platform/generic/firmware/fw_jump.bin"
	@CROSS_COMPILE="$$(MYSQL_BENCHBASE_CROSS_COMPILE)" \
	DTC="$$(MYSQL_BENCHBASE_DTC)" \
	DEFAULT_DTB="$$(MYSQL_BENCHBASE_DEFAULT_DTB)" \
	DTB_MIN_MEMORY_BYTES="$$(MYSQL_BENCHBASE_DTB_MIN_MEMORY_BYTES)" \
	FIRMWARE_OUTPUT="$$(abspath $$@)" \
	bash "$$(MYSQL_BENCHBASE_SCRIPTS_DIR)/build-firmware-linux.sh" \
		"$$(abspath $$(MYSQL_BENCHBASE_GCPT_BIN))" "$$(abspath $$(MYSQL_BENCHBASE_BUILD_DIR)/$(1)/sbi)" "$$(abspath $$(MYSQL_BENCHBASE_DTS_DIR))" \
		"$$(abspath $$(MYSQL_BENCHBASE_LINUX_IMAGE))" "$$(abspath $$(MYSQL_BENCHBASE_BUILD_DIR)/$(1))"

linux/mysql-benchbase-$(1): $(MYSQL_BENCHBASE_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME)

$$(MYSQL_BENCHBASE_IMAGE_DIR)/bin/$(1).$(LINUX_FIRMWARE_FILENAME): $(MYSQL_BENCHBASE_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME)
	@mkdir -p "$$(@D)"
	@cp "$$<" "$$@"

WORKLOAD_PHONY_TARGETS += linux/mysql-benchbase-$(1)
endef

$(foreach case,$(MYSQL_BENCHBASE_CASES),$(eval $(call add_mysql_benchbase_case,$(case))))

linux/mysql-benchbase: $(MYSQL_BENCHBASE_CASE_FIRMWARE)

mysql-benchbase-list:
	@echo $(MYSQL_BENCHBASE_CASES)

mysql-benchbase-images: $(foreach case,$(MYSQL_BENCHBASE_CASES),$(MYSQL_BENCHBASE_IMAGE_DIR)/bin/$(case).$(LINUX_FIRMWARE_FILENAME))
	@printf '[mysql-benchbase] Output written to %s\n' "$(MYSQL_BENCHBASE_IMAGE_DIR)"

WORKLOAD_PHONY_TARGETS += linux/mysql-benchbase
.PHONY: mysql-benchbase-list mysql-benchbase-images
