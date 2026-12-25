DB_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
include $(DB_DIR)/../../../scripts/workload-multihart.mk
DB_SCRIPTS := $(WORKLOAD_REPO_ROOT)/scripts
DB_BUILD_DIR ?= $(WORKLOAD_REPO_ROOT)/build/linux-workloads/db
DB_IMAGE_DIR ?= $(WORKLOAD_REPO_ROOT)/build/images/db
DB_CASES := pg-smallbank pg-sibench pg-twitter pg-ycsb pg-sysbench mysql-sysbench
DB_PROFILING ?= $(or $(PROFILING),1)
DB_DTB ?= $(call workload_default_dtb,xiangshan-fpga-noAIA-mem16g-novec)
DB_GCPT_BIN ?= $(WORKLOAD_GCPT_BIN)
DB_SBI_BUILD_DIR ?= $(WORKLOAD_SBI_BUILD_DIR)
DB_LINUX_IMAGE ?= $(LINUX_IMAGE)
DB_CROSS_COMPILE ?= $(or $(CROSS_COMPILE),$(abspath $(BUILDROOT_DIR))/output/host/bin/riscv64-linux-)
DB_DTC ?= $(or $(DTC),$(abspath $(BUILDROOT_DIR))/output/host/bin/dtc)
DB_SPLIT = $(strip $(DB_SERVER_CPUS) $(DB_CLIENT_CPUS))
export DB_SERVER_CPUS DB_CLIENT_CPUS DB_WARMUP_SEC DB_ROI_SEC DB_SCALE DB_TABLES DB_TABLE_SIZE
WORKLOAD_DIRS += $(DB_BUILD_DIR)

# Keep downloads and runtime archives independent of case and launch policy.
DB_LAYERS := common pg mysql benchbase sysbench
$(foreach l,$(DB_LAYERS),$(DB_BUILD_DIR)/download/$(l)/sentinel): $(DB_BUILD_DIR)/download/%/sentinel: $(DB_DIR)/%/links.txt $(DB_SCRIPTS)/download-files.sh
	@mkdir -p "$(@D)"
	@bash "$(DB_SCRIPTS)/download-files.sh" "$(DB_DIR)/$*" "$(@D)"

DB_TOOLCHAIN_ID := $(shell printf '%s\n' '$(DB_CROSS_COMPILE)' | sha256sum | cut -d' ' -f1)
$(DB_BUILD_DIR)/compiler.$(DB_TOOLCHAIN_ID).stamp:
	@mkdir -p "$(@D)"
	@rm -f "$(@D)"/compiler.*.stamp
	@touch "$@"

$(DB_BUILD_DIR)/common.tar: $(DB_DIR)/../mysql-benchbase/nemu-trap.c $(DB_BUILD_DIR)/compiler.$(DB_TOOLCHAIN_ID).stamp
ifeq ($(strip $(CROSS_COMPILE)),)
ifeq ($(origin DB_CROSS_COMPILE),file)
$(DB_BUILD_DIR)/common.tar: $(TOOLCHAIN_WRAPPER)
endif
endif
$(DB_BUILD_DIR)/benchbase.tar: $(DB_DIR)/benchbase/roi.patch
$(foreach l,$(DB_LAYERS),$(DB_BUILD_DIR)/$(l).tar): $(DB_BUILD_DIR)/%.tar: $(DB_BUILD_DIR)/download/%/sentinel $(DB_DIR)/build.sh
	@printf '[db] Building %s\n' "$*"
	@CROSS_COMPILE="$(DB_CROSS_COMPILE)" bash "$(DB_DIR)/build.sh" "$*" "$(DB_BUILD_DIR)/download/$*" "$(@D)"

$(DB_BUILD_DIR)/common.stamp: $(DB_BUILD_DIR)/common.tar
	@touch "$@"

db_engine = $(firstword $(subst -, ,$(1)))
db_driver = $(if $(filter %-sysbench,$(1)),sysbench,benchbase)
db_run_hash = $(shell printf '%s\n' '$(WORKLOAD_MULTIHART_VARS)' '$(DB_SERVER_CPUS):$(DB_CLIENT_CPUS)' \
	'$(if $(DB_SPLIT),$(WORKLOAD_POLICY_DEBUG))' '$(DB_WARMUP_SEC):$(DB_ROI_SEC):$(DB_PROFILING)' \
	'$(if $(filter %-sysbench,$(1)),$(DB_TABLES):$(DB_TABLE_SIZE),$(DB_SCALE))' | sha256sum | cut -d' ' -f1)
