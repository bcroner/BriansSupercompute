# BriansSupercompute

A 65,536-worker RISC-V die built to run the [getfactors](https://github.com/bcroner/getfactors) 3SAT solver, paired on one board with a [BriansArch](https://github.com/bcroner/BriansArch) accelerator die ([BriansChip](https://github.com/bcroner/BriansChip)).

Status: **RTL in simulation, all five build-plan steps done** (section 11): worker,
lane, unit (booting SMP Linux) and the whole die, with an end-to-end getfactors
3SAT run from the host through the die controllers to the workers
([`docs/die.md`](docs/die.md)), the workers running the getfactors solver core
itself ([`docs/worker-sat3.md`](docs/worker-sat3.md)), every unit on its own
clock, hardware-enforced HBM partitions carried by the mega-lane caches, the
link to BriansArch, and Linux on the host and die controllers driving the run
from user space through the die's own drivers. Every size, area and power figure here is still
an estimate from structure, not from synthesis, and should be treated as good to
about +-50% (logic) or +-20% (SRAM).

## 1. Scope

**Purpose.** BriansSupercompute exists to run the getfactors 3SAT solver
(github.com/bcroner/getfactors) across 65,536 integer workers, one search-space
partition of Z per worker. BriansArch is the general-purpose, highly flexible
accelerator. Everything below is sized for that split: workers need no
floating point, and the solver's working state should fit in a lane.

One motherboard carries two packages:

| package | die | memory | role |
|---|---|---|---|
| **BriansSupercompute** | this document: 256 units x (256 workers + 17 controllers), plus a BriansRISCV host cluster | 4 HBM3 stacks (64 GB), plus a stacked SRAM die (2 GB, 8 MB per unit) | general-purpose integer parallel compute; board boot master |
| **BriansArch** | today's BriansChip die: 4 BriansRISCV cores + 256 BriansArch NAND groups | 4 HBM3 stacks (64 GB) | NAND-group dataflow compute |

The two packages are separate dies in separate packages, joined over the board
by one PCIe Gen6 x16 link (vendor IP). Each package boots its own BriansRISCV
cluster into Linux. Multi-board racks are out of scope.

## 2. Die at a glance

| level | contents | cores | private/shared store |
|---|---|---|---|
| worker | one RV64IMAC core, no FPU, no MMU | 1 | 256 x 64 bits = **2 KB** (its share of the lane cache) |
| lane | 16 workers, line-interleaved shared cache, 1 refill port | 16 | 16 x 256 x 64 bits = **32 KB** |
| unit | 16 lanes + 16 lane controllers + 1 unit controller (all RV64GC with FPU and MMU) + unit L2 + unit RAM | 256 + 17 = 273 | lanes 512 KB; unit L2 32 KB; unit RAM 8 MB |
| mega-lane | 16 units in a row + one slice per unit of the mega-lane cache | 4,096 + 272 = 4,368 | 4 MB mega-lane cache |
| die | 16 mega-lanes + 16 mega-lane controllers + 1 die controller (RV64GC) + BriansRISCV host cluster, 4 HBM3, PCIe | 65,536 workers + 4,352 unit controllers + 17 die controllers + 4 host cores = **69,909** | 128 MB worker cache, 8 MB unit L2s, 64 MB mega-lane caches, 2 GB unit RAM, 64 GB HBM |

Every unit runs its own Linux (a StripperOS "micro" profile) on its 17
controllers, from its own private RAM, on its own clock. The host cluster runs a
full Linux distribution (Debian riscv64 or similar) and manages the 256 unit
instances.

```mermaid
flowchart TB
    subgraph DIE["BriansSupercompute die"]
        HOST["BriansRISCV host cluster<br/>4 x RV64GC, Linux distro"]
        MESH["16 x 16 unit mesh NoC"]
        HBM["4 x HBM3 (64 GB)"]
        PCIE["PCIe Gen6 x16<br/>to BriansArch package"]
        subgraph UNIT["unit (x256), own clock domain"]
            UC["unit controller<br/>RV64GC"]
            LC["16 lane controllers<br/>RV64GC"]
            L2["unit L2 32 KB"]
            RAM["unit RAM 8 MB<br/>(stacked SRAM above the tile)"]
            subgraph LANE["lane (x16)"]
                W["16 workers RV64IMAC<br/>2 KB each, 32 KB shared"]
            end
        end
    end
    HOST --- MESH
    MESH --- HBM
    HOST --- PCIE
    UNIT --- MESH
    UC --- L2
    LC --- L2
    L2 --- RAM
    LANE -- "refill port" --- RAM
    LC -- "start/stop, mailbox,<br/>traps, cache ops" --- LANE
```

## 3. Worker core

* **ISA:** RV64IMAC + Zicsr + Zifencei + Zicbom (cache-block clean, invalidate
  and flush). No F or D: worker code is compiled for `rv64imac` / `lp64`
  (soft-float). C is included because code density matters with 2 KB per
  worker.
* **Privilege:** M and U modes, 4 PMP entries, no MMU. Workers are not Linux
  harts; they run bare-metal tasks dispatched by their lane controller.
* **Pipeline:** single-issue, in-order, 5 stages. Integer multiply/divide
  iterative.
* **Traps:** an exception in U mode traps to the worker's own M-mode handler (a
  small runtime in the lane cache); anything it cannot handle raises an
  interrupt to the lane controller and parks the worker.
