DACAPO_WORKLOAD_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
DACAPO_REPO_ROOT := $(abspath $(DACAPO_WORKLOAD_DIR)/../../..)
DACAPO_SELF_MAKEFILE := $(DACAPO_WORKLOAD_DIR)/rules.mk
DACAPO_ROOT_MAKEFILE := $(DACAPO_REPO_ROOT)/Makefile
DACAPO_RECURSE_MAKEFILE := $(if $(filter $(DACAPO_ROOT_MAKEFILE),$(abspath $(firstword $(MAKEFILE_LIST)))),$(DACAPO_ROOT_MAKEFILE),$(DACAPO_SELF_MAKEFILE))
DACAPO_SCRIPTS_DIR := $(DACAPO_REPO_ROOT)/scripts
include $(DACAPO_SCRIPTS_DIR)/workload-multihart.mk
DACAPO_DTS_DIR := $(DACAPO_REPO_ROOT)/build/generated-dts
DACAPO_BUILD_DIR ?= $(DACAPO_REPO_ROOT)/build/linux-workloads/dacapo
DACAPO_IMAGE_DIR ?= $(DACAPO_REPO_ROOT)/build/images/dacapo
DACAPO_CASES := tomcat cassandra kafka spring h2 h2o xalan lusearch luindex
DACAPO_PACKAGE_HELPER := $(DACAPO_WORKLOAD_DIR)/package-case.sh
DACAPO_DEFAULT_DTB ?= $(call workload_default_dtb,xiangshan-fpga-noAIA-mem16g-novec)
DACAPO_DTB_MIN_MEMORY_BYTES ?= 17179869184
# Profiling stays enabled by default; PROFILING=0 or DACAPO_PROFILING=0
# disables only the begin marker, never the terminating trap.
DACAPO_PROFILING ?= $(if $(PROFILING),$(PROFILING),1)
DACAPO_SIZE ?= small
DACAPO_ITERS ?=
DACAPO_WARMUP_ITERS ?=
DACAPO_JVM_XMS ?=
DACAPO_JVM_XMX ?=
DACAPO_RV_JDK_INPUT ?=
DACAPO_DEFAULT_ITERS_tomcat := 10
DACAPO_DEFAULT_ITERS_cassandra := 8
DACAPO_DEFAULT_ITERS_kafka := 2
DACAPO_DEFAULT_ITERS_spring := 17
DACAPO_DEFAULT_ITERS_h2 := 7
DACAPO_DEFAULT_ITERS_h2o := 6
DACAPO_DEFAULT_ITERS_xalan := 40
DACAPO_DEFAULT_ITERS_lusearch := 5
DACAPO_DEFAULT_ITERS_luindex := 3
DACAPO_DEFAULT_WARMUP_ITERS_tomcat := 2
DACAPO_DEFAULT_WARMUP_ITERS_cassandra := 2
DACAPO_DEFAULT_WARMUP_ITERS_kafka := 1
DACAPO_DEFAULT_WARMUP_ITERS_spring := 2
DACAPO_DEFAULT_WARMUP_ITERS_h2 := 2
DACAPO_DEFAULT_WARMUP_ITERS_h2o := 2
DACAPO_DEFAULT_WARMUP_ITERS_xalan := 1
DACAPO_DEFAULT_WARMUP_ITERS_lusearch := 2
DACAPO_DEFAULT_WARMUP_ITERS_luindex := 1
DACAPO_DEFAULT_JVM_XMS_tomcat := 64m
DACAPO_DEFAULT_JVM_XMS_cassandra := 128m
DACAPO_DEFAULT_JVM_XMS_kafka := 128m
DACAPO_DEFAULT_JVM_XMS_spring := 128m
DACAPO_DEFAULT_JVM_XMS_h2 := 128m
DACAPO_DEFAULT_JVM_XMS_h2o := 128m
DACAPO_DEFAULT_JVM_XMS_xalan := 128m
DACAPO_DEFAULT_JVM_XMS_lusearch := 128m
DACAPO_DEFAULT_JVM_XMS_luindex := 128m
DACAPO_DEFAULT_JVM_XMX_tomcat := 768m
DACAPO_DEFAULT_JVM_XMX_cassandra := 2048m
DACAPO_DEFAULT_JVM_XMX_kafka := 2048m
DACAPO_DEFAULT_JVM_XMX_spring := 2048m
DACAPO_DEFAULT_JVM_XMX_h2 := 2048m
DACAPO_DEFAULT_JVM_XMX_h2o := 2048m
DACAPO_DEFAULT_JVM_XMX_xalan := 2048m
DACAPO_DEFAULT_JVM_XMX_lusearch := 2048m
DACAPO_DEFAULT_JVM_XMX_luindex := 2048m
DACAPO_BUILDROOT_DIR ?= $(if $(BUILDROOT_DIR),$(BUILDROOT_DIR),$(DACAPO_REPO_ROOT)/build/buildroot)
DACAPO_EXTERNAL_BUILDROOT := $(filter command line environment,$(origin DACAPO_BUILDROOT_DIR))
DACAPO_LINUX_IMAGE ?= $(if $(filter command line environment,$(origin LINUX_IMAGE)),$(LINUX_IMAGE),$(DACAPO_BUILDROOT_DIR)/output/images/Image)
DACAPO_GCPT_BIN ?= $(WORKLOAD_GCPT_BIN)
DACAPO_SBI_BUILD_DIR ?= $(WORKLOAD_SBI_BUILD_DIR)
DACAPO_SBI_BIN ?= $(if $(SBI_BIN),$(SBI_BIN),$(DACAPO_SBI_BUILD_DIR)/build/platform/generic/firmware/fw_jump.bin)
DACAPO_TOOLCHAIN_DEP := $(if $(DACAPO_EXTERNAL_BUILDROOT),,$(TOOLCHAIN_WRAPPER))
DACAPO_CROSS_COMPILE ?= $(if $(CROSS_COMPILE),$(CROSS_COMPILE),$(abspath $(DACAPO_BUILDROOT_DIR))/output/host/bin/riscv64-linux-)
DACAPO_DTC ?= $(if $(filter command line environment,$(origin DTC)),$(DTC),$(abspath $(DACAPO_BUILDROOT_DIR))/output/host/bin/dtc)
DACAPO_DTS_SOURCES := $(DACAPO_REPO_ROOT)/dts/generate-nemu-board-dts.py $(DACAPO_REPO_ROOT)/dts/generate-workload-builder-dts.py \
	$(DACAPO_REPO_ROOT)/dts/DTSGen.py $(DACAPO_REPO_ROOT)/dts/workload-builder-profiles.json \
	$(wildcard $(DACAPO_REPO_ROOT)/dts/$(DACAPO_DEFAULT_DTB).dts.in)
