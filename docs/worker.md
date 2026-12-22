# Worker core

`rtl/worker/worker_core.sv`: the core that BriansSupercompute has 65,536 of
(README section 3). RV64IMAC + Zicsr + Zifencei + Zicbom, M and U modes,
4 PMP entries, no MMU, no F/D.

## Pipeline

| stage | does |
|---|---|
| F | fetch: a 2-word buffer assembles 16- and 32-bit instructions, including 32-bit ones that straddle two words; each 16-bit parcel is PMP-checked on its own |
| D | C expansion, decode, register read (write-back bypassed), load-use hazard check |
| E | ALU, branches (static not-taken, 2-cycle penalty), address generation, iterative multiply (16 cycles) and divide (64 cycles) |
| M | memory access, CSRs, exceptions and interrupts: the commit point |
| W | register write-back and the retire trace |

* Traps, `mret`, CSR instructions and `fence.i` commit in M, flush the
  younger stages and refetch.
* Interrupts are taken at an instruction boundary in M, never while a data
  access is outstanding. In U mode they are always enabled (as the privileged
  spec requires); priority MEI > MSI > MTI; direct and vectored `mtvec`.
* `wfi` waits in M until `mip & mie` is nonzero, then retires; in U mode with
  `mstatus.TW` it is illegal.
* Misaligned loads, stores and atomics trap (the M-mode runtime can emulate
  them).
* Cache-block operations (`cbo.clean`, `cbo.flush`, `cbo.inval`) work on
  128-byte lines (the lane line). In U mode they need `menvcfg.CBCFE` /
  `menvcfg.CBIE`; they pass PMP if the line is readable or writable.
* Counters: `cycle`, `time` (from the unit timer), `instret`; U-mode access
  under `mcounteren`. `mhpmcounter3..31` and `mhpmevent3..31` read as zero.

## Buses

Both buses may answer in the same cycle as the request, or later.

* **ibus**: 32-bit aligned word reads. The address may change any cycle;
  `ready` answers the address presented in that cycle.
* **dbus**: one doubleword-aligned access at a time, held until `ready`.
  Stores carry a byte mask; atomics (`amo`, with funct5) and cache-block
  operations (`cbo`) are performed on the memory side (the lane's home slice,
  README section 4.2). For SC, `rdata` returns 0 (success) or 1 in the
  addressed word lane. `err` reports an access fault.

## Verification

* **Reference model** (`tb/worker_iss.hpp`): an instruction-set simulator of
  exactly the worker's ISA. It passes the 103 riscv-tests below on its own
  (`make iss-isa`), and a planted bug in it is caught.
* **Lockstep** (`tb/tb_worker.cpp`): the RTL and the model run the same
  program; every retired instruction or trap is compared (pc, instruction,
  cause, mtval, destination register and value), every store is compared,
  an interrupt the model has disabled or one left pending and enabled for
  more than 3 retirements fails the run. The memory model can insert random
  wait states on both buses and toggle the interrupt lines at random; it
  also has a CLINT (msip, mtimecmp, mtime) and an external-interrupt test
  register.
* `make worker-isa`: riscv-tests rv64ui, um, ua, uc, mi (103 programs, all
  passing; ui-ma_data and mi-breakpoint skipped, see the Makefile), with
  and without 40 % bus wait states.
* `make worker-test` (`sw/worker/worker_test.S`): what the riscv-tests don't
  reach. Fetch PMP, including a 32-bit instruction whose upper half is not
  executable; data PMP (partial NA4 match, read-only, no-access and
  unmatched regions, atomics needing R and W, LR), MPRV; cache-block
  operations with and without menvcfg; counters under mcounteren; M CSRs
  and MRET from U; WFI with and without TW; timer, software and external
  interrupts, their priority, vectored mtvec, interrupts in U with MIE = 0;
  a locked PMP entry.
* `make worker-random`: random programs (`tb/gen_worker_random.py`) of
  integer, M, A, C, CSR, fence, cache-block, branch and mode-switching
  instructions, with misaligned accesses that trap, in lockstep, with random
  bus wait states and interrupts.
* Planted RTL bugs (in the ALU, the load-use hazard, fetch PMP on either
  parcel, interrupt enabling in U, external interrupts, cache-block
  permissions, the write-back bypass, and operand forwarding while E is
  stalled) are each caught by at least one of these.
