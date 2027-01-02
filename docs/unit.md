# Unit

`rtl/unit/unit.sv`: one unit as spec section 5 describes it, parameterized by
the number of lanes `NL` (16 on the die; simulated at 2 and 4).

* **Controllers**: NL + 1 BriansRISCV harts (RV64GC, M/S/U, Sv39), each a tile
  with an 8 KB L1I and an 8 KB write-through L1D (`rtl/controller`, vendored
  from BriansRISCV, the L1I from BriansChip, see `rtl/controller/VENDOR.md`). Hart 0 is the unit controller, hart k + 1 lane
  controller k. In simulation they are built 2-wide with a 32-entry ROB
  (`CTRL_VFLAGS`), close to the spec's small in-order controllers.
* **Lanes**: NL lanes of 16 workers (`docs/lane.md`). Lane k's registers are at
  `0x2000_0000 + (k << 20)`; its doorbells raise PLIC source `2 + k`; its
  workers' hart ids are `NL + 1 + 16k + w`.
* **Unit memory**: the 8 MB unit RAM at `0x8000_0000` and the unit's HBM
  partition at `0x1_0000_0000` (255 MB on the die, `UNIT_HBM_MB` in
  simulation, 64 by default). Page tables and code may live in either, and lanes
  cache both. A unit simulated on its own keeps the partition as behavioral
  memory, cached by the L1Ds like the RAM. On the die (`HBM_VIA_DIE`, or
  `make unit-test-hbm` here) it is the unit's slice of the die's HBM, reached over
  the die port through the row's mega-lane cache, which does the data caching
  ([`die.md`](die.md)). The die's shared HBM is also
  on the unit's die port, below. The
  controllers share one round-robin bus (one access per cycle; stores
  broadcast to every L1, which update (L1D) or drop (L1I) the line; atomics done
  in the bus). The lanes' refill ports
  read a whole line in `MEM_LAT` cycles; a lane's line write takes the bus for
  16 cycles, one doubleword each, broadcast to the L1Ds like a store. So
  controllers always see what lanes wrote back. Lane caches are not snooped:
  software invalidates a lane (CMD 4) before giving it new data and cleans it
  (CMD 2) before reading its results.
* CLINT `0x0200_0000` (mtime also drives every lane), PLIC `0x0C00_0000`,
  16550 UART `0x1000_0000`. PLIC source 1 is the UART, `2 + k` lane k, and 30 the
  die: a cluster has written this unit's mailbox (its network's doorbell,
  [`die.md`](die.md)); it is 0 on a unit by itself.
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

**With the partition on the die** (`make unit-linux-hbm`, log in
[`docs/logs/unit-linux-die-hbm-boot.log`](logs/unit-linux-die-hbm-boot.log)): the
same image, 3 controllers and 2 lanes, with the 64 MB behind the die port, so
most of what the kernel allocates, page tables and all user code come over it.
It boots to the shell in 18.5 s of kernel time, against under 2 s with the
partition inside the unit: the L1Ds do not cache the partition, so every load and
store there is a die-port access. Every controller instruction was checked
against the model up to there. The run was stopped while the shell was writing a
1 MB file, before its lane jobs; `make unit-test-hbm` covers those on bare metal.

The first result above is from before the controllers had instruction caches;
this one, the full unit below and the bare-metal tests are with them.

**Full unit** (`make unit-linux-full`, log in
[`docs/logs/unit16-linux-boot.log`](logs/unit16-linux-boot.log), run on a
MacBook Air M5): SMP Linux on all 17 controllers (`smp:
Brought up 1 node, 17 CPUs`), 8 MB + 64 MB (48 MB total, 42 MB free after
boot), with 16 lanes and 256 workers. From the shell, 16 `lanerun` processes
drive all 16 lanes at once, then one process drives them all again in reverse
order; all 512 worker results and doorbells are correct. 393.2 million
cycles; all 3.95 billion controller instructions, OpenSBI and kernel
included, checked one by one against the reference model. This run is with the
controllers as they are now: instruction caches, the 96-entry register file and
two ALU pipes (`BRV_PREGS=96`, `BRV_ALU=2`). Earlier runs, for comparison: 324.7
million cycles and 3.51 billion instructions before the instruction caches;
381.6 million and 3.82 billion with them, before the register file and ALU
pipes were cut down.

The bare-metal unit test also passes at full size (`make unit-test
UNIT_LANES=16`: 94 thousand cycles, 1.2 million controller instructions).

## Tests

| Target | What runs |
|---|---|
| `make unit-lint` | the full unit (16 lanes, 17 controllers) under Verilator `-Wall`: unit, lane and worker RTL clean |
| `make unit-test [UNIT_LANES=16]` | `sw/unit/unit_test.S`: every lane controller drives its own lane at the same time, twice (stop, reset, restart; the second job and its results in HBM); the unit controller checks loads, stores, AMOs and LR/SC at both ends of HBM; every controller adds to shared counters there with LR/SC and AMOs, runs code from there, and the unit controller rewrites code there and runs S mode with its page table there; checking all 16 results, doorbell values and W1C; every controller instruction in lockstep with the reference model, lane write-backs mirrored into the model memory |
| `make unit-test-hbm` | the same program with the partition on the die, at two die-port latencies ([`die.md`](die.md)) |
| `make unit-linux-hbm` | the Linux boot below with the partition on the die |
| `make unit-linux` | boots SMP Linux on the unit and, from the shell, runs lanerun on two lanes at once (two processes), then on all lanes from one process |