* **Timer:** `mtime` comes from the unit's timer (section 5.5); each worker has
  its own `mtimecmp`.

## 4. Lane: 16 workers, one shared 32 KB cache

### 4.1 Layout

Each lane has 16 x 256 x 64 bits = 32 KB, physically split into 16 slices of
256 x 64 bits (2 KB), one slice beside each worker. A **line** is 16 x 64 bits
= 128 bytes, the minimum addressable block. Each slice holds 16 lines, so the
lane holds 256 lines.

### 4.2 Automatic offsets (line interleave)

For a physical address `a`:

```
line   = a >> 7           // 128-byte line
home   = line & 0xF       // which worker's slice holds it
set    = (line >> 4) & 0xF // which of the 16 lines in that slice
tag    = line >> 8
```

Consecutive lines go to consecutive workers, so a block of 16 consecutive
lines (2 KB) spreads over all 16 slices. Each line has exactly **one home** in
the lane: no word is ever stored twice in a lane, so the lane needs no
coherence protocol inside itself.

* Access to a line whose home is the worker itself: the worker's L1, 1-2
  cycles.
* Access to a line homed in another worker's slice: the worker's L2, through a
  16 x 16 lane crossbar, about 3-4 cycles.
* Miss: the home slice fetches the line through the lane's single refill port
  from unit RAM (or HBM, section 5.3). Lines are written back on eviction.
* Atomics (A extension) execute at the home slice, so they are atomic across
  the lane.

Direct-mapped within a slice (16 sets, 1 way) is the starting point; 2-way is
an option if conflict misses show up in simulation.

### 4.3 Scratchpad mode

A lane controller can **pin** any range of lines, which then never evict: the
lane becomes a 32 KB scratchpad for kernels (such as 3SAT loops) whose working
set fits.

### 4.4 Coherence between lanes

There is no hardware coherence between lanes, or between a lane and the
controllers' caches. Sharing goes through unit RAM under software control:
the writer cleans its lines with `cbo.clean`/`cbo.flush` (Zicbom), signals
through the mailbox, and the reader invalidates with `cbo.inval`. A lane
controller can also clean or invalidate a whole lane with one command.

## 5. Unit: 273 cores, one Linux

### 5.1 Controllers

All 17 controllers are the same small core:

