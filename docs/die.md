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
| per-unit clocks | `rtl/die/unit_clock.sv`, `rtl/die/unit_port_cdc.sv` | one domain per unit | the same |
| link to BriansArch | `rtl/die/pcie_link.sv` | PCIe Gen6 x16 root complex (vendor IP) | registers, DMA, link latency, endpoint model |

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
| `0x40_0000_0000 + a` | die HBM byte `a`, through the row's mega-lane cache: the shared part (`a < PART_BASE`) and the unit's own partition. Another unit's partition is refused (reads 0, writes nothing, counted) |
| `0x7F_0000_0000` | `MBOX_IN` (read): the word the clusters left for this unit |
| `+ 0x08` | `MBOX_OUT`: a word for the clusters |
| `+ 0x10` | `ML_CLEAN` (write an HBM offset): write that line back to HBM |
| `+ 0x18` | `ML_FLUSH` (write an HBM offset): write it back and drop it |
| `+ 0x20`, `+ 0x28`, `+ 0x30` | `UNIT_ID`, `NUM_UNITS`, `ROW_UNITS` (read only) |
| PLIC source 30 | a cluster has written `MBOX_TO`; held until the unit reads `MBOX_IN` |
| `+ 0x38` | `HBM_OFF`: the HBM offset of this unit's partition (read only) |
| `+ 0x40`, `+ 0x48` | `PART_BASE`, `PART_BYTES` (read only) |

A unit's own HBM partition is also at `0x1_0000_0000` in its map (docs/unit.md),
which is where its software uses it.

From the **host and die-controller clusters** (their RAM is at `0x8000_0000`,
CLINT, UART and finisher as in a unit):

| address | what |
|---|---|
| `0x0C00_0000` | PLIC: source 1 the UART, 2 the units' events, 3 the PCIe link (host cluster) |
| `0x2000_0000` | the PCIe root complex's registers (host cluster only), below |
| `0x40_0000_0000 + a` | die HBM byte `a`, straight to HBM; from `PART_BASE` up, the units' partitions (below) |
| `0x100_0000_0000 + (u << 32)` | unit `u`'s control window, below |
| `0x200_0000_0000` | the same registers in every unit at once (writes only) |
| `0x300_0000_0000` | die information: `NUM_UNITS`, `ROW_UNITS`, `UNIT_LANES`, `HOST_HARTS`, `DCTRL_HARTS`, `PART_BASE`, `PART_BYTES` at 0x00-0x30; at 0x40-0x58 one bit per unit that has an enabled event for the asking cluster |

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
| `0x38` | `CLKDIV`: bits 7:0 the divisor (the unit runs at the reference / (d + 1)), bit 8 gate; the divisor is taken only while the unit is held in reset, the gate any time. Every unit starts gated |
| `0x40` | `CONSOLE`: a read takes the next character the unit printed (bit 8: there was one; bit 9: some were lost); a write sends a character to the unit's UART |
| `0x48` | `EVENT`: bit 0 the unit exited, bit 1 it wrote `MBOX_OUT` (write 1 to clear; each cluster has its own copy), bit 2 console characters are waiting |
| `0x50` | `EVENT_EN`: which of those interrupt the asking cluster |

The console is the unit's 16550 seen from the die: 256 characters out and 16 in
(`rtl/die/async_fifo.sv`), across the unit's clock domain. What a unit printed
can still be read after it is held in reset.

## HBM partitions (spec 5.3)

The bottom `HBM_SHARED_MB` of HBM is the clusters' shared area: the job of this
document lives there, and every unit reads it through its mega-lane cache. What
is left is divided equally between the units:

```
partition base  = HBM_SHARED_MB + unit * partition size        (PART_BASE + u * PART_BYTES)
partition size  = (HBM_TOTAL_MB - HBM_SHARED_MB) / NUM_UNITS
```

On the die that is 64 GB, 256 MB shared and 256 units, so 255 MB per unit. In
simulation it is 16 MB and 4 MB shared, so 3 MB per unit at four units. The die
refuses to elaborate if the shared area leaves nothing or a partition is not
whole lines. In the unit's own map the partition is `0x1_0000_0000`, where its
Linux uses it as memory and its lanes cache it (docs/unit.md).

* **Enforced in hardware.** A unit's die port reaches only the shared part and
  the unit's own partition; an access to another's (or an `ML_CLEAN`/`ML_FLUSH`
  of such an offset) is answered by the unit's own registers instead, reading 0
  and writing nothing, and the die counts it (`part_denied_o`).
