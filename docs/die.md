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
| `0x300_0000_0000` | die information: `NUM_UNITS`, `ROW_UNITS`, `UNIT_LANES`, `HOST_HARTS`, `DCTRL_HARTS` at 0x00-0x20, then where the HBM partitions start (`0x28`) and how big each one is (`0x30`) |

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
   its mailbox and is released from reset. It then collects whichever of them
   finishes next and takes its result from the mailbox. As soon as any mega-lane
   has a witness, every unit of the die still running is held in reset (`RUN` 0)
   and recorded in `J_STOPPED`: its partitions cannot matter any more. Hart 0
   gathers the mega-lanes and writes the witness and `DONE` to HBM.
3. **Each unit**: its controller reads the instance from HBM through the
   mega-lane cache into the worker arena and runs all its lanes; every worker
   runs the getfactors solver core over its partition of Z
   ([docs/worker-sat3.md](worker-sat3.md)). Each worker cleans its result line
   out to unit RAM before ringing its doorbell, so the unit controller sees a
   witness while the others are still searching: it then raises the unit's stop
   flag, and a worker that sees it gives its partition up (spec 7.4). Meanwhile its lane controllers read the instance
   from HBM too and leave checksums, so all its controllers contend for the die
   port while the lanes run; the unit controller checks them against its copy
   (and fails the unit on a mismatch). It writes its result to its slot in HBM,
   flushes that line out of the mega-lane cache, posts it in `MBOX_OUT` and
   writes its finisher.
4. **Host** waits for `DONE`, checks the witness against every clause itself,
   checks the slot in HBM (so the flushes arrived) and exit code of every unit
   that was not stopped early, reports what the stop flags did, and ends the run
   through `tohost`. The testbench checks the witness against the instance again.