* RV64GC (IMAFDC) + Zicsr + Zifencei + Zicbom, M/S/U modes, Sv39 MMU with a
  hardware page-table walker, 16 PMP entries. This is the profile standard
  riscv64 Linux needs.
* In-order, single or dual issue (to be decided), double-precision FMA unit.
* Private 8 KB L1I and 8 KB L1D each. Built that way: the L1I is BriansChip's,
  kept coherent by the same store broadcast as the L1Ds.
* **Lane controller k** (k = 0..15) owns lane k: it loads code and data,
  starts and stops workers (per-worker reset and run bits, reset vector), takes
  worker interrupts, pins lines and issues lane-wide cache operations.
* **Unit controller** (the 17th) runs the unit's Linux housekeeping and talks
  to the host.

All 17 are harts of one 17-way SMP Linux instance. The lane controllers run
the per-lane worker driver on isolated CPUs, the way StripperOS's manifest
already isolates CPUs from the scheduler (`isolcpus`, `nohz_full`).

### 5.2 Unit L2: 16 x 256 x 64 bits = 32 KB

Shared by the 17 controllers. L1Ds are write-through; every store is broadcast
as an invalidation to the other 16 L1Ds (the method BriansRISCV's cluster
already uses), and atomics execute at the L2. This gives the coherence SMP
Linux needs without a directory.

Note that 32 KB is smaller than the 512 KB of lane caches below it, so it is
the controllers' cache, not a cache in front of the lanes. Lanes refill
straight from unit RAM.

### 5.3 Unit memory: separate per unit, on package

Each unit's Linux needs memory of its own. Options compared (SRAM at TSMC N2,
about 38 Mb/mm^2):

| per unit | die-wide total | SRAM area | fits? |
|---|---|---|---|
| 2 MB | 512 MB | 108 mm^2 | yes, but too small for an MMU Linux |
| 4 MB | 1 GB | 216 mm^2 | only at the low end of the logic estimate (section 8) |
| **8 MB** | **2 GB** | **431 mm^2** | not on the same die; **yes as a stacked SRAM die** |
| 16 MB | 4 GB | 862 mm^2 | larger than a whole reticle |

**Decided: 8 MB per unit in a stacked SRAM die**, hybrid-bonded to the
compute die. Each unit's 8 MB takes about 1.7 mm^2, about the same as a unit
tile, so every unit's memory sits directly above it with short vertical links
and no sharing.

**Plus a private HBM partition:** HBM's 64 GB is split into a shared area for the
clusters (256 MB: the instance, clause tables, results, which the mega-lane
caches serve to every unit) and 256 hardware-enforced partitions, one per unit,
of 255 MB each. Unit Linux sees its partition as a second, slower memory node
(page cache, larger user data, worker datasets).

As built ([`docs/die.md`](docs/die.md)): the unit's window at `0x1_0000_0000` is
its own slice of the die's HBM, reached over the die port through its row's
mega-lane cache, and the die refuses it every other unit's slice. The mega-lane
caches the data; the controllers' instruction caches hold its code, and page
tables may live there. The host and die controllers see each partition at its
place in the HBM map, through the owner's mega-lane cache, so nobody has to
flush anything to share it. `make unit-test-hbm` runs the bare-metal unit test
with the partition on the die.

The 4 MB on-die option was considered and not chosen.

For scale: Linux without an MMU has booted to a BusyBox shell on RISC-V in 8
MB (the Kendryte K210). A trimmed MMU kernel with a small initramfs is
expected to fit in 8 MB; the StripperOS micro profile must be sized to it
(section 7.2).

### 5.4 Unit address map (identical in every unit)

Each unit remaps its own resources to the same addresses, so all 256 units
boot one kernel image and one device tree.

