# DPDK Linux workload

Install Meson, Ninja, pkg-config and Python pyelftools on the host, then run
`make linux/dpdk`. Set `JOBS` to limit Ninja parallelism.

The Buildroot RISC-V toolchain cross-compiles DPDK 26.11 for RV64GC. The
firmware at `build/linux-workloads/dpdk/fw_payload.bin` includes two static
executables, `/usr/bin/dpdk-test` and `/usr/bin/dpdk-testpmd`.

At boot, the single-hart guest runs `ring_autotest` without PCI devices or
huge pages and passes the exit code to `nemu-trap`. The default device tree
is `xiangshan-fpga-noAIA` (2 GiB) because the static data in `dpdk-test`
alone exceeds 128 MiB. Use `DEFAULT_DTB` to select another compatible board.

To try the null driver without a physical NIC on a two-core RISC-V Linux
system, run the following command.

```sh
dpdk-testpmd -l 0-1 --no-pci --no-huge --no-shconf --no-telemetry \
  --vdev=net_null0 -- -i --total-num-mbufs=2048
```

Use `show port info all` to inspect the port and `quit` to exit.
