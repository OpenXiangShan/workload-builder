# dpdk-test reserves about 240 MiB of BSS before running any test.
$(eval $(call add_workload_linux,dpdk,xiangshan-fpga-noAIA))
