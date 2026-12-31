# Die

`rtl/die/brians_supercompute_die.sv`: the whole die of spec section 6,
parameterized by the number of units. On the die: 256 units in 16 mega-lanes of
16, 4 host harts, 17 die controllers. Simulated at 4 units in 2 mega-lanes of
2, 2 lanes per unit, 1 host hart and 3 die controllers (`make die-getfactors`);
the full 256-unit die is verilated by parameter (`make die-full`).

| block | file | on the die | simulated |
|---|---|---|---|
| units | `rtl/unit/unit.sv` (docs/unit.md) | 256 x (17 controllers + 16 lanes) | 4 x (3 + 2) |
| mega-lane caches, mesh | `rtl/mesh/megalane_mesh.sv` | 16 rows of 16, 256 KB slice per unit | 2 rows of 2 |
| HBM | `rtl/die/hbm3.sv` | 4 stacks, 64 GB | 4 stacks, low 16 MB backed |
| host cluster | `rtl/die/die_cluster.sv` | 4 harts | 1 hart |
| die controllers | `rtl/die/die_cluster.sv` | 17 harts (16 mega-lanes + 1) | 3 harts (2 + 1) |

## Mega-lanes and HBM

Unit `u` sits at row `u / 16`, column `u % 16`; each row is a mega-lane. The
mega-lane cache is one slice beside each unit, line-interleaved across the row
exactly like a lane's cache, one level up:

```
line = a >> 7;   home = line % 16;   set = (line / 16) % 2048;   tag = the rest
```