Result (4 units, 2 mega-lanes, 128 workers, 14 variables, 64 clauses with a
planted witness in the last unit's partition):

```
host: die of 4 units (2 mega-lanes of 2), 128 workers, 3 die controllers
host: instance in HBM: 14 variables, 64 clauses, 2^7 partitions
host: unit programs loaded (broadcast)
host: 1 of 4 units found a satisfying assignment, 1 held in reset once the witness was in
host: stop flags raised 1, workers that gave their partition up 1
host:   unit 3: stop flag at its cycle 293050, 1 of its workers gave up
host: witness=0x0000000000003e91 satisfies all clauses
host: DIE-GETFACTORS PASS
tb: 4 units, 361889 cycles (units ran 18698-361889); mega-lane hits 817 misses 16 write-backs 6; HBM reads 9426 writes 88
tb: 1 of 4 units held in reset once the witness was in (host reported 1)
tb: PASS
```

(about 10 minutes to build and run on 2 cores; the solver core costs about a
quarter more cycles than the sweep it replaced at this partition size, and far
less above a few thousand assignments per partition, see
[docs/worker-sat3.md](worker-sat3.md)). The checks were confirmed to
fail when broken: with lane controllers checksumming one word too few, every
unit reports code 1 and the host fails the run.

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

## Each unit's HBM partition, over the mega-lane (spec 5.3)

A unit's window at `0x1_0000_0000` is not memory inside the unit: it is that
unit's own slice of the die's HBM, reached over the die port through the row's
mega-lane cache like everything else the unit reads from HBM.

How the 64 GB is divided: the bottom `HBM_SHARED_MB` is the clusters' shared
area -- the job of this document lives there, and every unit reads it through
its mega-lane cache -- and what is left is divided equally between the units, so

```
partition base  = HBM_SHARED_MB + unit * partition size
partition size  = (HBM_TOTAL_MB - HBM_SHARED_MB) / NUM_UNITS
```

On the die that is 64 GB, a 256 MB shared area and 256 units, so **255 MB per
unit**, not the 256 MB the spec first asked for: a unit can only reach HBM, so
the area the clusters hand jobs through has to come out of the same 64 GB. In
simulation it is 16 MB, 4 MB shared and 3 MB per unit at four units. The die
refuses to elaborate if the shared area leaves nothing, or if the units do not
fit in what is left. A unit's
number comes in on a port rather than as a parameter, so all 256 units are one
parameterization: with a per-unit parameter instead, Verilator's hierarchical
build (`make die-full`) has 256 distinct blocks to elaborate and takes more than
ten minutes rather than three. The window
is exactly as wide as the partition, so a unit cannot address another unit's
partition at all: that is the hardware enforcement the spec asks for. The
partitions start at `HBM_PART_BASE` (4 MB in simulation) so the clusters' job
area at the bottom of HBM stays clear of them; `HBM_OFF` tells a unit where its
own partition is, and the die information window says where the partitions
start and how big they are.

Inside the unit (`rtl/unit/unit.sv`, `HBM_VIA_DIE`):

* **The controllers do not cache it.** Their L1Ds cache unit RAM only
  (`MEM2_BYTES` is 0 for them), so a load or store in the window is one
  doubleword on the die port. The mega-lane cache is what caches it, which is
  where the spec puts the caching for HBM ("the mega-lane cache sits between
  unit traffic to HBM and the HBM ports").
* **Atomics work.** An atomic in the window reads over the die port and writes
  the result back (`X_AMO_WR`); the partition is this unit's alone, so the
  read-modify-write is atomic for everything that can reach it. LR/SC use the
  bus's reservations as they do for unit RAM: SC only goes out if the
  reservation still holds. Atomics on the rest of the die port are still
  unsupported.
* **A lane's line goes out whole.** A refill or a write-back of a 128-byte line
  in the window is sixteen doublewords on the die port (`X_LINE`), and such a
  line is not written into the unit's memory and not broadcast to the L1Ds,
  which do not hold that range.
* The die port serves one transfer at a time, lanes before controllers.

`make unit-test-hbm` runs the whole bare-metal unit test
([docs/unit.md](unit.md)) with the partition on the die, the testbench standing
in for the mega-lane cache and HBM behind it: the lanes' second run takes its
job and leaves its results there, and the unit controller's loads, stores,
atomics and LR/SC in the partition all go over the die port. It is run at two
die-port latencies (3 and 11 cycles). In the die run itself every unit writes a
signature into its own partition, reads it back and flushes it out, and the host
checks from the die side that each partition holds its own unit's signature.

## Per-unit clocks (spec 5.5)

Every unit is its own clock domain. `rtl/die/unit_clock.sv` stands for the
per-unit PLL, its clock mux and its gate cell: a unit runs at the die reference
divided by `CLKDIV + 1`, or at the reference itself when `CLKDIV` is 0 (the
default, so a die whose software never writes the register behaves exactly as
before). `CLKDIV` is only taken while the unit is held in reset, so the source
changes at reset release and the select is latched on the low phase of the
reference; bit 8 gates the unit's clock where it stands, which freezes the unit
and starts it again cleanly. A unit in reset is clocked by the reference, so the
clusters load its RAM at full rate whatever divisor is set.

`rtl/die/unit_port_cdc.sv` is the crossing between a unit and the mesh. The die
port carries one transaction at a time, so it is a four-phase
request/acknowledge handshake with two flops in each direction rather than a
FIFO: the unit's request is latched there with its payload, the answer is taken
for exactly one unit clock, and the next request waits until the die side has
seen the request drop. It costs about four unit clocks plus four die clocks per
access on top of the mesh and HBM latency; several outstanding transactions
would need a real FIFO, as the spec says.

`mtime` is the die's timebase (`die_mtime`), counted on the reference and fed to
every unit (`MTIME_EXT`), so the units and the clusters agree on time whatever
their core clocks are; writes to `mtime` inside a unit are then ignored.

`make cdc-test` is the crossing on its own: a requester in the unit's clock
issuing random reads and writes against a golden memory on the die side, which
answers after a random delay, at four unit/die clock ratios. It catches the
first version of this, which passed the request level straight through the
synchronisers and so could hand a unit the answer to its previous access, at the
eleventh access; in the die run that version made every unit read the instance
wrongly and fail its checksum.

`make die-gals` runs the whole end-to-end job with every second unit at half the
reference (the host writes `CLKDIV` before the units are released).

## The link to the BriansArch package (spec section 9)

`rtl/die/pcie_link.sv` holds the root complex's registers, in the host cluster's
map at `0x2000_0000` (the host cluster only, `HAS_PCIE`), a model of the link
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

### The driver

`sw/die/linux/pcie_rc/brians_pcie_rc.c` is the host Linux driver, built into
the host profile's kernel. The root complex is a register block in the host
cluster's map rather than a configuration-space host bridge -- the link carries
one endpoint, the BriansArch package -- so it is a platform driver on the
`bcroner,supercompute-pcie-rc` node. On probe it trains the link and checks the
endpoint answers its mailbox, then gives user space `link`, `mbox`, `window`,
`window_addr` and `dma` in sysfs.

`make cluster-linux-pcie` boots the host profile against
`rtl/die/cluster_with_pcie.sv`, the cluster and the link wired as the die wires
them, with this testbench standing in for HBM behind the DMA engine. From the
shell ([`docs/logs/die-host-cluster-pcie-boot.log`](logs/die-host-cluster-pcie-boot.log)):

```
[    1.995846] brians-pcie-rc 20000000.pcie-rc: link up, gen 6 x16
[    1.997708] brians-pcie-rc 20000000.pcie-rc: BriansArch endpoint answered its mailbox
# cat link                        -> up gen 6 x16
# echo 0xbadc0ffee0ddf00d > window; cat window  -> 0xbadc0ffee0ddf00d
# echo "512 0x40000 8 1" > dma; cat dma         -> done
# echo 0 > window; echo "512 0x40000 8 2" > dma
# cat window                      -> 0xbadc0ffee0ddf00d
```

so the word went into the endpoint's memory, out to HBM by DMA, back again, and
the testbench saw one HBM write and one read. The endpoint itself is now built
in BriansChip (`rtl/chip/pcie_ep.sv` there), which answers this root complex's
link, maps its BAR onto that chip's memory as a fabric master and shares this
mailbox.
`make pcie-test` trains the link, runs the mailbox round trip, writes and reads
endpoint memory through the window, DMAs a block each way against a model of HBM
and checks that the engine will not start while the link is down. In silicon the
controller and PHY are vendor IP and the endpoint is the other package.

### The board as two packages (`make board-test`, `make board-linux`)

The model of the endpoint inside `pcie_link` is for this die on its own. With
`EXT_EP` the root complex has the link's pins instead (`lnk_*`; on the die,
`pcie_lnk_*` with `PCIE_EXT_EP`): every endpoint access goes out one doubleword
at a time, the request held until the endpoint's ready, and the mailbox
registers cross the link too -- `MBOX_OUT` is the endpoint's `HOST_MBOX`,
`MBOX_IN` its `EP_MBOX`, at `EP_REG_BASE`, just above its BAR. That port is the
one BriansChip's endpoint (`rtl/chip/pcie_ep.sv` there) was built to answer.

`tb/tb_board.cpp` is the board: this die's host cluster and root complex
(`cluster_with_pcie`, `EXT_EP`) and BriansChip's whole `brians_chip`, each
verilated from its own repository's RTL, in one executable, with the link's
pins the only wires between them. (They have to be verilated apart: both repos
carry the BriansRISCV core under the same module names, in different versions.
Verilator prefixes each model's classes with its top module's name, so the two
copies never meet.) `BRIANSCHIP` names a checkout of bcroner/BriansChip; one is
cloned into `build/` if it is not given. BriansChip's Makefile builds its side
(`board-lib`) and the program its harts run (`sw/pcie_board.c` there), which
takes the endpoint's interrupt through that chip's PLIC and answers the
mailbox.

`make board-test` is bare metal on both sides (`sw/board/host_board.c` here),
and checks everything the link is for, between the two packages' RTL:

1. the link trains;
2. the mailbox is answered by the other chip's software, from its interrupt;
3. what the host writes through the BAR, the chip's own CPU reads;
4. what the chip's CPU stores, the host reads through the BAR;
5. a line the chip's CPU has cached reads new after the host rewrites it: the
   endpoint is a master on that chip's fabric, so its writes invalidate the
   harts' caches. This step fails, as it should, against a chip built with that
   invalidation taken out for the endpoint;
6. the DMA engine moves a block from the chip's memory into this die's HBM,
   where the host checks and changes it, and back into the chip's memory, where
   the chip's CPU checks it;
7. the chip's own count of BAR accesses (58) and of mailbox interrupts (44)
   match what the host sent.

```
host: link up, gen 6 x16
host: the chip's software answered the mailbox
                                        | chip: endpoint ready
host: the chip's CPU read what the host wrote through the BAR
host: the host read what the chip's CPU stored
host: a line cached over there reads new after a write from here
host: DMA chip -> die HBM -> chip, checked at both ends
host: the chip counted every BAR access and every mailbox word
host: BOARD PASS
                                        | chip: answered 44 host words, the host moved 58 doublewords through the BAR
tb-board: 16217 cycles; 660 reads and 78 writes crossed the link, 58 of them the chip's memory; the DMA engine did 16 reads and 16 writes of die HBM
```

`make board-linux` is the host's Linux and its driver, unchanged, against the
same chip ([`docs/logs/board-linux-boot.log`](logs/board-linux-boot.log),
63,161,702 cycles). The probe's mailbox word is now answered by BriansChip's
software; the window is BriansChip's HBM; and the last command asks the chip,
over the mailbox, what its own CPU reads where the DMA engine put the word:

```
[    1.995846] brians-pcie-rc 20000000.pcie-rc: link up, gen 6 x16
[    2.000052] brians-pcie-rc 20000000.pcie-rc: BriansArch endpoint answered its mailbox
# cat link                                         -> up gen 6 x16
# echo 0xbadc0ffee0ddf00d > window; cat window     -> 0xbadc0ffee0ddf00d   (chip memory, 0x100200 in the BAR)
# echo "0x100200 0x40000 8 1" > dma; cat dma       -> done                 (chip -> die HBM)
# echo 0 > window; echo "0x100200 0x40000 8 2" > dma; cat window  -> 0xbadc0ffee0ddf00d   (and back)
# echo 0xa100000000100200 > mbox; cat mbox         -> 0xbadc0ffee0ddf00d   (read by the chip's CPU)
```

The chip is most of the cost of each cycle (about 7,400 cycles a second with
its simulator's four harts and two GPU groups), so this run asks BriansChip's
Makefile for a chip with one hart and one GPU group (about 31,000): the
endpoint, fabric, HBM ports and the hart that answers are all still there.
`board-test` runs against both.

One clock drives both packages here. In silicon each has its own and the PHYs
(vendor IP) cross between them; what this tests is the two packages' logic
against each other, which until now had each only met a model of the other.

A lesson from building it: with the link down, an access to the window used to
wait for ever (the register's ready waited for a link access that could not
start). Harmless against the model, where nothing asked before training, but
with the mailbox on the link too it would have hung a driver's probe on a dead
link; such an access now reads zero at once.

## Linux on the clusters (spec 6.1 and 6.2)

Both clusters are the same module (`rtl/die/die_cluster.sv`) and both now carry
what Linux needs: NH BriansRISCV harts with Sv39, RAM at `0x8000_0000` (32 MB
for the host, 16 MB for the die controllers by default), a CLINT, a **PLIC** at
`0x0C00_0000` with the console on source 1, and a 16550 at `0x1000_0000` with
**console input** as well as output.

`sw/die/linux/` builds the images, the same way `sw/unit/linux/` builds the
unit's: OpenSBI with the kernel and its initramfs as payload, so a cluster boots
from one binary at `0x8000_0000` with nothing else attached. Two profiles:

| | harts | RAM | user space |
|---|---|---|---|
| `host` | 4 on the die | 32 MB | the BusyBox applets of a small distro base (spec 6.1) |
| `dctrl` | 16 + 1 on the die | 16 MB | the StripperOS micro profile: what a controller needs to start, report and run its jobs (spec 6.2) |

`sw/die/linux/gen_dts.py` writes the device tree for either. The die fabric
windows (HBM, the unit control windows, the die information window, the PCIe
root complex) are described as nodes but not given to Linux as memory, so user
space can find and map them through `/dev/mem`, the way the unit's `lanerun`
maps the lane registers.

### Booting it

```
make cluster-linux          # the host profile on the cluster module alone
make cluster-linux-dctrl    # the die-controller profile, on DCTRL_HARTS harts
make die-linux              # the same image on the whole die
```

`cluster-linux` verilates `die_cluster` on its own and boots it: the kernel,
user space, the PLIC and the console both ways, ending with a command typed at
the shell and answered.

| profile | harts | cycles to its shell | log |
|---|---|---|---|
| host | 1 (the simulated shape) | 53,540,373 | [`die-host-cluster-linux-boot.log`](logs/die-host-cluster-linux-boot.log) |
| dctrl | 3 (one per mega-lane here, SMP) | 46,482,516 | [`die-dctrl-cluster-linux-boot.log`](logs/die-dctrl-cluster-linux-boot.log) |

About ten minutes each here. The controller profile brings up its secondary
harts on the way (`smp: Brought up 1 node, 3 CPUs`), which is the part of the
boot the host profile at one hart does not exercise.

Unlike the unit's build, the clusters' kernels use FLATMEM: a cluster's RAM is
one contiguous region, so there is no 2 GB hole whose `struct page`s SPARSEMEM
was there to avoid, and at 16 MB SPARSEMEM cannot even allocate its section map
-- the controller profile first panicked in `memblocks_present` asking for 16 MB
on a 16 MB cluster.

`die-linux` runs the same image on the whole die, and that boot is done
([`docs/logs/die-linux-boot.log`](logs/die-linux-boot.log)): the host cluster
inside the die's own RTL -- its mesh, HBM model and a unit around it -- reaches
its shell, runs `uname -a; nproc; echo DIE-LINUX-$((21 * 2))` typed at it and
answers `DIE-LINUX-42`, in 54,516,110 cycles, 7,942 bytes of console.

The cost is in the units, which are evaluated every cycle even while they are
held in reset. At one unit the die runs about 33,900 cycles a second, so this
boot takes about 27 minutes; at 256 it is proportionally more, which is why the
cluster's own boot is the one in CI and the one run after a change. The cluster
is the same RTL in both.

Two lessons from running it. A build beside the simulation starves it: the
first attempt shared two cores with a Verilator build and was killed without
reaching userspace, so long runs get the machine to themselves. And the
testbench's output is block-buffered into a redirect, so a run that is minutes
ahead of its log looks stuck at whatever line last filled a 4 KB block --
judge progress by the process, not the tail of the file.

## Not done here

* The board's two packages share one clock in `tb/tb_board.cpp`; the crossing
  between their clocks is the PHYs', which are vendor IP.
* A worker gives its partition up only at the next step of its descent, so a
  stop costs the work already in flight; on the small instance of this run
  (2^7 assignments per worker) the workers of a unit finish close enough
  together that only one of 32 gives up, and a stop pays off mostly between
  units.
* Workers above 32 variables fall back to sweeping their partition
  ([docs/worker-sat3.md](worker-sat3.md)).