DACAPO_COMMON_STAMP := $(DACAPO_BUILD_DIR)/common.stamp
DACAPO_NON_COMMON_INPUTS := $(DACAPO_WORKLOAD_DIR)/multihart.conf \
	$(DACAPO_WORKLOAD_DIR)/README.md $(DACAPO_WORKLOAD_DIR)/links.txt \
	$(DACAPO_WORKLOAD_DIR)/rules.mk $(DACAPO_PACKAGE_HELPER)
DACAPO_COMMON_INPUTS := $(filter-out $(DACAPO_NON_COMMON_INPUTS),$(shell find $(DACAPO_WORKLOAD_DIR) -type f 2>/dev/null))
DACAPO_RV_JDK_STAMP := $(if $(strip $(DACAPO_RV_JDK_INPUT)),$(shell stat -c '%Y-%s' "$(DACAPO_RV_JDK_INPUT)" 2>/dev/null || echo missing),none)
DACAPO_BUILD_VARS_HASH := $(shell printf '%s\n' \
	'cross_compile=$(DACAPO_CROSS_COMPILE)' \
	'buildroot_dir=$(DACAPO_BUILDROOT_DIR)' \
	'rv_jdk_input=$(DACAPO_RV_JDK_INPUT)' \
	'rv_jdk_stamp=$(DACAPO_RV_JDK_STAMP)' \
	'size=$(DACAPO_SIZE)' | sha256sum | cut -d ' ' -f 1)