so each 128-byte line of HBM has one home slice per row and the units of a row
share one copy (the 3SAT instance is read from HBM once per row; the rest are
hits). Slices are direct mapped, write-back and write-allocate. There is no
coherence between rows, or with the host and die controllers, which go straight
to HBM: a unit writes back a line with `ML_CLEAN` or writes it back and drops it
with `ML_FLUSH` (spec 6.1: "sharing across rows goes through HBM with
cache-block clean/invalidate").

HBM is 4 stacks; line `l` is in stack `l % 4`. Each stack serves one 128-byte
line at a time in `HBM_LAT` cycles (24), round robin over its ports (one per
row, one per edge cluster).

Timing is a hop model of XY routing on the 16 x 16 mesh, not a router
microarchitecture: `|column - home column|` hops to the home slice and back,
`row + 1` column hops to the HBM ports on the bottom edge, one cycle each, plus
2 for a slice access. Each row serves one request at a time over its row links;
rows run in parallel. Bandwidth is not modelled beyond that, and HBM is far
slower here than the real 3.3 TB/s: like the spec, this die is meant to compute
out of lane caches and unit RAM.

## Address map

From a **unit** (its die port, `0x40_0000_0000` and up; everything below is
the unit's own map, docs/unit.md):

| address | what |
|---|---|
| `0x40_0000_0000 + a` | die HBM byte `a`, through the row's mega-lane cache |
| `0x7F_0000_0000` | `MBOX_IN` (read): the word the clusters left for this unit |
| `+ 0x08` | `MBOX_OUT`: a word for the clusters |
| `+ 0x10` | `ML_CLEAN` (write an HBM offset): write that line back to HBM |
| `+ 0x18` | `ML_FLUSH` (write an HBM offset): write it back and drop it |
| `+ 0x20`, `+ 0x28`, `+ 0x30` | `UNIT_ID`, `NUM_UNITS`, `ROW_UNITS` (read only) |

From the **host and die-controller clusters** (their RAM is at `0x8000_0000`,
CLINT, UART and finisher as in a unit):

| address | what |
|---|---|
| `0x40_0000_0000 + a` | die HBM byte `a`, straight to HBM |
| `0x100_0000_0000 + (u << 32)` | unit `u`'s control window, below |
| `0x200_0000_0000` | the same registers in every unit at once (writes only) |
| `0x300_0000_0000` | die information: `NUM_UNITS`, `ROW_UNITS`, `UNIT_LANES`, `HOST_HARTS`, `DCTRL_HARTS` at 0x00-0x20 |

Unit control window:

| offset | register |
|---|---|
| `0x00` | `RUN`: bit 0 releases the unit from reset (0 holds it there); a write clears `STATUS.exited` |
| `0x08` | `LOAD_ADDR`: unit address of the next `LOAD_DATA` |
| `0x10` | `LOAD_DATA`: stores a doubleword into the unit's RAM, only while it is held in reset; `LOAD_ADDR += 8` |
| `0x18` | `MBOX_TO`: the unit's `MBOX_IN` |
| `0x20` | `MBOX_FROM`: the unit's `MBOX_OUT` (read only) |
| `0x28` | `STATUS`: bit 0 running, bit 1 exited (the unit wrote its finisher) |
| `0x30` | `EXIT_VAL`: the finisher's code |
| `0x38` | `CLKDIV`: bits 7:0 the unit's clock divisor, bit 8 gate (below) |

### Per-unit clocks (spec 5.5)

Every unit is its own clock domain. `rtl/die/unit_clock.sv` stands for the
per-unit PLL, its clock mux and its gate cell: a unit runs at the die reference
divided by `CLKDIV + 1`, or at the reference itself when `CLKDIV` is 0 (the
default, so a die whose software never writes the register behaves exactly as
before). `CLKDIV` is only taken while the unit is held in reset, so the source
changes at reset release and the select is latched on the low phase of the
reference; bit 8 gates the unit's clock at any time, which freezes the unit and
starts it again cleanly. A unit in reset is clocked by the reference, so the
clusters load its RAM at full rate whatever divisor is set.

`rtl/die/unit_port_cdc.sv` is the crossing between a unit and the mesh: the die
port carries one transaction at a time, so it is a two-flop request/acknowledge
handshake in each direction, with the payload crossing as stable data qualified
by the handshake. It costs about two unit clocks plus two die clocks per access
on top of the mesh and HBM latency. Several outstanding transactions would need
a real FIFO, as the spec says.

`mtime` is the die's timebase (`die_mtime`), counted on the reference and fed to
every unit (`MTIME_EXT`), so the units and the clusters agree on time whatever
their core clocks are; writes to `mtime` inside a unit are ignored.

`make die-gals` runs the whole end-to-end job with every second unit at half the
reference clock (`CLKDIV_ODD`, set by the host before it releases the units).

### The link to the BriansArch package (spec section 9)

`rtl/die/pcie_link.sv` holds the root complex's registers, in the host cluster's
map at `0x2000_0000` (the host cluster only; `HAS_PCIE`), a model of the link
itself as a per-doubleword latency, and a model of the endpoint:

| offset | register |
|---|---|
| `0x00` | `CTRL`: bit 0 link enable, bit 1 endpoint reset |
| `0x08` | `STATUS`: bit 0 link up, bit 1 DMA busy, bit 2 DMA done (write 1 to clear), bits 15:8 lanes, bits 23:16 generation |
| `0x10` | `MBOX_OUT`: a word for the endpoint |
| `0x18` | `MBOX_IN`: the word the endpoint left (read only) |
| `0x20` | `WIN_ADDR`: endpoint byte address for `WIN_DATA` |
| `0x28` | `WIN_DATA`: one doubleword of endpoint memory through the link; `WIN_ADDR` advances by 8 |
| `0x30`, `0x38`, `0x40` | `DMA_EP`, `DMA_HBM`, `DMA_LEN` |
| `0x48` | `DMA_GO`: write 1 endpoint -> HBM, 2 HBM -> endpoint |

The DMA engine has an edge port of the mesh of its own (the third, beside the
two clusters), so its traffic reaches HBM the way the clusters' does.
`make pcie-test` trains the link, runs the mailbox round trip, writes and reads
endpoint memory through the window, DMAs a block each way against a model of HBM
and checks that the engine will not start while the link is down. In silicon the
controller and PHY are vendor IP and the endpoint is the other package, which
has no endpoint yet (README section 9).

The die port is uncached and one doubleword per access, one access at a time
per unit or cluster. The controller waiting for it holds its bus grant; the
other controllers keep using the bus. AMOs on the die port are not supported
(they read 0 and write nothing). Workers cannot reach it: their controllers move
data in and out of unit RAM.

## The end-to-end run (`make die-getfactors`)

The testbench only preloads the host's and die controllers' programs
(`sw/die/host.c`, `sw/die/dctrl.c`) and releases reset; everything after that
is software on the die.

1. **Host** reads the die's shape, writes the 3SAT instance into HBM with the
   partition count for this many workers (`2^chops >= workers`), and loads every
   unit's RAM in one pass through the broadcast window: the unit controller
   program (`sw/die/unit_ctrl.S`) at `0x8000_0000` and the getfactors worker
   (`sw/unit/getfactors/worker_sat3.c`) at `0x8002_0000`. Then it sets `GO` in
   HBM.
2. **Die controllers**: hart 0 waits for `GO` and starts the others; hart `k + 1`
   runs mega-lane `k`: each of its units gets its first global worker index in
   its mailbox and is released from reset. It waits for each unit to finish and
   takes its result from the mailbox. Hart 0 gathers the mega-lanes and writes
   the witness and `DONE` to HBM.
3. **Each unit**: its controller reads the instance from HBM through the
   mega-lane cache into the worker arena and runs all its lanes; every worker
   runs the getfactors solver core on its partition of Z
   ([`docs/solver.md`](solver.md)), and the first one with a witness stops the
   others through the arena's abort flag. A unit that has a witness writes
   `J_ABORT` to HBM and flushes it out, and the other units' controllers pick
   that up while they wait for their lanes and pass it to their workers. Meanwhile its lane controllers read the instance
   from HBM too and leave checksums, so all its controllers contend for the die
   port while the lanes run; the unit controller checks them against its copy
   (and fails the unit on a mismatch). It writes its result to its slot in HBM,
   flushes that line out of the mega-lane cache, posts it in `MBOX_OUT` and
   writes its finisher.
4. **Host** waits for `DONE`, checks the witness against every clause itself,
   checks every unit's slot in HBM (so the flushes arrived) and exit code, and
   ends the run through `tohost`. The testbench checks the witness against the
   instance again.

Result (4 units, 2 mega-lanes, 128 workers, 9 variables, 12 clauses with a
planted witness in the last unit's partition; 92 of the 512 assignments satisfy
it, so every unit finds one):

```
host: die of 4 units (2 mega-lanes of 2), 128 workers, 3 die controllers
host: instance in HBM: 9 variables, 12 clauses, 2^7 partitions
host: unit programs loaded (broadcast)
host: 4 of 4 units found a satisfying assignment
host: witness=0x00000000000007d0 satisfies all clauses
host: DIE-GETFACTORS PASS
tb: 4 units, 785434 cycles (units ran 29689-782430); mega-lane hits 217 misses 316 write-backs 8; HBM reads 21271 writes 34
tb: PASS
```

(about 25 minutes to build and run on 2 cores; `make sat3-iss` covers the same
128 partitions on the worker reference model in seconds, which is the quicker
way to try an instance.) The instance is small because the solver costs far
more per worker than the sweep it replaced -- about 150,000 instructions for the
worst partition here, against 4.3 million at 14 variables and 64 clauses; the
sizes are still `NVARS` and `NCLAUSES`.

The checks were confirmed to fail when broken: with lane controllers
checksumming one word too few, every unit reports code 1 and the host fails the
run; and the first version of the crossing at the unit boundary, which could
hand a unit the answer to its previous access, failed the same way.

With the units on different clocks (`make die-gals`, every second unit at half
the reference) the same run passes in 3,040,835 cycles:

```
host: odd units clocked at the reference / 2
host: 4 of 4 units found a satisfying assignment
host: witness=0x00000000000007d0 satisfies all clauses
tb: 4 units, 3040835 cycles (units ran 30038-3037838); ... HBM reads 82241 writes 34
tb: PASS
```

## The mesh alone (`make mesh-test`)

`tb/tb_mesh.cpp`: every unit and both edge ports issue random reads, writes
(random byte masks), cleans and flushes over their row's (or edge's) region,
against a golden memory, with 4-line slices so lines are evicted and written
back all the time; then every line is flushed and HBM is read back word by
word from the edge. At 4, 8 and 16 units, 3 seeds each, 20,000 operations per
run. The test was confirmed to fail with the write-back mask broken and with
the home slice taken from the requester instead of the address.

## Full scale (`make die-full`)

A flat lint of the die needs about 2.5 GB per 16-lane unit (measured at 1 and
4 units), so some 700 GB at 256 units. `die-full` verilates the full die with
`-Wall` using a Verilator hierarchical block for the unit (`UNIT_HIER_BLOCK`):
the unit is verilated once at full size and instantiated 256 times. It covers
69,909 cores (65,536 workers, 4,352 unit controllers, 17 die controllers, 4
host harts), the 16 x 16 mesh with 4 MB mega-lane caches and 4 HBM stacks,
in about 3 minutes and 8 GB, with no warnings in the die, mesh, unit, lane or
worker RTL. It is not part of the push CI (GitHub's hosted runner was shut
down part way through it); run it locally or from the Actions tab
(`.github/workflows/die-full.yml`). `die-lint` lints the die at the simulated shape and the mesh at 256
units.

## Not done here

* The host and die controllers run bare metal; the spec's Linux on them (a
  distro on the host, StripperOS micro on the die controllers) is not booted.
  The clusters would need a PLIC and more RAM than their 1 MB and 256 KB first.
* Each unit's private HBM partition (`0x1_0000_0000` in the unit, which its
  Linux uses) is still modelled inside the unit, not carried over the mega-lane.
  The unit's controllers cache that range, so carrying it needs line fills and
  write-backs over the die port (eight doublewords a line) and the same for the
  lanes' refill port, not just an address translation.
* The host's Linux needs a driver for the link of section 9, and BriansChip
  needs a PCIe endpoint.
