# Lane

`rtl/lane/lane.sv`: 16 workers sharing one 32 KB cache, built as spec section 4
describes. The lane controller (a BriansRISCV hart in the unit) drives it through
a small register window; every miss goes out through one refill port to unit
memory.

## Cache

* 16 slices, 16 sets each, 128-byte lines: 32 KB. A line lives in exactly one
  slice, its *home*: slice = line[3:0], set = address[14:11], tag = address[63:15].
  There is no second copy anywhere in the lane, so the lane needs no coherence.
* A worker's own slice answers with no extra delay; any other slice adds
  REMOTE_DELAY (2) cycles before the slice is granted.
* Every answer is registered and comes one cycle after the access takes effect.
  The order in which accesses take effect is therefore the order in which
  workers retire them, which is what lets 16 reference models run in lockstep.
* A miss blocks its slice: write back the dirty victim, read the new line, then
  serve the worker that missed first. Other slices go on working.
* Pinned sets (PIN registers) keep their line: an access to another line in a
  pinned set goes to unit memory uncached, one word.
* LR/SC: one reservation per worker on an 8-byte granule (a 4-byte one for
  LR.W on the upper word). Any write to the granule, by anyone, clears it. A
  failed SC writes nothing and clears no other worker's reservation.
* CBO: clean, flush and inval act on the home slice. In U mode with
  menvcfg.CBIE = 01 the core turns inval into flush.

## Device region (0x0200_0000 - 0x0200_FFFF), per lane

| Offset | Register |
|---|---|
| 0x0000 + 4w | MSIP of worker w |
| 0x4000 + 8w | MTIMECMP of worker w |
| 0xBFF8 | MTIME (the unit's) |
| 0xC000 + 8w | DOORBELL of worker w: a write stores the value and raises it to the controller |

AMOs, CBOs and fetches in the device region take an access fault.

## Controller registers

| Offset | Register |
|---|---|
| 0x000 | RUN: one bit per worker; 0 holds the worker in reset |
| 0x008 | RESET_PC |
| 0x010 | STATUS: bit 16 = command engine busy |
| 0x018 | DOORBELL pending bits (write 1 to clear); ctl_irq_o while any is set |
| 0x020 | MEIP, one bit per worker |
| 0x028 | CMD: 1 prefetch CMD_ADDR, 2 clean all, 3 flush all, 4 invalidate all |
| 0x030 | CMD_ADDR |
| 0x040 - 0x058 | PIN: 256 bits, one per {slice, set} |
| 0x100 + 8w | value worker w last wrote to its DOORBELL |
| 0x200 + 8w | MTIMECMP of worker w |
| 0x300 + 8w | MSIP of worker w |

## Refill port

One full 128-byte line per transfer, with a 128-bit byte mask for writes
(uncached and write-back). The request is held until `mem_ready_i`.

## Verification

`tb/tb_lane.cpp` runs the lane with up to 16 reference models
(`tb/worker_iss.hpp`) sharing one model memory, and acts as the controller and
as unit memory (random latency, `+memlat`). Each retirement of each worker is
compared with its model. At the end the testbench stops the workers, issues
CMD clean-all, waits for STATUS bit 16, and compares all 8 MB of unit memory
with the models' memory, so a lost or misplaced write anywhere is caught.

| Target | What runs |
|---|---|
| `make lane-lint` | Verilator `-Wall` |
| `make lane-isa` | the 103 worker riscv-tests on worker 0, cached and with every set pinned (uncached) |
| `make lane-test` | `sw/lane/lane_test.S` on all 16 workers: per-worker MSIP and MTIMECMP interrupts, WFI, LR/SC and AMO counters with a barrier, CBO, doorbells (checked from the controller side, W1C too), a device-region fault; three memory latencies, one with pinned sets |
| `make lane-random` | 16 workers run one random program over overlapping data (contended lines, LR/SC, AMOs, CBO clean/flush, traps, U/M switches), with random interrupts and pinned sets |

`cbo.inval` is left out of the random programs: on a dirty shared line it
discards data by design, which a flat memory model cannot predict. The
directed test covers it on a clean line.

Bugs these tests found and fixed: a write-back that used the moving fetch
address of its owner instead of the latched miss address (an unrelated dirty
line could be overwritten); an uncached answer given to a fetch that had moved
to another line; and, in the worker, an interrupt that ended a WFI returned to
the WFI instead of the instruction after it.
