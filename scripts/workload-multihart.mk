ifndef WORKLOAD_MULTIHART_INCLUDED
WORKLOAD_MULTIHART_INCLUDED := 1
WORKLOAD_REPO_ROOT := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/..)
MULTIHART ?= 0
HARTS ?= 2
PLATFORM ?= $(if $(filter 1,$(MULTIHART)),qemu,nemu)
QEMU_DEFAULT_DTB ?= xiangshan-qemu-nemu-mem2g
LINUX_FIRMWARE_FILENAME := $(if $(filter qemu,$(PLATFORM)),fw_payload.qemu.bin,fw_payload.bin)
WORKLOAD_GCPT_BIN = $(if $(GCPT_BIN),$(GCPT_BIN),$(WORKLOAD_REPO_ROOT)/build/$(if $(filter 1,$(MULTIHART)),LibCheckpoint,LibCheckpointAlpha)/build/gcpt.bin)
WORKLOAD_SBI_BUILD_DIR = $(if $(SBI_BUILD_DIR),$(SBI_BUILD_DIR),$(WORKLOAD_REPO_ROOT)/build/$(if $(filter 1,$(MULTIHART)),opensbi-multihart,opensbi))
# Preserve the suite memory profile when selecting the QEMU device map.
workload_default_dtb = $(if $(DEFAULT_DTB),$(DEFAULT_DTB),$(if $(filter qemu,$(PLATFORM)),$(if $(filter 1,$(MULTIHART)),,$(subst xiangshan-fpga-noAIA,xiangshan-qemu-nemu,$(1))),$(1)))
MULTIHART_ROI_TIMEOUT_SEC ?= 300
WORKLOAD_MULTIHART_VARS = $(if $(filter 1,$(MULTIHART)),harts=$(HARTS);roi_timeout=$(MULTIHART_ROI_TIMEOUT_SEC))$(if $(WORKLOAD_POLICY_ENABLED),;policy=$(WORKLOAD_POLICY_VARS))
WORKLOAD_MULTIHART_INPUTS := $(addprefix $(WORKLOAD_REPO_ROOT)/scripts/,package-multihart.sh package-multihart-rootfs.py multihart-launch.sh multihart-roi.sh workload-multihart.mk)
WORKLOAD_CPUS ?=
WORKLOAD_RT_POLICY ?= off
WORKLOAD_RT_PRIORITY ?= 50
WORKLOAD_POLICY_DEBUG ?= 0
WORKLOAD_CHRT_BUSYBOX ?= $(if $(BUILDROOT_DIR),$(BUILDROOT_DIR),$(WORKLOAD_REPO_ROOT)/build/buildroot)/output/target/bin/busybox
export WORKLOAD_CPUS WORKLOAD_RT_POLICY WORKLOAD_RT_PRIORITY WORKLOAD_POLICY_DEBUG WORKLOAD_CHRT_BUSYBOX
WORKLOAD_POLICY_ENABLED = $(if $(strip $(WORKLOAD_CPUS)$(filter-out off,$(WORKLOAD_RT_POLICY))),1,)
WORKLOAD_POLICY_VARS = $(if $(WORKLOAD_POLICY_ENABLED),cpus=$(WORKLOAD_CPUS);rt=$(WORKLOAD_RT_POLICY);prio=$(if $(filter fifo rr,$(WORKLOAD_RT_POLICY)),$(WORKLOAD_RT_PRIORITY));debug=$(WORKLOAD_POLICY_DEBUG);chrt=$(if $(filter fifo rr,$(WORKLOAD_RT_POLICY)),$(WORKLOAD_CHRT_BUSYBOX):$(shell stat -Lc '%s:%Y' "$(WORKLOAD_CHRT_BUSYBOX)" 2>/dev/null)))
WORKLOAD_POLICY_INPUTS := $(addprefix $(WORKLOAD_REPO_ROOT)/scripts/,package-workload-policy.py workload-exec.sh workload-policy.sh) $(if $(filter fifo rr,$(WORKLOAD_RT_POLICY)),$(wildcard $(WORKLOAD_CHRT_BUSYBOX)))
WORKLOAD_MULTIHART_INPUTS += $(if $(WORKLOAD_POLICY_ENABLED),$(WORKLOAD_POLICY_INPUTS))
export MULTIHART HARTS MULTIHART_ROI_TIMEOUT_SEC
ifeq ($(filter $(PLATFORM),nemu qemu),)
$(error PLATFORM must be either nemu or qemu)
endif
ifeq ($(MULTIHART),1)
ifneq ($(PLATFORM),qemu)
$(error MULTIHART=1 requires PLATFORM=qemu)
endif
ifeq ($(filter $(HARTS),$(shell seq 2 128)),)
$(error HARTS must be an integer in the range 2..128 when MULTIHART=1)
endif
ifeq ($(strip $(DEFAULT_DTB)),)
$(error DEFAULT_DTB must be specified when MULTIHART=1)
endif
endif
endif