DACAPO_BUILD_VARS_STAMP := $(DACAPO_BUILD_DIR)/build-vars.$(DACAPO_BUILD_VARS_HASH).stamp
DACAPO_FIRMWARE_VARS_HASH := $(shell printf '%s\n' $(if $(filter 1,$(MULTIHART)),'multihart=1' 'harts=$(HARTS)') \
	'default_dtb=$(DACAPO_DEFAULT_DTB)' \
	'dts_isa_config=$(DTS_ISA_CONFIG)' \
	'dtb_min_memory_bytes=$(DACAPO_DTB_MIN_MEMORY_BYTES)' \
	'dts_bootargs=$(DTS_BOOTARGS)' | sha256sum | cut -d ' ' -f 1)
DACAPO_FIRMWARE_VARS_STAMP := $(DACAPO_BUILD_DIR)/firmware-vars.$(DACAPO_FIRMWARE_VARS_HASH).stamp
dacapo_case_size = $(DACAPO_SIZE)
dacapo_case_iters = $(if $(strip $(DACAPO_ITERS)),$(DACAPO_ITERS),$(DACAPO_DEFAULT_ITERS_$(1)))
dacapo_case_warmup_iters_raw = $(if $(strip $(DACAPO_WARMUP_ITERS)),$(DACAPO_WARMUP_ITERS),$(DACAPO_DEFAULT_WARMUP_ITERS_$(1)))
dacapo_case_warmup_iters = $(shell t='$(call dacapo_case_iters,$(1))'; w='$(call dacapo_case_warmup_iters_raw,$(1))'; dt=$$(printf '%s' "$$t" | sed 's/[^0-9]//g'); dw=$$(printf '%s' "$$w" | sed 's/[^0-9]//g'); if [ -z "$$t" ] || [ "$$dt" != "$$t" ] || [ -z "$$w" ] || [ "$$dw" != "$$w" ]; then echo 0; exit 0; fi; if [ "$$t" -le 1 ] || [ "$$w" -le 0 ]; then echo 0; elif [ "$$w" -ge "$$t" ]; then echo $$((t - 1)); else echo "$$w"; fi)
dacapo_case_jvm_xms = $(if $(strip $(DACAPO_JVM_XMS)),$(DACAPO_JVM_XMS),$(DACAPO_DEFAULT_JVM_XMS_$(1)))
dacapo_case_jvm_xmx = $(if $(strip $(DACAPO_JVM_XMX)),$(DACAPO_JVM_XMX),$(DACAPO_DEFAULT_JVM_XMX_$(1)))
dacapo_run_vars_hash = $(shell printf '%s\n' $(if $(WORKLOAD_MULTIHART_VARS),'multihart_config=$(WORKLOAD_MULTIHART_VARS)') \
	'case=$(1)' \
	'size=$(call dacapo_case_size,$(1))' \
	'iters=$(call dacapo_case_iters,$(1))' \
	'warmup=$(call dacapo_case_warmup_iters,$(1))' \
	'profiling=$(DACAPO_PROFILING)' \
	'xms=$(call dacapo_case_jvm_xms,$(1))' \
	'xmx=$(call dacapo_case_jvm_xmx,$(1))' | sha256sum | cut -d ' ' -f 1)

ifeq ($(filter 0 1,$(DACAPO_PROFILING)),)
$(error DACAPO_PROFILING/PROFILING must be 0 or 1)
endif