| address | size | what |
|---|---|---|
| `0x0000_1000` | 4 KB | unit boot ROM (waits for the host, then jumps to RAM) |
| `0x0200_0000` | 64 KB | unit ACLINT (MTIMER, MSWI) |
| `0x0C00_0000` | 4 MB | unit PLIC (lane, mailbox, worker interrupts) |
| `0x1000_0000` | 4 KB | host mailbox and virtual console |
| `0x2000_0000 + (k << 20)` | 1 MB each | lane k: control registers, worker run/reset bits, pin map |
| `0x8000_0000` | 8 MB | unit RAM (stacked SRAM) |
| `0x1_0000_0000` | 255 MB | this unit's HBM partition |

Other units' RAM and the rest of HBM are not mapped; the only way out is the
host mailbox and DMA set up by the host.

### 5.5 Individual clocks

Each unit is its own clock domain (GALS):

* A per-unit all-digital PLL, fed by the die reference, sets the unit's core
  clock independently; the host can change it, gate it, or power the unit
  down.
* The unit-to-mesh boundary uses asynchronous FIFOs, so no unit depends on
  another's clock.
* The **timebase** (`mtime`) for every unit counts the shared die reference,
  not the unit's core clock, so all 256 Linux instances and the host agree on
  time even when their core clocks differ.
* Voltage is shared per group of units (for example per mesh row); full per-
  unit voltage control would need 256 regulators and is left out.

## 6. Die level

### 6.1 Mega-lanes

The 256 units are organized as **16 horizontal mega-lanes of 16 units**, the
same 16 + 1 pattern used for lanes and units, one level up:

* **Mega-lane k** is row k of the unit grid: 16 units, 4,096 workers.
* **Mega-lane cache** (4 MB per mega-lane, 64 MB per die, in
  the stacked SRAM die): one 256 KB slice above each unit in the row, line-
  interleaved by 128-byte line exactly like a lane (`home unit = line & 0xF`),
  so each line has one home in the mega-lane. It caches HBM for the 16 units
  of the row and is the place for data those units share (the 3SAT instance,
  clause tables). Unit RAM stays private; the mega-lane cache sits between
  unit traffic to HBM and the HBM ports.
* **Die controllers (16 + 1):** RV64GC cores like the unit controllers.
  Controller k runs mega-lane k: it hands out getfactors partitions to the
  16 units in its row, collects results, loads shared data into the
  mega-lane cache and manages its units' clocks and power. The 17th
  coordinates the 16 mega-lanes and talks to the BriansRISCV host. The 17
  run one SMP Linux instance (StripperOS micro profile), separate from the
  host's distro.
* No hardware coherence between mega-lane caches; sharing across rows goes
  through HBM with cache-block clean/invalidate, as between lanes.

### 6.2 Interconnect and memory

* **Mesh:** 16 x 16 routers, one per unit, 256-bit links. Each row is one
  mega-lane; row links carry mega-lane cache traffic, column links carry
  traffic to the HBM ports, the die controllers and the host.
* **HBM:** 4 HBM3 stacks, 64 GB, about 3.3 TB/s at 6.4 Gb/s per pin, which is
  about 12.8 GB/s per unit if all units stream at once. This die is meant for
  compute that lives in lane caches and unit RAM; HBM is for loading and
  results.
* **Host cluster:** 4 BriansRISCV cores (section 7.1), 2 MB shared L2, sitting
  on the mesh edge. Global map:

| address | what |
|---|---|
| `0x0200_0000` | CLINT |
| `0x0C00_0000` | PLIC (UART, unit events, PCIe link) |
| `0x1000_0000` | UART (16550-compatible) |
| `0x2000_0000` | PCIe root-complex registers (host cluster) |
| `0x8000_0000` | the cluster's own RAM |
| `0x40_0000_0000` | HBM, 64 GB, straight (no mega-lane cache); from 256 MB up the units' partitions |
| `0x100_0000_0000 + (u << 32)` | unit u's control window: reset, RAM loading, mailbox, status |
| `0x200_0000_0000` | the same, broadcast to every unit |
| `0x300_0000_0000` | die information (unit, lane and hart counts) |

