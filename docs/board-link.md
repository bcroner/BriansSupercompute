# The board link (spec section 9)

BriansSupercompute's host cluster is the board's boot master; the BriansArch
package (BriansChip) appears to it as a PCIe device. Three pieces:

| piece | where | what |
|---|---|---|
| root complex | `rtl/die/pcie_link.sv` (here) | registers in the host's map at `0x2000_0000`, link training, the window, DMA to and from die HBM |
| endpoint | `rtl/chip/pcie_ep.sv` in BriansChip (vendored here as `rtl/briansarch/pcie_ep.sv`) | a BAR into BriansChip memory, mailbox registers for its CPUs, PLIC source 3 |
| driver | `sw/die/linux/drivers/briansarch_pcie.c` (here) | the host's Linux: `/dev/briansarch` |

In silicon the controller and PHY on each side are vendor IP. The interface
below is what each side's logic sees of it (the application side of the IP):
memory reads and writes into the endpoint's BAR, and mailbox messages each way.
The link latency is modelled in the root complex (`LINK_LAT` per doubleword).

## Interface

From the root complex to the endpoint:

| signal | width | meaning |
|---|---|---|
| `link_up` | 1 | the link has trained |
| `ep_rst` | 1 | the root complex holds the endpoint in reset (`CTRL` bit 1) |
| `req_valid` / `req_ready` | 1 / 1 | a request, held until the endpoint takes it |
| `req_type` | 2 | 0 memory read (MRd), 1 memory write (MWr), 2 message (MSG) |
| `req_addr` | 64 | BAR byte offset (MRd, MWr), 8-byte aligned |
| `req_data` | 64 | write data (MWr) or the message word (MSG) |

From the endpoint to the root complex:

| signal | width | meaning |
|---|---|---|
| `cpl_valid`, `cpl_data` | 1, 64 | the completion of the oldest outstanding read, one cycle; the root complex always takes it |
| `msg_valid`, `msg_data` | 1, 64 | a mailbox word for the host, one cycle |

Rules: one read outstanding at a time; a write is posted (done once taken); a
read after a write sees it; an address outside the BAR reads 0 and is not
written; while `ep_rst` is high the endpoint does nothing but still completes
reads (with 0).

## Root complex registers (host, `0x2000_0000`)

As in [docs/die.md](die.md): `CTRL`, `STATUS`, `MBOX_OUT` (writing it sends an
MSG), `MBOX_IN` (the endpoint's last message), `WIN_ADDR`/`WIN_DATA` (MRd or
MWr through the link), `DMA_EP`/`DMA_HBM`/`DMA_LEN`/`DMA_GO`.

## Endpoint registers (BriansChip, `0x3000_4000`)

| offset | register |
|---|---|
| `0x00` | `STATUS`: bit 0 link up, bit 1 held in reset |
| `0x08` | `MBOX_IN`: the host's last word |
| `0x10` | `MBOX_OUT`: write to send a word to the host |
| `0x18` | `BAR_BASE`: chip address of BAR byte 0 (default `RAM_BASE`) |
| `0x20` | `BAR_SIZE`: 256 MB |
| `0x28` | `IRQ`: bit 0 a host word is waiting (write 1 to clear), bit 8 enable (PLIC source 3) |
| `0x30` | `COUNT`: BAR reads, writes and host words, 16 bits each |

## The host's driver

`briansarch_pcie.c` is built into the host cluster's kernel
(`sw/die/linux/build.sh host`), matching the device-tree node
`bcroner,supercompute-pcie-rc`. On probe it trains the link and registers
`/dev/briansarch`:

* `read`/`write` at a file offset: BAR memory through the window (8-byte aligned);
* `ioctl BRIANSARCH_IOC_MBOX`: a mailbox round trip;
* `ioctl BRIANSARCH_IOC_DMA`: a DMA between BAR memory and die HBM, waiting for it;
* `ioctl BRIANSARCH_IOC_STATUS`: link state, generation, lanes.

The interface is in `briansarch_pcie.h`. The root complex here is a register
model of vendor IP, so it is a platform driver for that model rather than a
driver on Linux's PCI core.

## Tests

| run | what |
|---|---|
| `make pcie-test` (here) | the root complex and the endpoint model alone: training, mailbox, window, DMA both ways |
| `make pcie-linux` (here) | the host cluster (4 harts) boots Linux with the driver and runs `pcietest` from its shell, against the endpoint model |
| `make pcie-linux-chip` (here) | the same, against BriansChip's endpoint (`rtl/briansarch`), with memory and firmware standing in for the rest of that chip |
| `make sw` in BriansChip (`sw/pcie_ep_test.c`, `tb_chip +pcie`) | the endpoint inside the whole BriansChip, its CPUs answering: a script plays the root complex, writes 64 doublewords into the BAR, reads them back, has the chip sum them, reads the sum and a read outside the BAR |

Results: `pcie-linux` and `pcie-linux-chip` both boot to the shell, probe the
driver (`link up: gen 6 x16 to the BriansArch package`) and pass `pcietest`, in
about 54.8 million cycles each ([model](logs/host-pcie-linux.log),
[BriansChip's endpoint](logs/host-pcie-linux-chip.log): there its firmware
answered the 3 mailbox words). BriansChip's `pcie_ep_test` passes with 64 BAR
writes and 66 reads, every one checked.

`pcietest` checks: link status; three mailbox round trips; 256 bytes written
through the window and read back; a DMA endpoint to HBM checked in HBM through
`/dev/mem`; a DMA HBM to endpoint read back through the window; and that an
unaligned access and a bad DMA length are refused.
