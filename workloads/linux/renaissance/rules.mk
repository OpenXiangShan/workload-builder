RENAISSANCE_WORKLOAD_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
RENAISSANCE_REPO_ROOT := $(abspath $(RENAISSANCE_WORKLOAD_DIR)/../../..)
RENAISSANCE_SELF_MAKEFILE := $(RENAISSANCE_WORKLOAD_DIR)/rules.mk
RENAISSANCE_ROOT_MAKEFILE := $(RENAISSANCE_REPO_ROOT)/Makefile
RENAISSANCE_RECURSE_MAKEFILE := $(if $(filter $(RENAISSANCE_ROOT_MAKEFILE),$(abspath $(firstword $(MAKEFILE_LIST)))),$(RENAISSANCE_ROOT_MAKEFILE),$(RENAISSANCE_SELF_MAKEFILE))
RENAISSANCE_SCRIPTS_DIR := $(RENAISSANCE_REPO_ROOT)/scripts
include $(RENAISSANCE_SCRIPTS_DIR)/workload-multihart.mk
RENAISSANCE_DTS_DIR := $(RENAISSANCE_REPO_ROOT)/build/generated-dts
RENAISSANCE_BUILD_DIR ?= $(RENAISSANCE_REPO_ROOT)/build/linux-workloads/renaissance
RENAISSANCE_IMAGE_DIR ?= $(RENAISSANCE_REPO_ROOT)/build/images/renaissance

RENAISSANCE_CASES := dotty finagle-http finagle-chirper neo4j-analytics movie-lens
RENAISSANCE_PROFILING ?= $(if $(PROFILING),$(PROFILING),1)
RENAISSANCE_REPS ?=
RENAISSANCE_WARMUP_REPS ?=
RENAISSANCE_REQUESTS ?=
RENAISSANCE_CONFIGURATION ?= test
RENAISSANCE_NEO4J_LONG_QUERY_THREADS ?= 1
RENAISSANCE_NEO4J_SHORT_QUERY_REPEATS ?= 1
RENAISSANCE_NEO4J_MUTATOR_QUERY_REPEATS ?= 1
RENAISSANCE_JVM_XMS ?= 256m
RENAISSANCE_JVM_XMX ?= 3072m
RENAISSANCE_RV_JDK_INPUT ?=
RENAISSANCE_DEFAULT_DTB ?= $(call workload_default_dtb,xiangshan-fpga-noAIA-mem16g-novec)
RENAISSANCE_DTB_MIN_MEMORY_BYTES ?= 17179869184

RENAISSANCE_BUILDROOT_DIR ?= $(abspath $(if $(BUILDROOT_DIR),$(BUILDROOT_DIR),$(RENAISSANCE_REPO_ROOT)/build/buildroot))
RENAISSANCE_LINUX_IMAGE ?= $(if $(LINUX_IMAGE),$(LINUX_IMAGE),$(RENAISSANCE_BUILDROOT_DIR)/output/images/Image)
RENAISSANCE_GCPT_BIN ?= $(WORKLOAD_GCPT_BIN)
RENAISSANCE_SBI_BUILD_DIR ?= $(WORKLOAD_SBI_BUILD_DIR)
RENAISSANCE_SBI_BIN ?= $(if $(SBI_BIN),$(SBI_BIN),$(RENAISSANCE_SBI_BUILD_DIR)/build/platform/generic/firmware/fw_jump.bin)
RENAISSANCE_CROSS_COMPILE_EXPLICIT := $(if $(strip $(CROSS_COMPILE)),1,$(if $(filter command line environment override,$(origin RENAISSANCE_CROSS_COMPILE)),1,))
RENAISSANCE_BUILDROOT_IS_TOP := $(if $(and $(BUILDROOT_DIR),$(TOOLCHAIN_WRAPPER)),$(if $(filter $(abspath $(RENAISSANCE_BUILDROOT_DIR)),$(abspath $(BUILDROOT_DIR))),1,),)
RENAISSANCE_TOOLCHAIN_DEP := $(if $(and $(filter 1,$(RENAISSANCE_BUILDROOT_IS_TOP)),$(if $(RENAISSANCE_CROSS_COMPILE_EXPLICIT),,1)),$(TOOLCHAIN_WRAPPER),)
RENAISSANCE_CROSS_COMPILE ?= $(if $(CROSS_COMPILE),$(CROSS_COMPILE),$(RENAISSANCE_BUILDROOT_DIR)/output/host/bin/riscv64-linux-)
RENAISSANCE_DTC ?= $(RENAISSANCE_BUILDROOT_DIR)/output/host/bin/dtc