WORKLOAD_DIRS += $(DACAPO_BUILD_DIR)

$(DACAPO_BUILD_DIR)/download/sentinel: $(DACAPO_WORKLOAD_DIR)/links.txt $(DACAPO_SCRIPTS_DIR)/download-files.sh
	@mkdir -p "$(@D)"
	@bash "$(DACAPO_SCRIPTS_DIR)/download-files.sh" "$(DACAPO_WORKLOAD_DIR)" "$(@D)"

$(DACAPO_BUILD_VARS_STAMP):
	@mkdir -p "$(@D)"
	@rm -f "$(@D)"/build-vars.*.stamp
	@touch "$@"

$(DACAPO_FIRMWARE_VARS_STAMP):
	@mkdir -p "$(@D)"
	@rm -f "$(@D)"/firmware-vars.*.stamp
	@touch "$@"

$(DACAPO_COMMON_STAMP): $(DACAPO_COMMON_INPUTS) $(DACAPO_BUILD_VARS_STAMP) $(DACAPO_TOOLCHAIN_DEP) $(DACAPO_BUILD_DIR)/download/sentinel $(DACAPO_LINUX_IMAGE)
	@printf '[dacapo] Building shared Debian root and per-case payloads\n'
	@WORKLOAD_DIR="$(DACAPO_WORKLOAD_DIR)" \
	 WORKLOAD_BUILD_DIR="$(DACAPO_BUILD_DIR)" \
	 PKG_DIR="$(DACAPO_BUILD_DIR)/package" \
	 DOWNLOAD_DIR="$(DACAPO_BUILD_DIR)/download" \
	 SRC_DIR="$(DACAPO_BUILD_DIR)/source" \
	 CROSS_COMPILE="$(DACAPO_CROSS_COMPILE)" \
	 DACAPO_BUILDROOT_DIR="$(DACAPO_BUILDROOT_DIR)" \
	 DACAPO_RV_JDK_INPUT="$(DACAPO_RV_JDK_INPUT)" \
	 DACAPO_SIZE="$(DACAPO_SIZE)" \
	 DACAPO_CASES="$(DACAPO_CASES)" \
	 bash "$(DACAPO_WORKLOAD_DIR)/build.sh"
	@touch "$@"

define add_dacapo_case
$(DACAPO_BUILD_DIR)/$(1)/run-vars.$(call dacapo_run_vars_hash,$(1)).stamp:
	@mkdir -p "$$(@D)"
	@rm -f "$$(@D)"/run-vars.*.stamp
	@printf '%s\n' \
		"DACAPO_CASE=$(1)" \
		"DACAPO_SIZE=$(call dacapo_case_size,$(1))" \
		"DACAPO_ITERS=$(call dacapo_case_iters,$(1))" \
		"DACAPO_WARMUP_ITERS=$(call dacapo_case_warmup_iters,$(1))" \
		"DACAPO_PROFILING=$(DACAPO_PROFILING)" \
		"DACAPO_JVM_XMS=$(call dacapo_case_jvm_xms,$(1))" \
		"DACAPO_JVM_XMX=$(call dacapo_case_jvm_xmx,$(1))" > "$$@"

$(DACAPO_BUILD_DIR)/$(1)/rootfs.cpio: $(WORKLOAD_MULTIHART_INPUTS) $(DACAPO_WORKLOAD_DIR)/multihart.conf \
		$$(DACAPO_COMMON_STAMP) $$(DACAPO_PACKAGE_HELPER) $(DACAPO_BUILD_DIR)/$(1)/run-vars.$(call dacapo_run_vars_hash,$(1)).stamp
	@printf '[dacapo] Packaging $(1)\n'
	@bash "$$(DACAPO_PACKAGE_HELPER)" \
		"$$(DACAPO_BUILD_DIR)/package" "$$(DACAPO_BUILD_DIR)/payloads" "$(DACAPO_BUILD_DIR)/$(1)" \
		"$(1)" "$(call dacapo_case_size,$(1))" "$(call dacapo_case_iters,$(1))" \
		"$(call dacapo_case_warmup_iters,$(1))" "$$(DACAPO_PROFILING)" \
		"$(call dacapo_case_jvm_xms,$(1))" "$(call dacapo_case_jvm_xmx,$(1))"