* **It goes over the mega-lane.** The unit's window becomes an address on its die
  port, and the row's mega-lane cache serves it like the rest of HBM. A unit's
  number comes in on a port rather than as a parameter, so all 256 units are one
  parameterization: with a per-unit parameter Verilator's hierarchical build
  (`make die-full`) has 256 blocks to elaborate instead of one.
* **The clusters share the owner's cache line.** A host or die-controller access
  to a partition goes in on that unit's own mesh port, in between the unit's
  accesses, so it hits the same mega-lane line and neither side has to flush. It
  is on the die's clock, so it works with the unit running, held in reset or
  gated. The PCIe DMA engine does not do this: it goes straight to HBM, so a DMA
  to or from a partition needs the unit to flush (`HBM_OFF` tells it where its
  partition is).

Inside the unit (`rtl/unit/unit.sv`, `HBM_VIA_DIE`):

* **Data is not cached in the controllers.** Their L1Ds hold unit RAM only, so a
  load or store in the window is one doubleword on the die port, and the
  mega-lane cache does the caching. Page tables may live there.
* **Code is.** Each controller has an 8 KB instruction cache
  (`rtl/controller/mem/l1i_cache.sv`), which reads a 64-byte line of the
  partition as eight doublewords. Every write of the partition by any controller
  or lane of the unit drops the line, so code written there runs after a
  `fence.i`, as on unit RAM. Code the host writes into the partition of a unit
  that is already running is not seen this way: load it first.
* **Atomics work.** An atomic reads over the die port and writes the result back
  (`X_AMO_WR`); nothing else of the unit can get between, and nothing outside the
  unit takes part. LR/SC use the bus's reservations, which any other hart's or
  lane's write of the line breaks. Atomics on the rest of the die port are not
  supported. A cluster's plain write to a partition does not break a
  reservation, so a unit and the clusters should not share an LR/SC lock there.
* **A lane's line goes out whole**, as sixteen doublewords (`X_LINE`).
* The die port serves one transfer at a time, lanes before controllers.

`make unit-test-hbm` runs the whole bare-metal unit test
([docs/unit.md](unit.md)) with the partition on the die, the testbench standing
in for the mega-lane, at die-port latencies of 3 and 11 cycles: the lanes' jobs
and results, all the controllers adding to shared counters with LR/SC and with
AMOs, code run from the partition and rewritten there, and S mode with its page
table there. It fails with the reservation rule or the instruction caches'
invalidation taken out.

## Per-unit clocks (spec 5.5)

Every unit is its own clock domain. `rtl/die/unit_clock.sv` stands for the
per-unit PLL, its clock mux and its gate cell: a unit runs at the die reference
divided by `CLKDIV + 1`, or at the reference itself when `CLKDIV` is 0. The
divisor is only taken while the unit is held in reset, so the source changes at
reset release, and the select is latched on the low phase of the reference.
Bit 8 gates the unit's clock at any time, which freezes the unit and starts it
again cleanly. Every unit comes out of power-on reset gated (README 7.3: idle
is cheap); the host starts the clocks of the units it uses. A unit held in
reset and not gated is clocked by the reference, so the clusters load its RAM
at full rate whatever divisor is set.

`rtl/die/unit_port_cdc.sv` is the crossing between a unit and the mesh: the die
port carries one transaction at a time, so it is a four-phase request /
acknowledge handshake through two flops each way, the payload crossing as
stable data qualified by the handshake, about four unit clocks plus four die
clocks per access on top of the mesh and HBM. Several outstanding transactions
would need a real FIFO, as the spec says.

The die controllers put units back in reset while they are still searching, so
a unit can disappear with an access under way. The die side keeps its own copy
of the access and finishes it unchanged, then drops the answer. (Before, the
address went to zero under the mega-lane cache while it was filling or writing
back a line, which could have written the line to the wrong place.)
`make cdc-test` resets the unit in the middle of one access in eight, and fails
on the earlier version.

`mtime` is the die's timebase (`die_mtime`), counted on the reference and fed to
every unit (`MTIME_EXT`), so the units and the clusters agree on time whatever
their core clocks are; writes to `mtime` inside a unit are ignored.

`make cdc-test` tests the crossing alone at four clock ratios against a model;
`make die-gals` runs the whole end-to-end job with every second unit at half the
reference (`CLKDIV_ODD`, set by the host before it releases the units).