RENAISSANCE_PACKAGE_HELPER := $(RENAISSANCE_WORKLOAD_DIR)/package-case.sh
RENAISSANCE_COMMON_STAMP := $(RENAISSANCE_BUILD_DIR)/common.stamp
RENAISSANCE_DTS_SOURCES := $(RENAISSANCE_REPO_ROOT)/dts/generate-nemu-board-dts.py $(RENAISSANCE_REPO_ROOT)/dts/generate-workload-builder-dts.py \
	$(RENAISSANCE_REPO_ROOT)/dts/DTSGen.py $(RENAISSANCE_REPO_ROOT)/dts/workload-builder-profiles.json \
	$(wildcard $(RENAISSANCE_REPO_ROOT)/dts/$(RENAISSANCE_DEFAULT_DTB).dts.in)
RENAISSANCE_COMMON_INPUTS := $(RENAISSANCE_WORKLOAD_DIR)/build.sh $(RENAISSANCE_WORKLOAD_DIR)/nemu-trap.c \
	$(RENAISSANCE_WORKLOAD_DIR)/XiangShanPlugin.java $(RENAISSANCE_WORKLOAD_DIR)/PatchFinagle.java

RENAISSANCE_JDK_INPUT_ID := $(if $(strip $(RENAISSANCE_RV_JDK_INPUT)),$(shell stat -c '%n:%s:%Y' "$(strip $(RENAISSANCE_RV_JDK_INPUT))" 2>/dev/null || printf '%s' "$(strip $(RENAISSANCE_RV_JDK_INPUT))"),)
RENAISSANCE_BUILD_VARS_HASH := $(shell printf '%s\n' \
	'cross_compile=$(RENAISSANCE_CROSS_COMPILE)' \
	'buildroot=$(RENAISSANCE_BUILDROOT_DIR)' \
	'jdk_input=$(RENAISSANCE_JDK_INPUT_ID)' | sha256sum | cut -d ' ' -f 1)
RENAISSANCE_BUILD_VARS_STAMP := $(RENAISSANCE_BUILD_DIR)/common-vars.$(RENAISSANCE_BUILD_VARS_HASH).stamp
RENAISSANCE_FIRMWARE_VARS_HASH := $(shell printf '%s\n' $(if $(filter 1,$(MULTIHART)),'multihart=1' 'harts=$(HARTS)') \
	'default_dtb=$(RENAISSANCE_DEFAULT_DTB)' \
	'dts_isa_config=$(DTS_ISA_CONFIG)' $(if $(DTS_BOOTARGS),'dts_bootargs=$(DTS_BOOTARGS)') \
	'min_memory_bytes=$(RENAISSANCE_DTB_MIN_MEMORY_BYTES)' | sha256sum | cut -d ' ' -f 1)
RENAISSANCE_FIRMWARE_VARS_STAMP := $(RENAISSANCE_BUILD_DIR)/firmware-vars.$(RENAISSANCE_FIRMWARE_VARS_HASH).stamp

ifeq ($(filter 0 1,$(RENAISSANCE_PROFILING)),)
$(error RENAISSANCE_PROFILING/PROFILING must be 0 or 1)
endif