$(DACAPO_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME): $$(DACAPO_DTS_SOURCES) $$(DACAPO_FIRMWARE_VARS_STAMP) $$(DACAPO_GCPT_BIN) $$(DACAPO_SBI_BIN) $$(DACAPO_LINUX_IMAGE) $(DACAPO_BUILD_DIR)/$(1)/rootfs.cpio $$(DACAPO_SCRIPTS_DIR)/build-firmware-linux.sh $$(DACAPO_SCRIPTS_DIR)/dts-config.sh
	@printf '[dacapo] Assembling firmware for $(1)\n'
	@dtc_bin="$$(DACAPO_DTC)"; \
	 if [ ! -x "$$$$dtc_bin" ] && command -v dtc >/dev/null 2>&1; then dtc_bin=dtc; fi; \
	 CROSS_COMPILE="$$(DACAPO_CROSS_COMPILE)" \
	 DTC="$$$$dtc_bin" \
	 DEFAULT_DTB="$$(DACAPO_DEFAULT_DTB)" \
	 DTB_MIN_MEMORY_BYTES="$$(DACAPO_DTB_MIN_MEMORY_BYTES)" \
	 MULTIHART="$$(MULTIHART)" \
	 FIRMWARE_OUTPUT="$$(abspath $$@)" \
	 bash "$$(DACAPO_SCRIPTS_DIR)/build-firmware-linux.sh" \
		"$$(DACAPO_GCPT_BIN)" "$$(DACAPO_SBI_BUILD_DIR)" "$$(DACAPO_DTS_DIR)" \
		"$$(DACAPO_LINUX_IMAGE)" "$(DACAPO_BUILD_DIR)/$(1)"

linux/dacapo-$(1):
	@$$(MAKE) --no-print-directory -f "$$(DACAPO_RECURSE_MAKEFILE)" \
		GCPT_DEFAULT_DTB="$$(DACAPO_DEFAULT_DTB)" \
		"$(DACAPO_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME)"

WORKLOAD_PHONY_TARGETS += linux/dacapo-$(1)

$(DACAPO_IMAGE_DIR)/bin/$(1).$(LINUX_FIRMWARE_FILENAME): $(DACAPO_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME)
	@mkdir -p "$$(@D)"
	@cp "$$<" "$$@"
endef

$(foreach case,$(DACAPO_CASES),$(eval $(call add_dacapo_case,$(case))))

linux/dacapo:
	@$(MAKE) --no-print-directory -f "$(DACAPO_RECURSE_MAKEFILE)" \
		GCPT_DEFAULT_DTB="$(DACAPO_DEFAULT_DTB)" \
		$(foreach case,$(DACAPO_CASES),$(DACAPO_BUILD_DIR)/$(case)/$(LINUX_FIRMWARE_FILENAME))

dacapo-list:
	@echo $(DACAPO_CASES)

dacapo-images:
	@$(MAKE) --no-print-directory -f "$(DACAPO_RECURSE_MAKEFILE)" \
		GCPT_DEFAULT_DTB="$(DACAPO_DEFAULT_DTB)" \
		$(foreach case,$(DACAPO_CASES),$(DACAPO_IMAGE_DIR)/bin/$(case).$(LINUX_FIRMWARE_FILENAME))
	@printf '[dacapo] Output written to %s\n' "$(DACAPO_IMAGE_DIR)"

WORKLOAD_PHONY_TARGETS += linux/dacapo
.PHONY: dacapo-list dacapo-images