Units reach the shared part of HBM through their mega-lane cache at
`0x40_0000_0000` (not the partitions: the die refuses those) and their mailbox
at `0x7F_0000_0000`. As built, with every register:
[`docs/die.md`](docs/die.md).

## 7. Software

### 7.1 BriansRISCV, made Linux-bootable

BriansRISCV today is RV64IM, M mode only. To boot OpenSBI and Linux it needs:

| needed | why | status |
|---|---|---|
| A (LR/SC, AMOs) | kernel locking, SMP | missing |
| F and D | standard riscv64 distro ABI (lp64d) | missing |
| C | distro binaries are compressed | missing |
| S and U modes, `medeleg`/`mideleg`, `sret` | kernel and user space | missing |
| Sv39 MMU (Sv48 optional), TLBs, hardware page-table walker, `sfence.vma` | virtual memory | missing |
| PMP, at least 8 entries | OpenSBI protects itself with it | missing |
| Instruction cache with `fence.i` | already present in BriansChip's `l1i_cache.sv` | done in BriansChip |
| Misaligned access | can stay a trap; OpenSBI emulates it | fine as is |
| `time` CSR | OpenSBI can emulate it, or add Sstc later | fine as is |
| PLIC and 16550-compatible UART | Linux drivers exist for these | UART must change |
| Device tree, OpenSBI `fw_jump`, kernel + initramfs | boot flow | `dts/` exists |

"Downward" for the first Linux boot: use the existing size knobs
(`BRV_WIDTH=4`, `BRV_ROB=64`) to make Verilator runs fast enough to boot a
kernel; widen afterwards. V (RVV 1.0) is not needed for Linux and can come
later.

### 7.2 Per-unit StripperOS ("micro" profile)

The current StripperOS manifest brings in Docker and WireGuard, which will not
fit in 8 MB. The unit profile:

* PREEMPT_RT kernel, no modules, no swap, initramfs only, BusyBox userland.
* `isolcpus=1-16 nohz_full=1-16 rcu_nocbs=1-16`: CPU 0 (unit controller) runs
  housekeeping; CPUs 1-16 (lane controllers) run the lane drivers.
* A `lane` driver per lane: loads worker programs, starts and stops workers,
  exposes completion and trap events to user space.
* virtio-console and virtio-net over the host mailbox; each unit PXE-boots its
  kernel from the host, which matches StripperOS's existing `pxe_boot.config`.

