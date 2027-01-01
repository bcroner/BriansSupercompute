# Controller RTL (vendored)

The unit's 17 controllers are BriansRISCV harts. These files are copied
unchanged from [bcroner/BriansRISCV](https://github.com/bcroner/BriansRISCV)
at commit `91030e2` (RV64GC, M/S/U, Sv39, PMP, boots OpenSBI and SMP Linux):

* `pkg/`, `frontend/`, `backend/`, `core/`, `mem/`: the core and its L1D
* `riscv_soc_tile.sv`, `uart16550.sv`, `plic.sv`: tile, UART, PLIC

`rtl/unit/unit.sv` is derived from BriansRISCV's `rtl/soc/riscv_quad_cluster.sv`
(its bus, CLINT and atomics), with the lanes and the lane memory port added.
`tb/controller/brv_harness.hpp` and `rv64_iss.hpp` are BriansRISCV's lockstep
harness and reference model; the harness gained a `pre_edge` hook so the unit
testbench can mirror lane write-backs into the model memory.

Fix bugs in BriansRISCV first and copy them here, so the two stay the same.

`mem/l1i_cache.sv` and the arrangement of `riscv_soc_tile.sv` (two L1s sharing
one bus port) come from BriansChip (`rtl/cpu/`), at 8 KB, with three changes:
the core says when a fetch address is one that translation and PMP allow
(`imem_req_o` on `riscv_mclass_top.sv`), so no line is read from anywhere else;
the tile's arbiter lets go if the cache that holds it withdraws; and `MEM2` is
split into where page tables may live and what the L1D caches.

## Local change, to go into BriansRISCV

`backend/rob_640.sv`: an interrupt no longer preempts a load or store at the
ROB head whose data-port request is already out and not yet answered
(`hd_issued`). BriansRISCV's own cluster answers device accesses in one cycle,
so it never sees the case; here the unit's and the clusters' die ports take
many cycles, the device may already have performed the access when the
interrupt came, and the core performed it again after the trap. Found under
Linux on the host cluster (`make die-linux`): a timer interrupt during a
`LOAD_DATA` store advanced `LOAD_ADDR` twice and shifted the units' programs by
8 bytes, so they found no witness. The same change belongs in BriansRISCV, so
the two copies stay the same.