## The link to the BriansArch package (spec section 9)

`rtl/die/pcie_link.sv` holds the root complex's registers, in the host cluster's
map at `0x2000_0000` (the host cluster only), a model of the link as a
per-doubleword latency, and a model of the endpoint (memory and a mailbox that
answers with the word plus one):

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
| `0x50` | `IRQ_EN`: bit 0 interrupts the host while DMA done is set |

The DMA engine has an edge port of the mesh of its own (the third, beside the
two clusters), so its traffic reaches HBM the way the clusters' does.
`make pcie-test` tests it alone (training, the mailbox, the window, DMA both
ways, no DMA while the link is down); the host brings the link up and checks
it at the end of every die run. In silicon the controller and PHY are vendor
IP and the endpoint is the other package (`rtl/chip/pcie_ep.sv` in BriansChip).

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
tb-board: 16224 cycles; 660 reads and 78 writes crossed the link, 58 of them the chip's memory; the DMA engine did 16 reads and 16 writes of die HBM
```

`make board-linux` is the host's Linux and its driver, unchanged, against the
same chip ([`board-linux-boot.log`](logs/board-linux-boot.log), 66,755,236
cycles). The probe's mailbox word is now answered by BriansChip's software; the
window is BriansChip's HBM; the DMA engine's two completions arrive as the
driver's interrupts; and the last command asks the chip, over the mailbox, what
its own CPU reads where the DMA engine put the word:

```
[    2.073067] brians-pcie-rc 20000000.pcie-rc: link up, gen 6 x16
[    2.077652] brians-pcie-rc 20000000.pcie-rc: BriansArch endpoint answered its mailbox
# cat link                                         -> up gen 6 x16
# echo 0xbadc0ffee0ddf00d > window; cat window     -> 0xbadc0ffee0ddf00d   (chip memory, 0x100200 in the BAR)
# echo "0x100200 0x40000 8 1" > dma; cat dma       -> done                 (chip -> die HBM)
# echo 0 > window; echo "0x100200 0x40000 8 2" > dma; cat window  -> 0xbadc0ffee0ddf00d   (and back)
# echo 0xa100000000100200 > mbox; cat mbox         -> 0xbadc0ffee0ddf00d   (read by the chip's CPU)
# grep pcie-rc /proc/interrupts                    -> 2 (the two DMA completions)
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
   partition count for this many workers (`2^chops >= workers`), starts the
   units' clocks (with `CLKDIV_ODD`, every second unit at a lower one), leaves a
   token and a two-instruction function in every unit's HBM partition, and loads
   every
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
   answers the host's token through its own partition (`0x1_0000_0000`), with the
   host's function running from there, leaves a signature and its result there
   too, prints "ok" and the character the host sent it on its console, tries its neighbour's partition through the
   shared window both ways (the die refuses both), and writes its finisher.
4. **Host** waits for `DONE`, checks the witness against every clause itself,
   checks the slot in HBM (so the flushes arrived) and exit code of every unit
   that was not stopped early, reports what the stop flags did, reads every
   unit's partition and console back, claims the interrupt their exits raised,
   brings up the link to BriansArch
   and checks it, and ends the run through `tohost`. The testbench checks the
   witness against the instance again, and that the die refused exactly two
   partition accesses per unit that ran.