As built ([`docs/die.md`](docs/die.md), `make die-net-linux`): the host loads a
unit's kernel into it from a file in its own file system and starts it
(`bsc boot`), and the unit's console and network both reach the host. The
network is not virtio: it is two rings of Ethernet frames in the unit's HBM
partition with the mailbox as the doorbell, which needed one new wire on the
die (the host's doorbell interrupts the unit) and no device model. The unit
sees `eth0`, the host `bsc<unit>`, and a bridge on the host joins the units.

### 7.3 Primary duties and developer background jobs

Most cores are idle much of the time on purpose, so developers can give them
optional work between their assigned duties. Two priority levels:

* **Controllers (unit and die):** assigned duties run as real-time tasks on
  the PREEMPT_RT kernel; developer jobs run under SCHED_IDLE, so a duty always
  preempts them at once.
* **Workers:** a developer job runs in U mode. When the lane controller has a
  duty for that worker it raises the worker's software interrupt; the
  worker's M-mode runtime saves the job's registers to unit RAM, runs the
  duty, and resumes the job afterwards.
* Developers submit jobs to a queue per unit that its lane controllers
  drain.
* **Idle is cheap:** every worker, lane, unit and mega-lane has its own clock
  gate, and units and mega-lanes can be power-gated, so parked cores only
  leak.

### 7.4 getfactors on the workers

getfactors today runs on a C++ thread pool. On this die each worker runs a
small freestanding build of the solver core for one partition of Z (no
threads, no heap beyond a fixed arena, `rv64imac` soft-float, though the
solver uses no floating point). Die controllers split the search space across
mega-lanes, unit controllers split it across lanes, and the first worker to
find a satisfying assignment reports it upward and the rest are stopped.

As built ([`docs/die.md`](docs/die.md),
[`docs/worker-sat3.md`](docs/worker-sat3.md)): the host puts the instance in HBM
and loads every unit, die controllers hand partitions to the units of their
mega-lanes, and each worker runs getfactors' own method over its partition -
descending the bits of Z, forming the implied 2SAT instance at each step and
skipping the whole subtree when that instance is unsatisfiable - in 1,156 bytes
of code and 512 bytes of state, inside the 2 KB the worker has of its lane's
cache. Above 32 variables, where the 2n literals no longer fit one 64-bit mask
per literal, it sweeps its partition instead. When a worker finds a witness its
unit raises a stop flag and its other workers give their partitions up; the die
controllers then hold every unit still running in reset. `make worker-sat3`
checks the solver against exhaustive search, partition by partition.

### 7.5 Host Linux

Full distro on the 4 BriansRISCV cores. A `unit` driver loads each unit's
kernel into its RAM, releases its reset, sets its clock, and bridges its
console and network. A PCIe driver talks to the BriansArch package.

As built ([`docs/die.md`](docs/die.md), `make die-linux`): the host and the die
controllers each boot Linux 6.12 under OpenSBI from their own RAM, and the
host's and die controllers' programs run as their `/init`. Two drivers
([`sw/die/linux/driver`](sw/die/linux/driver),
[`sw/die/linux/pcie_rc`](sw/die/linux/pcie_rc)), interrupt driven through the
cluster's PLIC, do what this section asks: `/dev/bsc` loads, clocks, starts,
stops and watches the units and carries their consoles both ways;
`/dev/bscpcie` trains the link to BriansArch and runs its mailbox, memory window
and DMA. The host loads the units, sets their clocks and runs the whole
getfactors job through them; the die controllers run a process per mega-lane,
each on a CPU of its own. The same kernel also boots to a BusyBox shell in two
profiles, a small distro base for the host and a StripperOS micro profile for the
die controllers (`make cluster-linux`, `make cluster-linux-dctrl`). The units'
network is above (7.2). A distribution: `make cluster-distro` boots the host on
a kernel with what a distribution expects and Ubuntu 24.04 for riscv64 as its
root file system, an image in die HBM that Linux mounts through its own pmem
driver, and Ubuntu's own bash, dpkg and apt run on it. Its packages are
unpacked and not yet configured, and systemd has not been started: both are
minutes of work on a machine and out of reach of a simulation
([`docs/die.md`](docs/die.md)).

## 8. Estimates

Rough transistor counts: worker 0.3-0.8 million (logic, including its
register file); controller 2-5 million (logic, FPU and MMU, excluding caches);
SRAM at 6 transistors per bit.

| block | transistors | area at N2 (mm^2) |
|---|---|---|
| 65,536 workers (logic) | 20-52 billion | |
| 4,352 controllers (logic) | 9-22 billion | |
| lane crossbars, mesh, async FIFOs, host | 2-5 billion | |
| logic total, at 170-200 million per mm^2 | 31-79 billion | 153-467 |
| SRAM: worker 128 MB + controller L1s 68 MB + unit L2s 8 MB = 204 MB | 10 billion | 43 |
| HBM3 PHYs, PCIe, I/O, PLLs (from BriansChip's [ESTIMATES.md](https://github.com/bcroner/BriansChip/blob/main/docs/ESTIMATES.md)) | | 60-120 |
| **compute die** | **about 41-89 billion** | **about 260-630** |
| stacked SRAM die, 2 GB | about 103 billion | about 430-500 |

The compute die fits one 858 mm^2 reticle across the whole range. Unit tiles
are about 0.8-2.0 mm^2 each.

**Measured** ([`docs/synthesis.md`](docs/synthesis.md), `make synth`: Yosys to
the open ASAP7 cell library, transistors at 4 per NAND2 equivalent). The worker
is 0.32 million transistors, the bottom of its range, so the 65,536 workers are
21.0 billion. The controller is 3.2 million without its issue queue, so the
4,352 unit controllers are 14.1 billion. It was 7.0 million when first
measured: its physical register file was still sized for BriansRISCV's ten-wide
core, 384 registers under a reorder buffer of 32. At 96 (`BRV_PREGS`) every run
takes exactly the cycles it took before and the die has 13 billion fewer
transistors. Two ALU pipes instead of six (`BRV_ALU=2`) then saved 3.4 billion
more, at 6% more cycles for the host to boot Linux: a decision, taken, and one
flag to undo. The lane's, unit's
and mesh's own logic and the issue queue are not measured (the tools ran out
of memory or could not read them), so the table above stands for those rows.

**Power:** at the B200-derived rate in BriansChip's [ESTIMATES.md](https://github.com/bcroner/BriansChip/blob/main/docs/ESTIMATES.md) (about 4.8 W per billion
transistors at full load in N4P), the compute die would be 200-430 W at full
activity in N4P terms and less in N2. The stacked SRAM is mostly leakage and
should power-gate with its unit. A real number needs synthesis and switching
activity.