renaissance_case_default_reps = $(if $(filter dotty,$(1)),3,$(if $(filter finagle-http,$(1)),42,$(if $(filter finagle-chirper,$(1)),10,2)))
renaissance_case_default_requests = $(if $(filter finagle-http,$(1)),150,$(if $(filter finagle-chirper,$(1)),50,0))
renaissance_case_reps = $(if $(strip $(RENAISSANCE_REPS)),$(strip $(RENAISSANCE_REPS)),$(call renaissance_case_default_reps,$(1)))
renaissance_case_requests = $(if $(strip $(RENAISSANCE_REQUESTS)),$(strip $(RENAISSANCE_REQUESTS)),$(call renaissance_case_default_requests,$(1)))
renaissance_run_vars_hash = $(shell printf '%s\n' $(if $(WORKLOAD_MULTIHART_VARS),'multihart_config=$(WORKLOAD_MULTIHART_VARS)') \
	'case=$(1)' \
	'reps=$(call renaissance_case_reps,$(1))' \
	'warmup_reps_override=$(strip $(RENAISSANCE_WARMUP_REPS))' \
	'requests=$(call renaissance_case_requests,$(1))' \
	'configuration=$(RENAISSANCE_CONFIGURATION)' \
	'neo4j_long_query_threads=$(RENAISSANCE_NEO4J_LONG_QUERY_THREADS)' \
	'neo4j_short_query_repeats=$(RENAISSANCE_NEO4J_SHORT_QUERY_REPEATS)' \
	'neo4j_mutator_query_repeats=$(RENAISSANCE_NEO4J_MUTATOR_QUERY_REPEATS)' \
	'jvm_xms=$(RENAISSANCE_JVM_XMS)' \
	'jvm_xmx=$(RENAISSANCE_JVM_XMX)' \
	'profiling=$(RENAISSANCE_PROFILING)' | sha256sum | cut -d ' ' -f 1)

WORKLOAD_DIRS += $(RENAISSANCE_BUILD_DIR)

$(RENAISSANCE_BUILD_DIR)/download/sentinel: $(RENAISSANCE_WORKLOAD_DIR)/links.txt $(RENAISSANCE_SCRIPTS_DIR)/download-files.sh
	@mkdir -p "$(@D)"
	@bash "$(RENAISSANCE_SCRIPTS_DIR)/download-files.sh" "$(RENAISSANCE_WORKLOAD_DIR)" "$(RENAISSANCE_BUILD_DIR)/download"

$(RENAISSANCE_BUILD_VARS_STAMP):
	@mkdir -p "$(@D)"
	@rm -f "$(@D)"/common-vars.*.stamp
	@touch "$@"

$(RENAISSANCE_COMMON_STAMP): $(RENAISSANCE_COMMON_INPUTS) $(RENAISSANCE_BUILD_VARS_STAMP) $(RENAISSANCE_BUILD_DIR)/download/sentinel $(RENAISSANCE_TOOLCHAIN_DEP)
	@printf '[renaissance] Staging shared Debian OpenJDK 21 root and plugin\n'
	@CROSS_COMPILE="$(RENAISSANCE_CROSS_COMPILE)" \
	RENAISSANCE_BUILD_DIR="$(RENAISSANCE_BUILD_DIR)" \
	RENAISSANCE_DOWNLOAD_DIR="$(RENAISSANCE_BUILD_DIR)/download" \
	RENAISSANCE_PKG_DIR="$(RENAISSANCE_BUILD_DIR)/package" \
	RENAISSANCE_TOOLS_DIR="$(RENAISSANCE_BUILD_DIR)/tools" \
	RENAISSANCE_RV_JDK_INPUT="$(RENAISSANCE_RV_JDK_INPUT)" \
	bash "$(RENAISSANCE_WORKLOAD_DIR)/build.sh"
	@touch "$@"

$(RENAISSANCE_FIRMWARE_VARS_STAMP):
	@mkdir -p "$(@D)"
	@rm -f "$(@D)"/firmware-vars.*.stamp
	@touch "$@"