Result (4 units, 2 mega-lanes, 128 workers, 14 variables, 64 clauses with a
planted witness in the last unit's partition):

```
host: die of 4 units (2 mega-lanes of 2), 128 workers, 3 die controllers
host: instance in HBM: 14 variables, 64 clauses, 2^7 partitions
host: unit programs loaded (broadcast)
host: 1 of 4 units found a satisfying assignment, 1 held in reset once the witness was in
host: stop flags raised 1, workers that gave their partition up 1
host:   unit 3: stop flag at its cycle 295177, 1 of its workers gave up
host: partitions: 3 units answered through their own, 0 problems
host: consoles and events: 0 problems
host: witness=0x0000000000003e91 satisfies all clauses
host: link to BriansArch up, gen 6 x16
host: link: mailbox, window, 256 bytes of DMA each way: 0 problems
host: DIE-GETFACTORS PASS
tb: 4 units, 392032 cycles (units ran 20320-392032); mega-lane hits 886 misses 35 write-backs 19; HBM reads 9645 writes 197
tb: 1 of 4 units held in reset once the witness was in (host reported 1)
tb: partition accesses refused 6 (want 6)
tb: PASS
```

`make die-gals` (odd units at half the reference): the same witness, 1,360,290
cycles, PASS.

(about 12 minutes to build and run on 2 cores; the solver core costs about a
quarter more cycles than the sweep it replaced at this partition size, and far
less above a few thousand assignments per partition, see
[docs/worker-sat3.md](worker-sat3.md)). The checks were confirmed to
fail when broken: with lane controllers checksumming one word too few, every
unit reports code 1 and the host fails the run.

## A distribution on the host (`make cluster-distro`)

The host's other Linux images are a BusyBox in an initramfs. This one
(`sw/die/linux/build-distro.sh`) is the base of a distribution:

* **The kernel** is the cluster's, with what a distribution expects of one on
  top (`sw/die/linux/distro.config`): the options systemd's README lists,
  cgroups and namespaces, ptys, tmpfs and devtmpfs, ext4, squashfs and overlay,
  loop devices, loadable modules, IPv4, IPv6, bridging and netfilter.
* **The root file system** is Ubuntu 24.04 for riscv64, from Ubuntu's own
  packages: debootstrap's first stage, and the rest of the minimal base (apt,
  iproute2 and so on) unpacked over it. 130 MB, 69 MB as a squashfs image.
* **It lives in die HBM**, the only storage the die has. The device tree puts a
  `pmem-region` node on the part of the HBM window where the image is and
  Linux's own pmem driver makes `/dev/pmem0` of it: no new driver. The host's
  die port moves one doubleword at a time, so it is a slow disk.

`make cluster-distro` boots it on the host cluster with 256 MB
([`cluster-distro-boot.log`](logs/cluster-distro-boot.log), 629,282,026
cycles, 1,055,111 doublewords read from HBM):

```
VFS: Mounted root (squashfs filesystem) readonly on device 259:0.
Run /sbin/init-sim as init process
*** Ubuntu 24.04 LTS (riscv64) on the BriansSupercompute host cluster ***
    Linux 6.12.0-dirty, 1 hart(s); root is /dev/pmem0 squashfs in die HBM
root@(none):/# head -2 /etc/os-release; uname -srm; dpkg --version | head -1; apt --version; ...
PRETTY_NAME="Ubuntu 24.04 LTS"
Linux 6.12.0-dirty riscv64
Debian 'dpkg' package management program version 1.22.6 (riscv64).
apt 2.7.14 (riscv64)
302                                   (programs in /usr/bin)
/dev/root        70M   70M     0 100% /
Mem:             245          12         224           0          14         233
```

So Ubuntu's own bash, coreutils, dpkg, apt and iproute2, dynamically linked
against Ubuntu's glibc, run on these cores unchanged.

What this is not, and why:

* **The packages are unpacked, not configured.** debootstrap's second stage
  runs every package's own scripts on the target, which is minutes of dpkg on a
  real machine and far beyond a simulation that takes ten minutes to start
  bash. It is the first thing to run on the machine
  (`/debootstrap/debootstrap --second-stage`); the image carries everything it
  needs.
* **systemd has not been started**, for the same reason; the kernel is given
  `init=/sbin/init-sim`, a script that mounts what a shell needs. The kernel
  has what systemd asks for, and that is untested until it runs.
* **The image is read-only** (squashfs). A machine would copy it to writable
  storage first, or mount an overlay; the kernel has both.
* Nothing here was checked against a second implementation: this run trusts the
  RTL simulation, and the first real boot is where that trust gets tested.

Two lessons. The first image could not find `/bin/bash`: Ubuntu's `/bin`,
`/sbin` and `/lib` are links into `/usr`, and unpacking a package that still
ships files under them straight onto the root replaced the links with
directories. Packages are now unpacked aside and moved under `/usr`, and the
build stops if a link is gone. And starting a program is slow here in a way
worth knowing about: ten minutes of simulation from `Run /sbin/init-sim` to
bash's first line, nearly all of it reading and inflating 128 KB squashfs
blocks one doubleword at a time.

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

## Linux on the host and die controllers (`make die-linux`)

Both edge clusters boot Linux 6.12 under OpenSBI 1.6 from their own RAM (32 MB
each in simulation), and the job of the run above is driven from their user
space: `/init` on the host is `sw/die/host.c` and on the die controllers
`sw/die/dctrl.c`, the same sources as the bare-metal programs, built with
`DIE_LINUX` (`sw/die/linux/dl.h`). They are freestanding (raw system calls, no
libc), so each is the whole of its cluster's initramfs, and they reach the die
through its drivers, `sw/die/linux/driver/bsc_die.c`, built into the kernel
(`/dev/mem` is off):

