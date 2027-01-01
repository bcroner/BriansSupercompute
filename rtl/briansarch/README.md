# BriansArch side of the board link (vendored)

`pcie_ep.sv` is BriansChip's PCIe endpoint (`rtl/chip/pcie_ep.sv` in
[bcroner/BriansChip](https://github.com/bcroner/BriansChip)), copied unchanged so
the host's Linux driver can be run against the real endpoint here
(`make pcie-linux-chip`). `briansarch_side.sv` stands in for the rest of the chip
around it: memory behind the endpoint's fabric port, and a few lines of firmware
that answer every mailbox word with that word plus one, as the chip's software
would (BriansChip's own test of the endpoint, with its CPUs and fabric, is
`sw/pcie_ep_test.c` there). Change the endpoint in BriansChip and copy it here.