define add_renaissance_case
$(RENAISSANCE_BUILD_DIR)/$(1)/run-vars.$(call renaissance_run_vars_hash,$(1)).stamp:
	@mkdir -p "$$(@D)"
	@rm -f "$$(@D)"/run-vars.*.stamp
	@printf '%s\n' \
		"case=$(1)" \
		"reps=$(call renaissance_case_reps,$(1))" \
		"warmup_reps_override=$(strip $(RENAISSANCE_WARMUP_REPS))" \
		"requests=$(call renaissance_case_requests,$(1))" \
		"configuration=$(RENAISSANCE_CONFIGURATION)" \
		"neo4j_long_query_threads=$(RENAISSANCE_NEO4J_LONG_QUERY_THREADS)" \
		"neo4j_short_query_repeats=$(RENAISSANCE_NEO4J_SHORT_QUERY_REPEATS)" \
		"neo4j_mutator_query_repeats=$(RENAISSANCE_NEO4J_MUTATOR_QUERY_REPEATS)" \
		"jvm_xms=$(RENAISSANCE_JVM_XMS)" \
		"jvm_xmx=$(RENAISSANCE_JVM_XMX)" \
		"profiling=$(RENAISSANCE_PROFILING)" > "$$@"

$(RENAISSANCE_BUILD_DIR)/$(1)/rootfs.cpio: $(WORKLOAD_MULTIHART_INPUTS) $(RENAISSANCE_WORKLOAD_DIR)/multihart.conf \
		$$(RENAISSANCE_COMMON_STAMP) $(RENAISSANCE_PACKAGE_HELPER) \
		$(RENAISSANCE_WORKLOAD_DIR)/prepare-case-jar.py $(RENAISSANCE_WORKLOAD_DIR)/run.sh \
		$(RENAISSANCE_WORKLOAD_DIR)/inittab $(RENAISSANCE_WORKLOAD_DIR)/verify-result.awk \
		$(RENAISSANCE_WORKLOAD_DIR)/verify-jvm-log.awk \
		$(RENAISSANCE_BUILD_DIR)/download/sentinel \
		$(RENAISSANCE_BUILD_DIR)/$(1)/run-vars.$(call renaissance_run_vars_hash,$(1)).stamp
	@printf '[renaissance] Packaging $(1)\n'
	@RENAISSANCE_WORKLOAD_DIR="$(RENAISSANCE_WORKLOAD_DIR)" \
	RENAISSANCE_BUILD_DIR="$(RENAISSANCE_BUILD_DIR)" \
	RENAISSANCE_COMMON_PACKAGE="$(RENAISSANCE_BUILD_DIR)/package" \
	RENAISSANCE_DOWNLOAD_DIR="$(RENAISSANCE_BUILD_DIR)/download" \
	RENAISSANCE_TOOLS_DIR="$(RENAISSANCE_BUILD_DIR)/tools" \
	RENAISSANCE_CASE="$(1)" \
	RENAISSANCE_REPS="$(call renaissance_case_reps,$(1))" \
	RENAISSANCE_WARMUP_REPS="$(strip $(RENAISSANCE_WARMUP_REPS))" \
	RENAISSANCE_REQUESTS="$(call renaissance_case_requests,$(1))" \
	RENAISSANCE_CONFIGURATION="$(RENAISSANCE_CONFIGURATION)" \
	RENAISSANCE_NEO4J_LONG_QUERY_THREADS="$(RENAISSANCE_NEO4J_LONG_QUERY_THREADS)" \
	RENAISSANCE_NEO4J_SHORT_QUERY_REPEATS="$(RENAISSANCE_NEO4J_SHORT_QUERY_REPEATS)" \
	RENAISSANCE_NEO4J_MUTATOR_QUERY_REPEATS="$(RENAISSANCE_NEO4J_MUTATOR_QUERY_REPEATS)" \
	RENAISSANCE_JVM_XMS="$(RENAISSANCE_JVM_XMS)" \
	RENAISSANCE_JVM_XMX="$(RENAISSANCE_JVM_XMX)" \
	RENAISSANCE_PROFILING="$(RENAISSANCE_PROFILING)" \
	bash "$(RENAISSANCE_PACKAGE_HELPER)" "$(RENAISSANCE_BUILD_DIR)/$(1)"