* **`/dev/bsc`**: load a unit's RAM (or every unit's at once), set or gate its
  clock, start it, stop it, read its status, sleep until a unit exits or writes
  its mailbox, and read and write the units' consoles. `mmap` gives the die's
  memory windows (HBM, unit control, die information), uncached. On the host it
  is interrupt driven; the die controllers watch their units by polling, which is
  their assigned duty, and take no interrupt from it.
* **`/dev/bscpcie`** (host; its own driver, `sw/die/linux/pcie_rc/brians_pcie_rc.c`):
  train the link, the mailbox, the endpoint's memory by `pread` and `pwrite`, and
  DMA that sleeps until the engine's interrupt. The driver trains the link and
  checks the endpoint's mailbox when it probes, and has the same in sysfs for a
  shell: `link`, `mbox`, `window`, `window_addr` and `dma`, under
  `/sys/bus/platform/drivers/brians-pcie-rc/`.

On the
die controllers the coordinator forks a process per mega-lane and pins it to a
die-controller CPU of its own (`sched_setaffinity`), sharing their state in an
anonymous shared mapping, as the bare-metal hart `k + 1` runs mega-lane `k`.

| piece | file |
|---|---|
| kernel (one for both clusters) | `sw/die/linux/build-kernel.sh`: the unit's configuration, no built-in initramfs, plus the drivers |
| device trees | `sw/die/linux/gen_dts.py`: the cluster's harts, its RAM, CLINT, PLIC, 16550, finisher, the units and the PCIe link, the initramfs |
| firmware, initramfs | `sw/die/linux/build-job.sh`: an OpenSBI `fw_payload` per cluster with its device tree, and `/init` |
| user space | `sw/die/linux/dl.h` with `sw/die/host.c`, `sw/die/dctrl.c` |

Memory in each cluster: OpenSBI at `0x8000_0000` with the kernel at
`0x8020_0000`, the initramfs at `0x8180_0000` and the device tree at
`0x81F0_0000`. The testbench loads those images (`+host_bin=`, `+dctrl_bin=`), and
the host's `/init` ends the run by powering its cluster off, through OpenSBI and
the finisher.

`make die-linux-kernel` builds the kernel (4 minutes on 2 cores); `make
die-linux` builds the rest and runs it on a smaller die than the bare-metal run,
2 units of 1 lane in 1 mega-lane, so the simulation keeps up with two kernels:
about 30 million cycles, half an hour. The host and 3-hart die-controller
kernels reach `/init` at 1.45 s of the 10 MHz timebase (14.5 million cycles),
then the same steps as above follow from user space:

```
[    1.448549] Run /init as init process
host: Linux user space on the host cluster
host: die of 2 units (1 mega-lanes of 2), 32 workers, 3 die controllers
host: instance in HBM: 14 variables, 64 clauses, 2^5 partitions
host: unit programs loaded (broadcast)
dctrl: dctrl: Linux user space on the die controllers, 1 mega-lanes
dctrl: dctrl: done, witness 0x8000000000003e40
host: 1 of 2 units found a satisfying assignment, 1 held in reset once the witness was in
host: stop flags raised 1, workers that gave their partition up 0
host:   unit 1: stop flag at its cycle 449712, 0 of its workers gave up
host: partitions: 1 units answered through their own, 0 problems
host: witness=0x0000000000003e40 satisfies all clauses
host: link to BriansArch up, gen 6 x16
host: link: mailbox, window, 256 bytes of DMA each way: 0 problems
host: DIE-GETFACTORS PASS
```

Linux found a bug the bare-metal runs could not: an interrupt arriving while
a controller waited for a die-port store made the core take the trap and then
perform the store again, though the die had already done it. Under Linux a
timer interrupt during a `LOAD_DATA` store advanced `LOAD_ADDR` twice, shifted
the units' worker program by 8 bytes, and the units found no witness; whether
it happened depended on where the timer fell, so one run passed and the next
failed. The controller now lets an access already on the bus finish before it
takes an interrupt (`rtl/controller/backend/rob_640.sv`,
`rtl/controller/VENDOR.md`; the same change is due in BriansRISCV).

