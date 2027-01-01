# Synthesis

Measured sizes for the die's blocks, in place of the rough counts README
section 8 started from. `synth/` holds the flow; `make synth` runs it.

**What this is.** Each block goes through Yosys to the ASAP7 7.5-track RVT
library (an open, predictive 7 nm cell library; typical corner) with ABC as the
mapper. From the mapped netlist: cells, cell area, NAND2 equivalents (area over
the area of `NAND2xp5`), a transistor count at 4 per NAND2 equivalent,
flip-flops, and the longest path ABC's timer finds between registers.

**What it is not.** Not N2, not placed or routed, no wire load, no clock tree,
no retiming, and ABC is not a timing-closure tool: the path lengths say where
the long paths are, not what clock the die would run at. The transistor counts
are what to carry to section 8, since they do not depend on the library;
section 8 converts them to N2 area at its assumed density.

## How the hierarchy is counted

Each block is synthesized with the blocks below it left as boxes, so a block's
total is its own logic plus its children's, times how many of each it holds
(`synth/rollup.py`). Memories that are SRAM in silicon stay memories: a box,
counted in bits, not as flip-flops and multiplexers.

* The lane's cache lines had to move to make that possible. They were two
  arrays inside `lane.sv`, written from the middle of each slice's state
  machine; Yosys had no way to see a memory there and was at 8 GB turning
  262,144 bits into flip-flops when it was stopped. They are now
  `rtl/lane/lane_line_ram.sv`, one per slice (16 lines and their tags, one read
  port, a doubleword write and a whole-line write), which is also what a
  tapeout needs in order to put a macro there. The lane's tests pass unchanged
  on it (`lane-isa`, `lane-test`, `lane-random` in lockstep with the model, the
  unit tests and the die run).
* The controllers' L1s keep their lines in arrays with a reset, which is
  flip-flops to a synthesis tool. They are synthesized at 4 lines and the
  lines' own flip-flops taken out, which leaves the control.
* The controller is synthesized as the die builds it (`BRV_WIDTH=2`,
  `BRV_ROB=32`, `BRV_PREGS=96`, `BRV_ALU=2`, everything else at BriansRISCV's defaults).
  `docs/synth/` holds each block's result; `pregs384/` and `alu6/` the blocks
  that differ in the two earlier configurations discussed below.

## Results

| block | its own logic (transistors) | with what it holds | flip-flops | critical path (ps) |
|---|---|---|---|---|
| worker | 319.8 k | 319.8 k | 4,755 | 2149 |
| lane | not synthesized | 5.12 M | 76,080 |  |
| pmp_check | 98.3 k | 98.3 k | 0 | 1420 |
| tlb | 83.1 k | 83.1 k | 1,316 | 488 |
| fetch | 59.0 k | 59.0 k | 1,001 | 1197 |
| tage | 235.0 k | 235.0 k | 4,416 | 753 |
| decode | 9.2 k | 9.2 k | 0 | 786 |
| rename | 62.8 k | 62.8 k | 924 | 479 |
| issue queue | not synthesized | 0.0 k | 0 |  |
| register file | 535.6 k | 535.6 k | 6,144 | 470 |
| execute | 415.6 k | 415.6 k | 283 | 2197 |
| fpu | 261.3 k | 261.3 k | 390 | 10023 |
| rob | 926.5 k | 1.38 M | 17,431 | 1566 |
| l1i control | 66.3 k | 66.3 k | 70 | 661 |
| l1d control | 86.3 k | 86.3 k | 4 | 498 |
| core | 2.5 k | 3.08 M | 31,515 | 921 |
| controller | 1.4 k | 3.24 M | 31,592 | 172 |
| plic | 66.2 k | 66.2 k | 439 | 2979 |
| uart | 2.3 k | 2.3 k | 55 | 120 |
| unit | not synthesized | 136.88 M | 1,754,344 |  |
| unit clock | 0.6 k | 0.6 k | 11 | 142 |
| unit crossing | 13.5 k | 13.5 k | 350 | 161 |
| pcie link | 56.3 k | 56.3 k | 1,241 | 1039 |
| host cluster | 40.1 k | 13.05 M | 127,319 | 1390 |
| die controller cluster | 40.1 k | 55.12 M | 538,015 | 1390 |
| mesh | not synthesized | 0.0 k | 0 |  |
| die | not synthesized | 35.11 B | 449,871,055 |  |

A block marked *not synthesized* adds nothing of its own to the totals of the blocks above it (see below).

## What the numbers say

**The worker is at the bottom of its estimate.** 0.32 million transistors
against section 8's 0.3-0.8 million, register file included (2,048 of its 4,755
flip-flops). 65,536 of them are 21.0 billion.

**The controller was above the top of its estimate, and one knob was why.**
As the die first built it, it was 7.0 million transistors without its issue
queue, against 2-5 million, and 3.78 million of that was the physical register
file: 384 registers, BriansRISCV's ten-wide size, under a two-wide decode and a
32-entry reorder buffer that can never have more than 32 + 32 registers in use.
The knob (`BRV_PREGS`) had been left at its default.