$(RENAISSANCE_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME): $$(RENAISSANCE_DTS_SOURCES) $(RENAISSANCE_FIRMWARE_VARS_STAMP) \
		$(RENAISSANCE_GCPT_BIN) $(RENAISSANCE_SBI_BIN) $(RENAISSANCE_LINUX_IMAGE) \
		$(RENAISSANCE_BUILD_DIR)/$(1)/rootfs.cpio \
		$(RENAISSANCE_SCRIPTS_DIR)/build-firmware-linux.sh $(RENAISSANCE_SCRIPTS_DIR)/dts-config.sh
	@printf '[renaissance] Assembling firmware for $(1)\n'
	@CROSS_COMPILE="$(RENAISSANCE_CROSS_COMPILE)" \
	DTC="$(RENAISSANCE_DTC)" \
	DEFAULT_DTB="$(RENAISSANCE_DEFAULT_DTB)" \
	DTB_MIN_MEMORY_BYTES="$(RENAISSANCE_DTB_MIN_MEMORY_BYTES)" \
	FIRMWARE_OUTPUT="$$(abspath $$@)" \
	bash "$(RENAISSANCE_SCRIPTS_DIR)/build-firmware-linux.sh" \
		"$(RENAISSANCE_GCPT_BIN)" "$(RENAISSANCE_SBI_BUILD_DIR)" "$(RENAISSANCE_DTS_DIR)" \
		"$(RENAISSANCE_LINUX_IMAGE)" "$(RENAISSANCE_BUILD_DIR)/$(1)"

$(RENAISSANCE_IMAGE_DIR)/bin/$(1).$(LINUX_FIRMWARE_FILENAME): $(RENAISSANCE_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME)
	@mkdir -p "$$(@D)"
	@cp "$$<" "$$@"

linux/renaissance-$(1):
	@$$(MAKE) --no-print-directory -f "$$(RENAISSANCE_RECURSE_MAKEFILE)" \
		GCPT_DEFAULT_DTB="$$(RENAISSANCE_DEFAULT_DTB)" \
		"$(RENAISSANCE_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME)"

WORKLOAD_PHONY_TARGETS += linux/renaissance-$(1)
endef

$(foreach case,$(RENAISSANCE_CASES),$(eval $(call add_renaissance_case,$(case))))

linux/renaissance:
	@set -e; for case in $(RENAISSANCE_CASES); do \
		$(MAKE) --no-print-directory -f "$(RENAISSANCE_RECURSE_MAKEFILE)" \
			GCPT_DEFAULT_DTB="$(RENAISSANCE_DEFAULT_DTB)" \
			"$(RENAISSANCE_BUILD_DIR)/$$case/$(LINUX_FIRMWARE_FILENAME)"; \
	done

renaissance-list:
	@echo $(RENAISSANCE_CASES)

renaissance-images:
	@set -e; for case in $(RENAISSANCE_CASES); do \
		$(MAKE) --no-print-directory -f "$(RENAISSANCE_RECURSE_MAKEFILE)" \
			GCPT_DEFAULT_DTB="$(RENAISSANCE_DEFAULT_DTB)" \
			"$(RENAISSANCE_IMAGE_DIR)/bin/$$case.$(LINUX_FIRMWARE_FILENAME)"; \
	done
	@printf '[renaissance] Output written to %s\n' "$(RENAISSANCE_IMAGE_DIR)"

WORKLOAD_PHONY_TARGETS += linux/renaissance
.PHONY: renaissance-list renaissance-images