## 9. Board

* Two packages, each with its own voltage regulators and 4 HBM3 stacks.
* PCIe Gen6 x16 between them. This side is built
  ([`rtl/die/pcie_link.sv`](rtl/die/pcie_link.sv), `make pcie-test`): the root
  complex's registers, a DMA engine on the mesh edge, and a Linux driver
  ([`sw/die/linux/pcie_rc`](sw/die/linux/pcie_rc), `make cluster-linux-pcie`).
  The far end is a model when this die is simulated alone; the endpoint itself
  is built in BriansChip (`rtl/chip/pcie_ep.sv`), and the two are run against
  each other: `make board-test` verilates this die's host cluster and root
  complex and BriansChip's whole chip, each from its own repository, and joins
  them at the link's pins (`tb/tb_board.cpp`) -- memory both ways through the
  BAR, the mailbox answered by the other chip's software from its interrupt,
  cache coherence across the link, DMA between the chip's memory and this
  die's HBM -- and `make board-linux` runs the host's Linux and its driver
  against the same chip ([`docs/die.md`](docs/die.md)). In silicon the
  controller and PHY are vendor IP.
* BriansSupercompute's host is the board boot master; BriansArch boots its own
  Linux and appears to it as a PCIe device.
* Expect a 1 kW-class board, which points to liquid cooling.

## 10. Open decisions

1. ~~Stacked SRAM or on-die unit RAM?~~ Decided: 8 MB per unit, stacked.
1a. ~~Mega-lane cache size; die-controller Linux?~~ Decided: 4 MB per
    mega-lane; the 17 die controllers run their own Linux.
2. Controller core: single or dual issue? Are 8 KB + 8 KB L1s right?
3. Lane cache: direct-mapped or 2-way within a slice?
4. Does the unit L2 stay at 32 KB?
5. PCIe Gen6 or a custom board link between the two packages?
6. Worker floating point: soft-float only, or an offload path to the lane
   controller's FPU?
7. ~~How big is a unit's HBM partition?~~ Decided: 255 MB, so that the clusters'
   256 MB shared area fits in the same 64 GB (5.3).

## 11. Build plan

1. BriansRISCV: A, C, S/U, Sv39, PMP, then F/D; boot OpenSBI and Linux in
   Verilator at reduced width. **Done** in BriansRISCV (4-hart SMP Linux).