Two steps since, both in `CTRL_VFLAGS` in the Makefile:

| | register file | rename | controller | 4,352 unit controllers |
|---|---|---|---|---|
| 384 registers (before) | 3.78 M | 252 k | 7.03 M | 30.6 B |
| 96 registers | 0.97 M | 63 k | 4.02 M | 17.5 B |
| **96 registers and 2 ALU pipes (now)** | **0.54 M** | **63 k** | **3.24 M** | **14.1 B** |

The first step was free: the controller never ran out of registers before and
does not now, so every run takes exactly the cycles it took - the unit test is
99,749 cycles either way, checked instruction by instruction against the
reference model, and the host cluster boots Linux to its shell in the same
56,257,418 cycles. 13 billion transistors, a quarter of the die's measured logic.

The second step is not free, and was taken as a decision, not as a finding. Two
ALU pipes instead of six (`BRV_ALU=2`; the register file then has 6 read and 4
write ports instead of 14 and 8, and the execute stage shrinks) saves another
0.78 million a controller, 3.4 billion over the die. The unit tests, both die
runs and the Linux boot all pass on it, and the Linux boot takes 59,625,803
cycles instead of 56,257,418: 6.0% more. The controllers load, start and watch
workers; the die is for what the workers do, and 3.4 billion transistors is
10,600 more of them. Going back is one flag.

**The floating-point unit has the longest path by a factor of five.** About 10 ns
through the fused multiply-add, against about 2 ns for the worker and the
execute stage. If the FPU's start/done handshake already spans several cycles
this is a multi-cycle path to constrain, not to fix; if it does not, the FMA
needs pipeline stages before the controller's clock can approach the worker's.

**The predictor has a memory section 8 did not count:** 34,816 bits of tagged
tables per controller, 152 Mbit over the die's unit controllers.

| | section 8's estimate | measured |
|---|---|---|
| worker, logic | 0.3-0.8 M | 0.32 M |
| 65,536 workers | 20-52 B | 21.0 B |
| controller, logic | 2-5 M | 3.2 M without its issue queue (7.0 M as first built) |
| 4,352 controllers | 9-22 B | 14.1 B |
| workers and controllers | 29-74 B | 35.1 B |

## Not measured

Five blocks have no number, and the die's total in the table above is short by
them. None is large against the workers and controllers it sits among, but they
are not zero.

* **The lane's own logic** (crossbar, slice state machines, the refill port).
  With its workers and line memories as boxes Yosys still runs out of 15 GB in
  technology mapping, at 4 workers as at 16: the cost is in the 16 slices'
  1,024-bit line paths, not in the number of workers.
* **The issue queue.** Out of memory at 64 entries; 25 minutes without
  finishing at 8.
* **The unit's own logic** (bus, CLINT, atomics, lane ports). Neither
  SystemVerilog frontend reads `unit.sv`: Yosys's own stops at an array of
  arrays, and slang's plugin reads it but Yosys then fails collecting the unit
  RAM's read ports into one memory.
* **The mega-lane mesh** at 256 units: out of memory while elaborating.
* **The die's top level**: slang refuses `evt`, which two `always_ff` blocks
  write (different elements of it); Verilator accepts that and a synthesis
  frontend may not.

The last one is a finding about the RTL rather than the tool, and the second
frontend's other refusals are worth the same attention before a commercial flow
sees this code: an identifier used before its declaration in
`riscv_mclass_top.sv`, and arrays read inside functions in `tlb_sv39.sv`.

## Lessons

* Two frontends, because neither reads all of it. sv2v with Yosys's Verilog
  frontend finds memories in arrays of arrays (the predictor's tables), which
  slang's plugin turns into flip-flops; slang reads the TLB and the reorder
  buffer, which the first cannot. `synth/run.sh` tries the first and falls back
  only when it reports an error, never after running out of time or memory.
* An empty module is not a box until it is marked as one. Left alone, flatten
  dissolves it and everything that fed it is optimized away: the reorder buffer
  first came out 35,000 transistors light, with its FPU and PMP checks silently
  gone.
* Yosys's ROM inference makes small read-only memories out of constant
  multiplexers. Counted as SRAM they would have hidden logic; they are mapped
  back to gates.
* One Yosys at a time. Two of the larger blocks together were killed for
  memory on a 15 GB machine, twice, before the driver ran them in turn.
* SAT-based resource sharing (`synth`'s `share` pass) ran for more than twenty
  minutes on the lane without finishing; it is off.

## Running it

```
synth/fetch.sh            # the ASAP7 libraries, merged into build/synth/asap7_merged.lib
make synth                # every block in turn (hours); results in build/synth/*.json
synth/all.sh worker       # or one block
python3 synth/rollup.py   # the table above
```

It needs Yosys with the slang plugin and sv2v on the path; the OSS CAD Suite
has the first two.
