# Unit

`rtl/unit/unit.sv`: one unit as spec section 5 describes it, parameterized by
the number of lanes `NL` (16 on the die; simulated at 2 and 4).

* **Controllers**: NL + 1 BriansRISCV harts (RV64GC, M/S/U, Sv39), each a tile
  with its write-through L1D (`rtl/controller`, vendored from BriansRISCV, see
  `rtl/controller/VENDOR.md`). Hart 0 is the unit controller, hart k + 1 lane
  controller k. In simulation they are built 2-wide with a 32-entry ROB
  (`CTRL_VFLAGS`), close to the spec's small in-order controllers.
* **Lanes**: NL lanes of 16 workers (`docs/lane.md`). Lane k's registers are at
  `0x2000_0000 + (k << 20)`; its doorbells raise PLIC source `2 + k`; its
  workers' hart ids are `NL + 1 + 16k + w`.
* **Unit memory**: the 8 MB unit RAM at `0x8000_0000` and the unit's HBM
  partition at `0x1_0000_0000` (128 MB on the die, `UNIT_HBM_MB` in
  simulation, 64 by default). Both are behavioral here and treated alike: the
  L1Ds cache both, page tables may live in either, lanes cache both. The
  partition is the unit's dedicated port to its part of the die's HBM; the
  die also reaches it from outside through the `pp_*` port, at its place in
  the die's HBM map, and refuses the unit any other partition
  ([`die.md`](die.md)). The die's shared HBM, through the mega-lane cache, is
  on the unit's die port, below. The
  controllers share one round-robin bus (one access per cycle; stores
  broadcast to every L1D; atomics done in the bus). The lanes' refill ports
  read a whole line in `MEM_LAT` cycles; a lane's line write takes the bus for
  16 cycles, one doubleword each, broadcast to the L1Ds like a store. So
  controllers always see what lanes wrote back. Lane caches are not snooped:
  software invalidates a lane (CMD 4) before giving it new data and cleans it
  (CMD 2) before reading its results.
* CLINT `0x0200_0000` (mtime also drives every lane), PLIC `0x0C00_0000`,
  16550 UART `0x1000_0000`.
* **Die port**: `0x40_0000_0000` and up leaves the unit (`ext_*` ports): the
  die's HBM through the mega-lane cache, the unit's mailbox and mega-lane
  clean/flush ([`die.md`](die.md)). Uncached, one doubleword at a time; the
  controller waiting for it holds its grant while the others use the bus.

Device ordering: the controllers are out of order, so software puts a fence
between a device write and a device read that depends on it (`fence o, i` in
the bare-metal test; Linux's `writeq`/`readq` and lanerun's `fence iorw, iorw`).

## Linux: kernel in the 8 MB, memory in HBM

`sw/unit/linux/build.sh NL` (with `HBM_MB`) builds OpenSBI 1.6 + Linux 6.12
(SMP) + BusyBox. The device tree (`gen_dts.py`) gives Linux both the 8 MB and
the HBM partition as memory; the kernel image runs from the 8 MB and, since
memblock allocates top-down, most of what the kernel and user space allocate
lands in HBM. The top 64 KB of HBM is reserved (no-map) for lane jobs.

| Item | Size |
|---|---|
| kernel Image, initramfs (gzip) inside | 2.9 MB |
| BusyBox, ~50 applets, static glibc | 1.0 MB |
| lanerun (raw system calls, no libc) | 5 KB |
| after boot, 3 controllers, 8 MB + 64 MB | 46 MB free, 45 MB available |

Boot by boot, what it took:

1. 8 MB only. The BriansRISCV image (4.3 MB, full BusyBox) ran out of memory
   at 0.4 s: a BusyBox of ~50 applets, a gzip-compressed initramfs, no EFI, no
   vector extension, no kernel debugging. OpenSBI's copy of the device tree
   goes to `0x807F0000` (its default address lies beyond 8 MB).
2. Out of memory at 4.5 s creating the 256 legacy ptys: no ptys, no input
   layer, `BASE_SMALL`, one 8250 port, `NR_CPUS=17`.
3. `/init` could not fork: the kernel sizes `threads-max` from RAM (about 30
   in 8 MB). The command line sets `sysctl.kernel.threads-max=512`.
   With these, 3 controllers ran in the 8 MB alone (1.6 MB left; log in
   [`docs/logs/unit-linux-boot.log`](logs/unit-linux-boot.log)). That leaves no
   room for 17 controllers (150-200 KB each), hence HBM.
4. With HBM: `swiotlb=noforce`, or the kernel carves DMA bounce buffers out of
   the only memory below 4 GB, the 8 MB (nothing here does DMA).
5. FLATMEM spent 32 MB on the struct pages of the 2 GB hole between RAM and
   HBM: SPARSEMEM. (SPARSEMEM still sets aside about 16 MB, in HBM, for its
   section table sized for 56-bit physical addresses; capping the kernel's
   `MAX_PHYSMEM_BITS` at 33 for this platform would return it.)

`lanerun NL LANE...` (user space, through `/dev/mem`) writes the job to the
reserved HBM region, invalidates each lane, starts its 16 workers, waits for
all 16 doorbells, stops them, cleans the lane and checks every result and
doorbell value. So the workers run from HBM and write their results there.

**Result** (`make unit-linux`, log in
[`docs/logs/unit-linux-hbm-boot.log`](logs/unit-linux-hbm-boot.log)): SMP
Linux on 3 controllers with 2 lanes, 8 MB + 64 MB (50 MB total, 46 MB free
after boot), boots to the shell, writes a 1 MB file to tmpfs (in HBM), runs
`lanerun 2 0 & lanerun 2 1 & wait` (both lanes at once, from two processes on
different CPUs) and then `lanerun 2 1 0`; all 64 worker results and doorbells
are correct, with the job and its results in HBM. 136 million cycles; all 448
million controller instructions, OpenSBI and kernel included, checked one by
one against the reference model.

17 controllers: the per-controller cost (150-200 KB) now comes out of HBM, so
a full unit's Linux has room. At full size the bare-metal unit test passes
(`make unit-test UNIT_LANES=16`: 17 controllers, 16 lanes, 256 workers, every
lane driven at once, twice, jobs in RAM and HBM; 94 thousand cycles, 1.2
million controller instructions checked). Linux at full size is not
simulated: the full unit runs at about 385 cycles per second here (the 3-
controller unit at 19,000), so a boot of about 100 million cycles would take
three days. The 17-controller image builds (`build.sh 16`) and starts; it is
checked in as `prebuilt/unit16-fw_payload.bin` so the full-size boot can run
on any machine with Verilator: `make unit-linux-full` (on a Mac,
`caffeinate -i make unit-linux-full`, console in `build/unit16-linux.log`).

## Tests

| Target | What runs |
|---|---|
| `make unit-lint` | the full unit (16 lanes, 17 controllers) under Verilator `-Wall`: unit, lane and worker RTL clean |
| `make unit-test [UNIT_LANES=16]` | `sw/unit/unit_test.S`: every lane controller drives its own lane at the same time, twice (stop, reset, restart; the second job and its results in HBM); the unit controller checks loads, stores, AMOs and LR/SC at both ends of HBM; checking all 16 results, doorbell values and W1C; every controller instruction in lockstep with the reference model, lane write-backs mirrored into the model memory |
| `make unit-linux` | boots SMP Linux on the unit and, from the shell, runs lanerun on two lanes at once (two processes), then on all lanes from one process |