2. Worker core RTL and riscv-tests (rv64ui, um, ua, uc). **Done**:
   [`docs/worker.md`](docs/worker.md); `make test`.
3. One lane: 16 workers, the interleaved cache, refill port, pin and cache
   operations; an end-to-end test. **Done**: [`docs/lane.md`](docs/lane.md);
   `make test`.
4. One unit: 17 controllers booting SMP Linux from unit RAM, driving 16
   lanes. **Done**: [`docs/unit.md`](docs/unit.md). At full size (17
   controllers, 16 lanes, 256 workers) SMP Linux boots with its kernel in the
   8 MB unit RAM and the HBM partition as memory, and 16 processes drive all
   16 lanes at once from user space, every result correct and every one of
   3.8 billion controller instructions checked against the model. Also tested
   at 3 controllers / 2 lanes (Linux) and 2, 4 and 16 lanes (bare metal). The
   full-size run is with the controllers' instruction caches, and from before
   their register file and ALU pipes were cut down; with its HBM partition on
   the die, a 3-controller unit boots to its shell.
5. Mesh, HBM ports and host; scale to 4 units in simulation, then 256 by
   parameter. **Done**: [`docs/die.md`](docs/die.md). Write-back, line-interleaved
   mega-lane caches over 4 HBM stacks, the host and die-controller clusters on the
   mesh edge, and per-unit control windows. `make die-getfactors`: the host loads 4
   units (2 mega-lanes) and the instance, the die controllers hand out partitions,
   the units read the instance through their mega-lane caches and 128 workers find
   and return a witness that the host checks. `make mesh-test`: random traffic
   against a golden memory. `make die-full`: the full 256-unit die (69,909 cores)
   verilates clean with `-Wall`.

   The workers run the getfactors solver core (7.4,
   [`docs/worker-sat3.md`](docs/worker-sat3.md)), checked against exhaustive
   search by `make worker-sat3`, and a witness stops the workers and units still
   searching.

   Per-unit clocks (5.5): a clock divider and gate per unit, the die's timebase
   as every unit's `mtime`, a handshake at each unit's mesh boundary; every unit
   starts gated and the host starts the ones it uses. `make cdc-test` tests the
   crossing alone, `make die-gals` runs the job with every second unit at half
   the clock. HBM partitions (5.3): 255 MB per unit above a 256 MB shared area, over the
   mega-lanes, refused to every other unit by the die, visible to the host at
   their place in HBM (`make unit-test-hbm`, and every die run).
   The link to BriansArch (9): the root complex's registers, a DMA engine on the
   mesh edge and a model of the endpoint (`make pcie-test`; the host checks it
   in every die run), and the board as two packages, this root complex against
   BriansChip's own RTL (`make board-test`, `make board-linux`). Linux on the host and die controllers (7.5,
   `make die-linux`): both boot and run the job from user space, through the die's
   drivers and interrupts.

Synthesis (8, `make synth`): the worker, the controller's blocks but its
issue queue, and the die's small blocks are measured; see docs/synthesis.md for
what is not and why.

The units' network and a distribution on the host (7.2, 7.5): `make die-net`,
`make die-net-linux`, `make die-net-linux-bridge`, `make cluster-distro`.

Next: the blocks synthesis could not reach, and power, which needs switching
activity; on a machine or an emulator fast enough, the distribution's first
boot (configuring its packages, then systemd).

## Sources

* N2 SRAM density about 38 Mb/mm^2: Tom's Hardware, "TSMC's N2 process has a
  major advantage over Intel's 18A: SRAM density"; IEEE Spectrum on TSMC N2.
* Linux on the 8 MB Kendryte K210: CNX Software, "How to Build & Run Linux on
  Kendryte K210 RISC-V NOMMU Processor".
* Reticle size, N2 logic density and B200 power: see BriansChip's [ESTIMATES.md](https://github.com/bcroner/BriansChip/blob/main/docs/ESTIMATES.md).
