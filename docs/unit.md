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
* **Unit RAM**: 8 MB at `0x8000_0000`. The controllers share one round-robin
  bus (one access per cycle; stores broadcast to every L1D; atomics done in the
  bus). The lanes' refill ports read a whole line in `MEM_LAT` cycles; a lane's
  line write takes the bus for 16 cycles, one doubleword each, broadcast to the
  L1Ds like a store. So controllers always see what lanes wrote back. Lane
  caches are not snooped: software invalidates a lane (CMD 4) before giving it
  new data and cleans it (CMD 2) before reading its results.
* CLINT `0x0200_0000` (mtime also drives every lane), PLIC `0x0C00_0000`,
  16550 UART `0x1000_0000`.

Device ordering: the controllers are out of order, so software puts a fence
between a device write and a device read that depends on it (`fence o, i` in
the bare-metal test; Linux's `writeq`/`readq` and lanerun's `fence iorw, iorw`).

## Linux in 8 MB

`sw/unit/linux/build.sh NL` builds OpenSBI 1.6 + Linux 6.12 (SMP) + BusyBox:

| Item | Size |
|---|---|
| kernel Image, initramfs (gzip) inside | 2.9 MB |
| BusyBox, ~50 applets, static glibc | 1.0 MB |
| lanerun (raw system calls, no libc) | 5 KB |
| after boot, 3 controllers | 2.0 MB free, 1.6 MB available |

What made it fit, each found by a failed boot:

1. The BriansRISCV image (4.3 MB, full BusyBox) ran out of memory at 0.4 s:
   a BusyBox of ~50 applets, a gzip-compressed initramfs, no EFI, no vector
   extension, no kernel debugging. OpenSBI's copy of the device tree goes to
   `0x807F0000` (its default address lies beyond 8 MB).
2. Out of memory at 4.5 s creating the 256 legacy ptys: no ptys, no input
   layer, `BASE_SMALL`, one 8250 port, `NR_CPUS=17`.
3. `/init` could not fork: the kernel sizes `threads-max` from RAM (about 30
   in 8 MB), fewer than the kernel threads of three CPUs. The command line sets
   `sysctl.kernel.threads-max=512`.

**Result** (`make unit-linux`, log in [`docs/logs/unit-linux-boot.log`](logs/unit-linux-boot.log)): SMP Linux on
3 controllers with 2 lanes boots to the shell, runs `lanerun 2 0 & lanerun 2 1
& wait` (both lanes at once, from two processes on different CPUs) and then
`lanerun 2 1 0`; all 64 worker results and doorbells are correct. 52.7 million
cycles; all 176.7 million controller instructions, OpenSBI and kernel
included, checked one by one against the reference model.

The device tree (`gen_dts.py`) reserves `0x807E_0000`-`0x807E_FFFF` (64 KB, no-map)
for lane jobs and lists the lanes. `lanerun NL LANE...` (user space, through
`/dev/mem`) writes the job there, invalidates each lane, starts its 16 workers,
waits for all 16 doorbells, stops them, cleans the lane and checks every
result and doorbell value.

**17 controllers in 8 MB do not fit yet.** Each controller costs Linux about
150-200 KB (per-CPU area, idle task, about six per-CPU kernel threads with
16 KB stacks). 14 more controllers than the tested 3 is 2-3 MB, more than the
1.6 MB available. The ways out, for step 5: give Linux the unit's HBM
partition as a second memory node (spec 5.1 already maps it at
`0x1_0000_0000`), so the 8 MB holds the kernel and the HBM the rest; or bring
fewer controllers into Linux (the lane controllers run bare-metal loops under
the unit controller's Linux, as in `unit_test.S`).

## Tests

| Target | What runs |
|---|---|
| `make unit-lint` | the full unit (16 lanes, 17 controllers) under Verilator `-Wall`: unit, lane and worker RTL clean |
| `make unit-test` | `sw/unit/unit_test.S`: every lane controller drives its own lane at the same time, twice (stop, reset, restart), checking all 16 results, doorbell values and W1C; every controller instruction in lockstep with the reference model, lane write-backs mirrored into the model memory |
| `make unit-linux` | boots SMP Linux on the unit and, from the shell, runs lanerun on two lanes at once (two processes), then on all lanes from one process |