Full log: [`logs/die-linux.log`](logs/die-linux.log). The spec asks for a full
distribution on the host and StripperOS's micro profile on the die controllers;
what boots here is the unit's slimmed kernel with the die program as `/init`,
which is what fits a simulation.

### A shell on a cluster (`make cluster-linux`, `make cluster-linux-dctrl`)

`sw/die/linux/build.sh` builds the other kind of image: the same kernel and
drivers with a BusyBox shell in place of the job, in one binary (OpenSBI, kernel,
initramfs) at `0x8000_0000`. Two profiles: `host`, the applets of a small distro
base (32 MB), and `dctrl`, the StripperOS micro profile with what a controller
needs to start, report and run its jobs (16 MB). `tb/tb_cluster.cpp` boots
`rtl/die/die_cluster.sv` by itself, with the die port answering zeros (so the
units' driver finds no units and says so), types a command on the console and
waits for the answer. That covers the PLIC, the console both ways and, with three
harts, SMP bring-up. `make die-linux-shell` boots the host's shell on the whole
die, where both devices are there.

`make cluster-linux-pcie` boots the host's shell on
`rtl/die/cluster_with_pcie.sv`, the cluster and the link wired as the die wires
them, and drives the link from the shell through sysfs: a word into the
endpoint's memory, out to HBM by DMA, back again and read the same, each DMA
with its interrupt
([`die-host-cluster-pcie-boot.log`](logs/die-host-cluster-pcie-boot.log)).

The host's shell has also been booted on the whole die at one unit, with a typed
command answered, in 54.5 million cycles
([`die-linux-boot.log`](logs/die-linux-boot.log), from before the instruction
caches and the drivers). The units cost the time: they are evaluated every cycle
even while held in reset. Give a long run the machine to itself, since a Verilator
build beside it starves it.

The command typed at the shell computes its marker (`echo CLUSTER-LINUX-$((21 * 2))`),
so the console's echo of the typed line cannot pass for an answer.

The clusters' kernels use FLATMEM, unlike the unit's: a cluster's RAM is one
contiguous region, and at 16 MB SPARSEMEM cannot even allocate its section map.

| profile | harts | cycles to an answered command | log |
|---|---|---|---|
| host | 1 | 56,220,612 | [`die-host-cluster-linux-boot.log`](logs/die-host-cluster-linux-boot.log) |
| dctrl | 3 | 48,087,311 | [`die-dctrl-cluster-linux-boot.log`](logs/die-dctrl-cluster-linux-boot.log) |

## The units' network (spec 7.2, 7.5)

Each unit has one point-to-point Ethernet link to the host. The spec asked for
virtio-net over the mailbox; what is built is smaller and needs no device model
on either side: two rings of frames in the unit's own HBM partition, and the
mailbox as the doorbell. `sw/die/linux/driver/bscnet.h` is the whole protocol,
and the same file is compiled into the unit's Linux driver, the host's, and the
bare-metal test.

* **Where.** The 128 KB below the lane-job area at the top of the unit's
  partition. The unit reaches it through the die port's HBM window at the
  offset the die tells it (`HBM_OFF`), the host at the same place in its own
  HBM window; both go through the unit's mega-lane cache, so they see the same
  bytes. A unit's device tree reserves it.
* **Rings.** Sixteen slots of 2 KB each way, a doubleword of length and then
  the frame; free-running produce and consume counters, each written by one
  end only.
* **Kicks.** After putting a frame, or taking one from a full ring, an end
  tells the other to look. The unit writes `MBOX_OUT`, which is the host's unit
  event (PLIC source 2) as before. The host writes `MBOX_TO`, and that now
  interrupts the unit: the die holds the unit's **PLIC source 30** from a
  cluster's write of `MBOX_TO` until the unit reads `MBOX_IN`
  (`mbox_pend` in the die, `ext_irq_i` on the unit, synchronized into the
  unit's clock). Before this a unit could only poll its mailbox.
* **The host's end** is in the die's driver: `BSC_IOC_NET` makes `bsc<unit>`,
  an Ethernet device, and from then on that unit's network kicks are the
  kernel's and are not reported to user space. Bridge the devices
  (`brctl addif br0 bsc0 ...`) and the units reach each other.
* **The unit's end** is `sw/unit/linux/bscnet_unit.c`, `eth0` there. The link
  is up when the host has made its device and the unit has opened its own, in
  either order.
* **`bsc`** (`sw/die/linux/bsc.c`) is the units from the host's shell: `bsc
  boot 0 /lib/unit.bin` starts a unit's clock, loads that file into its RAM,
  makes its network device and releases it; `bsc console` prints what units
  print; `bsc type` types on a unit's console.

Three runs, each on the die's own RTL:

**Bare metal** (`make die-net`, in CI, 2,282,292 cycles). Two units. The host
sends each 48 frames of every length from 60 to 1,514 bytes, three times what a
ring holds, as fast as the ring takes them; the unit, asleep until the die
interrupts it, checks each and sends it back inverted; the host checks each
echo. The unit leaves through its finisher with how many frames it took,
whether any was wrong and whether it was ever interrupted, and the host checks
all three.

**Linux at both ends** (`make die-net-linux`,
[`die-net-linux.log`](logs/die-net-linux.log), 290,929,820 cycles). One unit.
The host boots, loads the unit's Linux - 5.6 MB, a file in the host's own file
system - into the unit through the driver, makes `bsc0` and starts the unit.
The unit's Linux boots, brings up `eth0` and pings the host; the host pings the
unit:

```
# bsc boot 0 /lib/unit.bin
bsc: 5647880 bytes of /lib/unit.bin at 0x80000000
bsc 4000000000.units: bsc0: the network of unit 0, rings at HBM 0x43d0000
bsc: unit 0 started
unit0: 3 packets transmitted, 3 packets received, 0% packet loss
unit0: UNIT-NET-42 unit 0 reached the host
# ping -c 2 -W 30 10.0.0.2
64 bytes from 10.0.0.2: seq=0 ttl=64 time=9.422 ms
64 bytes from 10.0.0.2: seq=1 ttl=64 time=9.052 ms
2 packets transmitted, 2 packets received, 0% packet loss
```

In this run the unit's Linux keeps its memory inside the unit
(`DIE_UNIT_HBM=local`, simulation only), because with its memory behind the die
port a unit's Linux takes ten times the cycles to boot (docs/unit.md). The
rings are in its HBM partition on the die either way, so the network is the
same.

**Two units, bridged** (`make die-net-linux-bridge`,
[`die-net-linux-bridge.log`](logs/die-net-linux-bridge.log), 341,301,737
cycles, on the controllers as they are now, two ALU pipes). Two units in two
mega-lanes. The host boots both from the same file, puts `bsc0` and `bsc1` in a
bridge with its own address on it, and each unit pings the host. The host then
types a ping on unit 0's console, and unit 0 reaches unit 1 through the host:

```
unit0: 3 packets transmitted, 3 packets received, 0% packet loss
unit0: UNIT-NET-42 unit 0 reached the host
unit1: 3 packets transmitted, 3 packets received, 0% packet loss
unit1: UNIT-NET-42 unit 1 reached the host
unit0: 64 bytes from 10.0.0.3: seq=0 ttl=64 time=15.726 ms
unit0: 64 bytes from 10.0.0.3: seq=1 ttl=64 time=9.073 ms
unit0: 2 packets transmitted, 2 packets received, 0% packet loss
br0		8000.024253430100	no		bsc0
							bsc1
```

(The one-unit run above was started before the controllers went from six ALU
pipes to two.)

**With the units' memory behind the die port** (`make die-net-linux-full`): the
same two units, bridged, but each unit's Linux keeping its memory in its HBM
partition, as on the die. This one was
not completed. It was stopped after ten hours of simulation, with the host
booted, both units loaded, started and bridged, and neither unit's end of its
link up yet. A unit's Linux takes about ten times the cycles to boot this way
(docs/unit.md), three Linuxes were running at under ten thousand cycles a
second, and the run gave no sign of where the units were, because their
consoles went only to a file on the host. The testbench now has
`+unit_consoles`, which prints each unit's console from the die's pins, and the
target uses it: it is a run for a machine that can be left for a day, and it
will show its progress. What it would add to the bridged run above is only the
units' own memory being behind the die port while they network, and that path
is exercised on bare metal in every die run and under Linux on a unit by itself
(`make unit-linux-hbm`).

A lesson from the bare-metal test, which cost a failed run: **a unit's clock
comes before its load.** A unit starts with its clock stopped and its RAM is
loaded on its own clock, so words loaded first are silently lost and the unit
starts on an empty memory. The die's own job started the clocks first and never
met it. `bsc boot` does it in the right order; `bsc load` alone does not check.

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