DB_FW_HASH := $(shell printf '%s\n' '$(DB_DTB)' '$(DTS_ISA_CONFIG)' '$(DTS_BOOTARGS)' '$(MULTIHART):$(HARTS)' | sha256sum | cut -d' ' -f1)
DB_FW_INPUTS := $(DB_GCPT_BIN) $(DB_SBI_BUILD_DIR)/build/platform/generic/firmware/fw_jump.bin $(DB_LINUX_IMAGE) \
	$(DB_SCRIPTS)/build-firmware-linux.sh $(DB_SCRIPTS)/dts-config.sh $(GCPT_DTS_SOURCES) \
	$(wildcard $(WORKLOAD_REPO_ROOT)/dts/$(DB_DTB).dts.in)
DB_PACKAGE_INPUTS := $(addprefix $(DB_DIR)/,package-case.sh configure.py run.sh launch.sh begin-roi.sh \
	multihart.conf package-scheduling.py check-policy.sh) $(DB_DIR)/../mysql-benchbase/gen_benchbase_xml.py \
	$(WORKLOAD_MULTIHART_INPUTS) $(if $(DB_SPLIT),$(WORKLOAD_POLICY_INPUTS))

# On a cold RT build the Buildroot image target produces the chrt provider.
ifneq ($(filter fifo rr,$(WORKLOAD_RT_POLICY)),)
ifeq ($(abspath $(WORKLOAD_CHRT_BUSYBOX)),$(abspath $(BUILDROOT_DIR)/output/target/bin/busybox))
DB_PACKAGE_INPUTS += $(DB_LINUX_IMAGE)
endif
endif

define add_db_case
$(DB_BUILD_DIR)/$(1)/run.$(call db_run_hash,$(1)).stamp:
	@mkdir -p "$$(@D)"
	@rm -f "$$(@D)"/run.*.stamp
	@touch "$$@"

$(DB_BUILD_DIR)/$(1)/rootfs.cpio: $(DB_BUILD_DIR)/$(1)/run.$(call db_run_hash,$(1)).stamp $(DB_PACKAGE_INPUTS) \
		$(DB_BUILD_DIR)/common.stamp $(DB_BUILD_DIR)/$(2).tar $(DB_BUILD_DIR)/$(3).tar \
		$(DB_DIR)/$(2)/run.sh $(DB_DIR)/$(3)/run.sh
	@printf '[db] Packaging $(1)\n'
	@bash "$(DB_DIR)/package-case.sh" "$(DB_BUILD_DIR)" "$(1)" "$(DB_PROFILING)"

$(DB_BUILD_DIR)/$(1)/firmware.$(DB_FW_HASH).stamp:
	@mkdir -p "$$(@D)"
	@rm -f "$$(@D)"/firmware.*.stamp
	@touch "$$@"

$(DB_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME): $(DB_BUILD_DIR)/$(1)/rootfs.cpio $(DB_FW_INPUTS) $(DB_BUILD_DIR)/$(1)/firmware.$(DB_FW_HASH).stamp
	@printf '[db] Assembling $(1)\n'
	@DTC="$(DB_DTC)" DEFAULT_DTB="$(DB_DTB)" DTB_MIN_MEMORY_BYTES=17179869184 FIRMWARE_OUTPUT="$$@" \
	bash "$(DB_SCRIPTS)/build-firmware-linux.sh" "$(DB_GCPT_BIN)" "$(DB_SBI_BUILD_DIR)" \
		"$$(@D)/generated-dts" "$(DB_LINUX_IMAGE)" "$$(@D)"

linux/db-$(1): $(DB_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME)
$(DB_IMAGE_DIR)/bin/$(1).$(LINUX_FIRMWARE_FILENAME): $(DB_BUILD_DIR)/$(1)/$(LINUX_FIRMWARE_FILENAME)
	@mkdir -p "$$(@D)"
	@cp "$$<" "$$@"
WORKLOAD_PHONY_TARGETS += linux/db-$(1)
endef

$(foreach c,$(DB_CASES),$(eval $(call add_db_case,$(c),$(call db_engine,$(c)),$(call db_driver,$(c)))))
linux/db: $(addprefix linux/db-,$(DB_CASES))
db-list:
	@echo $(DB_CASES)
db-images: $(foreach c,$(DB_CASES),$(DB_IMAGE_DIR)/bin/$(c).$(LINUX_FIRMWARE_FILENAME))
WORKLOAD_PHONY_TARGETS += linux/db
.PHONY: db-list db-images
