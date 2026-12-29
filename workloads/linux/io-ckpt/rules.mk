IO_DIR := workloads/linux/io-ckpt
IO_BUILD_DIR ?= build/linux-workloads/io-ckpt
IO_BR := $(abspath $(BUILDROOT_DIR)/output)
IO_DPDK := build/linux-workloads/dpdk
IO_ROCKS := $(IO_BUILD_DIR)/rocksdb
IO_SBI := $(IO_BUILD_DIR)/opensbi/build/platform/generic/firmware/fw_jump.bin

# Keep the scalar db_bench separate from the normal RVA23 package.
$(IO_ROCKS)/download/sentinel: workloads/linux/rocksdb/links.txt scripts/download-files.sh
	bash scripts/download-files.sh workloads/linux/rocksdb $(@D)

$(IO_ROCKS)/common.stamp: $(IO_ROCKS)/download/sentinel workloads/linux/rocksdb/build.sh \
		workloads/linux/rocksdb/randomtransaction-set-name.patch $(IO_DIR)/rocksdb.patch \
		$(IO_DIR)/clock.c scripts/build-workload-linux.sh
	CROSS_COMPILE="$(ROCKSDB_CROSS_COMPILE)" ROCKSDB_GCPT=1 \
	ROCKSDB_MARCH=rv64gc_zba_zbb ROCKSDB_OPT_FLAGS="-O3 -fno-tree-vectorize" \
	bash scripts/build-workload-linux.sh workloads/linux/rocksdb $(IO_ROCKS) --stage

$(IO_SBI): $(SBI_BIN) $(IO_DIR)/clint.patch
	DEFAULT_DTB=xiangshan-io-scalar DTS_TEMPLATE_DIR=$(abspath $(IO_BUILD_DIR)/dts) \
	CROSS_COMPILE="$(ROCKSDB_CROSS_COMPILE)" bash scripts/build-sbi.sh \
		bootloader/opensbi $(IO_BUILD_DIR)/opensbi $(IO_DIR)/clint.patch

.PHONY: linux/io-ckpt
linux/io-ckpt: $(GCPT_BIN) $(LINUX_IMAGE) $(IO_SBI) $(IO_DPDK)/common.stamp $(IO_ROCKS)/common.stamp
	CROSS_COMPILE="$(IO_BR)/host/bin/riscv64-linux-" DTC="$(IO_BR)/host/bin/dtc" \
	bash $(IO_DIR)/package.sh $(IO_BUILD_DIR) $(IO_DPDK)/source/build \
		$(GCPT_BIN) $(SBI_BUILD_DIR) $(LINUX_IMAGE)
